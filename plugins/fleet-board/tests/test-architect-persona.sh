#!/usr/bin/env bash
# Plain-bash tests for the planner persona file (config key architect.persona
# and board-web.py resolve_persona()).
# Usage: bash plugins/fleet-board/tests/test-architect-persona.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
SCRIPTS="${SCRIPT_DIR}/../scripts"
DEFAULT_PERSONA="${SCRIPT_DIR}/../skills/architect/references/persona.md"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
pass() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; printf '       %s\n' "$2"; }

# resolve <root> <persona-json>: prints JSON {"text":..., "warning":...}
resolve() {
  python3 -I - "$SCRIPTS/board-web.py" "$1" "$2" <<'PY'
import importlib.util, json, sys
spec = importlib.util.spec_from_file_location("board_web", sys.argv[1])
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
cfg = {"architect": {"persona": json.loads(sys.argv[3])}}
text, warning = m.resolve_persona(sys.argv[2], cfg)
print(json.dumps({"text": text, "warning": warning}))
PY
}
field() { python3 -I -c 'import json,sys; v=json.load(sys.stdin)[sys.argv[1]]; sys.stdout.write("" if v is None else v)' "$1"; }

echo "Case: architect.persona unset returns the shipped default"
mkdir -p "$TMP/repo"
out="$(resolve "$TMP/repo" null 2>&1)"
text="$(printf '%s' "$out" | field text 2>/dev/null)"
if [ -f "$DEFAULT_PERSONA" ] && [ -n "$text" ] && [ "$text" = "$(cat "$DEFAULT_PERSONA")" ]; then
  pass "architect.persona unset: resolve_persona returns shipped default text"
else fail "architect.persona unset: resolve_persona returns shipped default text" "got: $out"; fi

echo "Case: architect.persona set to an existing file"
printf 'my custom persona\n' > "$TMP/repo/mine.md"
out="$(resolve "$TMP/repo" '"mine.md"' 2>&1)"
text="$(printf '%s' "$out" | field text 2>/dev/null)"
if [ "$text" = "$(cat "$TMP/repo/mine.md")" ]; then
  pass "architect.persona set to existing file: resolve_persona returns that file's text"
else fail "architect.persona set to existing file: resolve_persona returns that file's text" "got: $out"; fi

echo "Case: architect.persona set to a missing file"
out="$(resolve "$TMP/repo" '"nope/missing.md"' 2>&1)"
text="$(printf '%s' "$out" | field text 2>/dev/null)"
warn="$(printf '%s' "$out" | field warning 2>/dev/null)"
if [ -f "$DEFAULT_PERSONA" ] && [ "$text" = "$(cat "$DEFAULT_PERSONA")" ] && case "$warn" in *nope/missing.md*) true;; *) false;; esac; then
  pass "architect.persona set to missing file: falls back to shipped default and warns naming the path"
else fail "architect.persona set to missing file: falls back to shipped default and warns naming the path" "got: $out"; fi

# resolve_append <root> <persona-json> <append-json>
resolve_append() {
  python3 -I - "$SCRIPTS/board-web.py" "$1" "$2" "$3" <<'PY'
import importlib.util, json, sys
spec = importlib.util.spec_from_file_location("board_web", sys.argv[1])
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
cfg = {"architect": {"persona": json.loads(sys.argv[3]), "persona_append": json.loads(sys.argv[4])}}
text, warning = m.resolve_persona(sys.argv[2], cfg)
print(json.dumps({"text": text, "warning": warning}))
PY
}
printf 'appended words\n' > "$TMP/repo/extra.md"

echo "Case: architect.persona_append defaults to null"
if python3 -I -c 'import json,sys; c=json.load(open(sys.argv[1]))["architect"]; sys.exit(0 if "persona_append" in c and c["persona_append"] is None else 1)' "$SCRIPTS/config-defaults.json"; then
  pass "architect.persona_append defaults to null"
else fail "architect.persona_append defaults to null" "config-defaults.json architect has no null persona_append"; fi

echo "Case: only architect.persona_append set"
out="$(resolve_append "$TMP/repo" null '"extra.md"' 2>&1)"
text="$(printf '%s' "$out" | field text 2>/dev/null)"
want="$(python3 -I -c 'import sys; print(open(sys.argv[1]).read().rstrip("\n") + "\n\n" + open(sys.argv[2]).read(), end="")' "$DEFAULT_PERSONA" "$TMP/repo/extra.md")"
if [ "$text" = "$want" ]; then
  pass "only architect.persona_append set: prompt is the shipped default followed by that file's text"
else fail "only architect.persona_append set: prompt is the shipped default followed by that file's text" "got: $out"; fi

echo "Case: both keys set"
out="$(resolve_append "$TMP/repo" '"mine.md"' '"extra.md"' 2>&1)"
text="$(printf '%s' "$out" | field text 2>/dev/null)"
want="$(python3 -I -c 'import sys; print(open(sys.argv[1]).read().rstrip("\n") + "\n\n" + open(sys.argv[2]).read(), end="")' "$TMP/repo/mine.md" "$TMP/repo/extra.md")"
if [ "$text" = "$want" ]; then
  pass "both keys set: prompt is the architect.persona file followed by the appended text"
else fail "both keys set: prompt is the architect.persona file followed by the appended text" "got: $out"; fi

echo "Case: architect.persona_append file missing"
out="$(resolve_append "$TMP/repo" null '"nope/gone.md"' 2>&1)"
text="$(printf '%s' "$out" | field text 2>/dev/null)"
warn="$(printf '%s' "$out" | field warning 2>/dev/null)"
if [ "$text" = "$(cat "$DEFAULT_PERSONA")" ] && case "$warn" in *nope/gone.md*) true;; *) false;; esac; then
  pass "architect.persona_append file that doesn't exist: prompt unchanged and warning names the path"
else fail "architect.persona_append file that doesn't exist: prompt unchanged and warning names the path" "got: $out"; fi


echo "Case: config default and shipped persona are portable"
cfg_default="$(grep -c '"persona"' "$SCRIPTS/config-defaults.json")"
if [ "$cfg_default" -ge 1 ]; then pass "config-defaults.json declares architect.persona"
else fail "config-defaults.json declares architect.persona" "no persona key"; fi
ABS_RE='(^|[[:space:]"'"'"'(=`])/[A-Za-z0-9_.-]+|~/|[A-Za-z]:\\|\$HOME'
if [ -f "$DEFAULT_PERSONA" ] && ! grep -Eq "$ABS_RE" "$DEFAULT_PERSONA" "$SCRIPTS/config-defaults.json"; then
  pass "no absolute or personal path in the shipped default or config-defaults.json"
else fail "no absolute or personal path in the shipped default or config-defaults.json" "missing persona file or path found"; fi

echo "Case: the persona is the Architect's and lives only at the new path"
if [ "$(head -n1 "$DEFAULT_PERSONA" 2>/dev/null)" = "# Architect persona" ] && grep -q 'You are the Architect' "$DEFAULT_PERSONA"; then
  pass "the shipped persona's first heading is # Architect persona and it calls the role the Architect"
else fail "the shipped persona's first heading is # Architect persona and it calls the role the Architect" "head: $(head -n1 "$DEFAULT_PERSONA" 2>&1)"; fi
if [ ! -e "${SCRIPT_DIR}/../skills/planner/references/persona.md" ]; then pass "no file exists at skills/planner/references/persona.md"
else fail "no file exists at skills/planner/references/persona.md" "the old persona is still there"; fi

echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
