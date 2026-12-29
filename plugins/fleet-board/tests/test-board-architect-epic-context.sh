#!/usr/bin/env bash
#
# Plain-bash tests for the epic context of an Architect turn (card 577) on board-web.py: the
# "Epic context (JSON):" block in the prompt of a conversation that has an epic, and
# POST /api/epics/<id>/conversation. A real server process on a toy repo; epics are built
# through the contract script; a fake claude records the prompt of each turn.
# Needs python3, curl, jq.
#
# Usage: bash plugins/fleet-board/tests/test-board-architect-epic-context.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
SCRIPTS="$(cd "$SCRIPT_DIR/../scripts" && pwd)"
unset FLEET_BOARD_CONFIG FLEET_BOARD_LOCK_WAIT FLEET_BOARD_TEST_ARCHITECT_ID FLEET_BOARD_TEST_PLANNER_ID || true
FLEET_BOARD_USER=tester
export FLEET_BOARD_USER

PASS=0
FAIL=0
SERVER_PID=""
for t in python3 curl jq; do command -v "$t" >/dev/null 2>&1 || { echo "skipped: $t not on PATH"; exit 0; }; done

cleanup() {
  [ -z "$SERVER_PID" ] || { kill "$SERVER_PID" 2>/dev/null; wait "$SERVER_PID" 2>/dev/null; }
  rm -rf "$TMP" "$REPO" 2>/dev/null
}
trap cleanup EXIT
pass() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; printf '       %s\n' "$2"; }

TMP="$(mktemp -d)"
BODY_FILE="$TMP/body"
PROMPT_FILE="$TMP/prompt"

NOGH_DIR="$TMP/nogh"
mkdir -p "$NOGH_DIR"
printf '#!/bin/sh\necho "gh must not be called: $*" >&2\nexit 99\n' > "$NOGH_DIR/gh"
chmod +x "$NOGH_DIR/gh"
PATH="$NOGH_DIR:$PATH"

# Fake claude: keeps the last argument (the prompt) in $PROMPT_FILE and replies.
FAKE_CLAUDE="$TMP/fake-claude.sh"
cat > "$FAKE_CLAUDE" <<'EOF'
#!/bin/bash
for a in "$@"; do last="$a"; done
printf '%s' "$last" > "$PROMPT_FILE"
printf '{"type":"system","session_id":"s1"}\n'
printf '{"type":"assistant","session_id":"s1","message":{"content":[{"type":"text","text":"ok"}]}}\n'
printf '{"type":"result","session_id":"s1","result":"ok","usage":{"input_tokens":1,"output_tokens":1}}\n'
EOF
chmod +x "$FAKE_CLAUDE"
export FLEET_BOARD_CLAUDE="$FAKE_CLAUDE" PROMPT_FILE

REPO="$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXX")"
git init -q "$REPO"
git -C "$REPO" config user.email t@example.com
git -C "$REPO" config user.name T
printf 'board:\n  repo: acme/toy\nworktrees:\n  dir: .fw\n' > "$REPO/.fleet-board.yml"
git -C "$REPO" add .fleet-board.yml
git -C "$REPO" commit -q -m initial
B="$REPO/.fleet-board"
mkdir -p "$B/cards" "$B/active"
echo 10 > "$B/next"

EPIC="$SCRIPTS/epic"".sh"
mkepic() { # <title> <intent>
  printf '%s' "$1" > "$TMP/t.txt"; printf '%s' "$2" > "$TMP/i.txt"
  (cd "$REPO" && bash "$EPIC" create --title-file "$TMP/t.txt" --intent-file "$TMP/i.txt" >/dev/null)
}
INTENT1=$'Ship invoices.\n\nSecond paragraph of epic one.'
INTENT2=$'Rework the login flow.\nStill the first paragraph.\n\nLater paragraph.'
mkepic "Billing" "$INTENT1"
mkepic "Login" "$INTENT2"
mkepic "Old" "Closed work."
(cd "$REPO" && bash "$EPIC" set-state 3 closed >/dev/null)
printf 'The design of billing.\n' > "$B/epics/1/design.md"
printf '{"card":2,"pr":5,"built":"b"}\n{"card":9,"pr":6,"built":"c"}\n' > "$B/epics/1/log.jsonl"

card() { # <n> <epic> <state> <body> <acceptance-json> <blocked_by-json> <proposal-json>
  jq -nc --argjson n "$1" --argjson e "$2" --arg s "$3" --arg body "$4" --argjson acc "$5" --argjson bb "$6" \
    --argjson p "$7" '{number:$n,title:"card \($n)",state:$s,labels:[],body:$body,acceptance:$acc,blocked_by:$bb,
    proposal:$p,epic:$e,updated_at:"2026-11-11T10:00:00Z"}' > "$B/cards/$1.json"
}
card 1 1 ready $'## Why\nx\n\n## Scope\n- `src/billing/a.py`\n- tests\n\n## Acceptance\n- a' '["does a","does b"]' '[]' \
  '{"kind":"rewrite","scope":"- s","acceptance":["z"],"summary":"s","head":"0000000000000000000000000000000000000000","at":"2026-11-11T10:00:00Z"}'
card 2 1 done $'## Scope\n- `src/billing/done.py`' '["was done"]' '[]' null
card 3 2 backlog $'## Scope\n- `src/login/b.py`\n- `src/billing/a.py`' '["login works"]' '[1]' null
card 4 2 done $'## Scope\n- `src/login/finished.py`' '[]' '[]' null
card 5 3 ready $'## Scope\n- `src/old/o.py`' '[]' '[]' null

FLEET_BOARD_LOG_DIR="$TMP/logs" python3 "$SCRIPTS/board-web.py" --root "$REPO" --port 0 --scripts "$SCRIPTS" \
  > "$TMP/server.out" 2> "$TMP/server.err" < /dev/null &
SERVER_PID=$!
PORT=""
for _ in $(seq 1 50); do
  line="$(head -n 1 "$TMP/server.out" 2>/dev/null)"
  case "$line" in "listening on http://127.0.0.1:"*) PORT="${line##*:}"; break ;; esac
  sleep 0.1
done
[ -n "$PORT" ] || { echo "server did not start: $(cat "$TMP/server.err")"; exit 1; }

api() {
  local args=(-s --path-as-is -o "$BODY_FILE" -w '%{http_code}' -X "$1" -H 'X-Fleet-Board: 1')
  [ $# -ge 3 ] && args+=(-H 'Content-Type: application/json' --data-binary "$3")
  : > "$BODY_FILE"
  LAST_CODE="$(curl "${args[@]}" "http://127.0.0.1:$PORT$2")"
  LAST_REQ="$1 $2"
}
wait_idle() {
  for _ in $(seq 1 80); do
    api GET "/api/architect/$1"
    [ "$(jq -r .running "$BODY_FILE" 2>/dev/null)" = false ] && return 0
    sleep 0.1
  done
}
check() { # <name> <got> <want>
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "want '$3' got '$2'"; fi
}

# turn <conversation id>: sends one message and leaves the context JSON in $TMP/ctx.json ("" when no block)
turn() {
  rm -f "$PROMPT_FILE"
  api POST "/api/architect/$1/messages" '{"text":"hello there"}'
  wait_idle "$1"
  python3 -I - "$PROMPT_FILE" "$TMP/ctx.json" <<'PY'
import sys
text = open(sys.argv[1], encoding="utf-8").read()
mark = "\n\nEpic context (JSON):\n"
out = ""
if mark in text:
    out = text.split(mark, 1)[1].split("\n\nUser:\n", 1)[0]
    assert text.index(mark) > text.index("Board context (JSON):"), "epic block must follow the board context"
open(sys.argv[2], "w", encoding="utf-8").write(out)
PY
}
ctx() { jq -r "$1" "$TMP/ctx.json" 2>/dev/null; }

echo "Case: POST /api/epics/1/conversation creates the epic's conversation"
api POST /api/epics/1/conversation '{}'
CONV="$(jq -r .id "$BODY_FILE")"
check "answers 200" "$LAST_CODE" 200
if [ -n "$CONV" ] && [ "$CONV" != null ] && [ -f "$B/epics/1/conversation/meta.json" ]; then
  pass "conversation folder is <board.dir>/epics/1/conversation"
else fail "conversation folder is <board.dir>/epics/1/conversation" "id '$CONV'; $(ls "$B/epics/1" 2>&1)"; fi
check "epic.json records the id" "$(jq -r .conversation "$B/epics/1/epic.json")" "$CONV"
check "meta.json holds epic 1" "$(jq -r .epic "$B/epics/1/conversation/meta.json")" 1
api POST /api/epics/1/conversation '{}'
check "a second POST returns the same id" "$(jq -r .id "$BODY_FILE")" "$CONV"

echo "Case: a turn in epic 1's conversation carries the epic context"
turn "$CONV"
check "the prompt holds an Epic context block after the board context" "$([ -s "$TMP/ctx.json" ] && echo yes || echo no)" yes
check "epic.intent equals the stored intent" "$(ctx '.epic.intent')" "$INTENT1"
check "epic.design equals the stored design" "$(ctx '.epic.design')" "$(cat "$B/epics/1/design.md")"
check "epic.title" "$(ctx '.epic.title')" Billing
check "epic.id and design_rev are present" "$(ctx '[.epic.id, (.epic.design_rev | type)] | join(",")')" "1,number"
check "epic.log has one entry per log.jsonl line" "$(ctx '.epic.log | length')" "$(wc -l < "$B/epics/1/log.jsonl" | tr -d ' ')"
check "children are cards 1 and 2" "$(ctx '[.children[].number] | join(",")')" "1,2"
check "a child carries its Scope text" "$(ctx '.children[0].scope')" $'- `src/billing/a.py`\n- tests'
check "a child carries its acceptance items" "$(ctx '.children[0].acceptance | join("|")')" "does a|does b"
check "a child carries its progress" "$(ctx '[.children[].progress] | join(",")')" "ready,done"
check "a child carries title, state, depends_on and stacked_on" \
  "$(ctx '.children[0] | [.title, .state, (.depends_on | length), .stacked_on] | map(tostring) | join(",")')" "card 1,ready,0,null"
check "a child holding a rewrite proposal has proposal rewrite" "$(ctx '.children[0].proposal')" rewrite
check "a child with no proposal has proposal null" "$(ctx '.children[1].proposal')" null

echo "Case: other_epics"
check "one other open epic (the closed one is left out)" "$(ctx '.other_epics | length')" 1
check "other epic id and title" "$(ctx '.other_epics[0] | [.id, .title] | map(tostring) | join(",")')" "2,Login"
check "intent_summary is the first paragraph of its intent" "$(ctx '.other_epics[0].intent_summary')" $'Rework the login flow.\nStill the first paragraph.'
check "open_scope_paths leaves out a done child's paths" "$(ctx '.other_epics[0].open_scope_paths | sort | join(",")')" "src/billing/a.py,src/login/b.py"
check "depends names the child of epic 2 blocked by a card of epic 1" "$(ctx '.other_epics[0].depends | map("\(.child)->\(.on)") | join(",")')" "3->1"

echo "Case: a conversation with no epic has no Epic context block"
api POST /api/architect '{}'
PLAIN="$(jq -r .id "$BODY_FILE")"
turn "$PLAIN"
check "no Epic context in the prompt" "$(grep -c 'Epic context' "$PROMPT_FILE")" 0

echo
echo "passed: $PASS failed: $FAIL"
[ "$FAIL" -eq 0 ]
