#!/usr/bin/env bash
#
# Plain-bash tests for `/fleet-board:import-plan --epic <id>` (card 576): the skill text documents the
# flag and never makes an epic, and the script the skill runs creates cards with the given epic id and
# stops before creating anything for an id that does not exist.
#
# Usage: bash plugins/fleet-board/tests/test-import-plan-epic-flag.sh

set -uo pipefail
unset CDPATH FLEET_BOARD_CONFIG FLEET_BOARD_LOCK_WAIT || true

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
SCRIPTS="$(cd "$SCRIPT_DIR/../scripts" && pwd)"
SKILL="$SCRIPT_DIR/../skills/import-plan/SKILL.md"
FLEET_BOARD_USER="${FLEET_BOARD_USER:-tester}"
export FLEET_BOARD_USER

PASS=0
FAIL=0
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
pass() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; printf '       %s\n' "$2"; }
eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected '$3', got '$2'"; fi; }

# --- the skill text
n="$(grep -c -e '--epic <id>' "$SKILL")"
if [ "$n" -ge 2 ]; then pass "the skill documents --epic <id>"; else fail "the skill documents --epic <id>" "count $n"; fi
n="$(grep -c 'epic.sh create' "$SKILL")"
eq "the skill text names no epic.sh create step" "$n" "0"
n="$(grep -c -F 'put that id in the `epic` field of every card.' "$SKILL")"
if [ "$n" -ge 1 ]; then pass "the skill puts the id on every card"; else fail "the skill puts the id on every card" "count $n"; fi
n="$(grep -c -i 'run the import again with its id' "$SKILL")"
if [ "$n" -ge 1 ]; then pass "the skill sends the owner to make a new epic themselves"; else fail "the skill sends the owner to make a new epic themselves" "count $n"; fi

# --- the script the skill runs
mkdir -p "$WORK/stubs"
printf '#!/usr/bin/env bash\nexit 0\n' > "$WORK/stubs/gh"; chmod +x "$WORK/stubs/gh"
REPO="$WORK/repo"
git init -q -b main "$REPO"
git -C "$REPO" -c user.email=t@t -c user.name=t commit -q --allow-empty -m one
printf 'board:\n  repo: "o/r"\n' > "$REPO/.fleet-board.yml"
mkdir -p "$REPO/.fleet-board/cards"
printf '1\n' > "$REPO/.fleet-board/next"
printf 'Epic title\n' > "$WORK/title"
(cd "$REPO" && FLEET_BOARD_CONFIG="$REPO/.fleet-board.yml" PATH="$WORK/stubs:$PATH" \
  bash "$SCRIPTS/epic.sh" create --title-file "$WORK/title" >"$WORK/mk.out" 2>"$WORK/mk.err" </dev/null)
eq "the fixture epic is E1" "$(jq -r .id "$WORK/mk.out" 2>/dev/null)" "1"

mkcards() { # <file> <epic>
  cat > "$1" <<JSON
{"cards":[
 {"key":"a","title":"A","repo":"o/r","labels":[],"epic":$2,"why":"Make it.","scope":["src/a.js"],
  "acceptance":["A works"],"consumes":[],"produces":["thing"]},
 {"key":"b","title":"B","repo":"o/r","labels":[],"epic":$2,"why":"Use it.","scope":["src/b.js"],
  "acceptance":["B works"],"consumes":["thing"],"produces":[]}
]}
JSON
}
run_import() { # <cards file>
  (cd "$REPO" && printf 'y\n' | FLEET_BOARD_CONFIG="$REPO/.fleet-board.yml" PATH="$WORK/stubs:$PATH" \
    bash "$SCRIPTS/import-plan.sh" "$1" --status ready >"$WORK/out" 2>"$WORK/err")
  RC=$?
}
count_cards() { ls "$REPO/.fleet-board/cards" | grep -c '\.json$'; }

mkcards "$WORK/c9.json" 9
run_import "$WORK/c9.json"
eq "--epic 9: exit 1" "$RC" "1"
case "$(cat "$WORK/err")" in *"E9 does not exist"*) pass "--epic 9: names E9" ;; *) fail "--epic 9: names E9" "$(cat "$WORK/err")" ;; esac
eq "--epic 9: nothing was created" "$(count_cards)" "0"

# only the second card names the missing epic: the up-front check must stop before card a is made
cat > "$WORK/mixed.json" <<'JSON'
{"cards":[
 {"key":"a","title":"A","repo":"o/r","labels":[],"epic":1,"why":"Make it.","scope":["src/a.js"],
  "acceptance":["A works"],"consumes":[],"produces":[]},
 {"key":"b","title":"B","repo":"o/r","labels":[],"epic":9,"why":"Use it.","scope":["src/b.js"],
  "acceptance":["B works"],"consumes":[],"produces":[]}
]}
JSON
run_import "$WORK/mixed.json"
eq "a later card with --epic 9: exit 1" "$RC" "1"
case "$(cat "$WORK/err")" in *"E9 does not exist"*) pass "a later card with epic 9: names E9" ;; *) fail "a later card with epic 9: names E9" "$(cat "$WORK/err")" ;; esac
eq "a later card with epic 9: nothing was created" "$(count_cards)" "0"

mkcards "$WORK/c1.json" 1
run_import "$WORK/c1.json"
eq "--epic 1: exit 0" "$RC" "0"
eq "--epic 1: two cards were created" "$(count_cards)" "2"
eq "--epic 1: every card has epic 1" "$(for f in "$REPO"/.fleet-board/cards/*.json; do jq -r '.epic' "$f"; done | sort -u | tr '\n' ' ')" "1 "

echo "passed: $PASS failed: $FAIL"
[ "$FAIL" -eq 0 ]
