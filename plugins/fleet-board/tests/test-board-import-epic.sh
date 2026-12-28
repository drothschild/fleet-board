#!/usr/bin/env bash
#
# Plain-bash tests for the epic an import proposes (card 576): the preview carries the drafted epic,
# PATCH /api/import/<id>/epic edits it, and POST /api/import/<id>/create makes the epic, gives every
# card its id and moves the conversation under the epic. A real board-web.py on a toy repo with a fake
# claude. Needs python3, curl, jq.
#
# Usage: bash plugins/fleet-board/tests/test-board-import-epic.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
SCRIPTS="$(cd "$SCRIPT_DIR/../scripts" && pwd)"
unset FLEET_BOARD_CONFIG FLEET_BOARD_LOCK_WAIT || true
FLEET_BOARD_USER=tester
export FLEET_BOARD_USER

PASS=0
FAIL=0
SERVER_PID=""
REPO=""
TMP=""
for t in python3 curl jq; do command -v "$t" >/dev/null 2>&1 || { echo "skipped: $t not on PATH"; exit 0; }; done

stop_server() { [ -z "$SERVER_PID" ] || { kill "$SERVER_PID" 2>/dev/null; wait "$SERVER_PID" 2>/dev/null; SERVER_PID=""; }; }
cleanup() {
  stop_server
  [ -z "$TMP" ] || rm -rf "$TMP" 2>/dev/null
  [ -z "$REPO" ] || rm -rf "$REPO" 2>/dev/null
}
trap cleanup EXIT
pass() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; printf '       %s\n' "$2"; }

TMP="$(mktemp -d)"
BODY_FILE="$TMP/body"

NOGH_DIR="$TMP/nogh"
mkdir -p "$NOGH_DIR"
printf '#!/bin/sh\necho "gh must not be called: $*" >&2\nexit 99\n' > "$NOGH_DIR/gh"
chmod +x "$NOGH_DIR/gh"
PATH="$NOGH_DIR:$PATH"

# two cards and a drafted epic
cat > "$TMP/two.json" <<'JSON'
{"epic":{"title":"Draft epic","intent":"Drafted intent","design":"Drafted design"},
 "cards":[
 {"key":"a","title":"A","repo":"acme/toy","labels":["backend"],
  "why":"Expose the thing.","scope":["src/a.js"],
  "acceptance":["POST /a returns 201"],"consumes":[],"produces":["POST /a"]},
 {"key":"b","title":"B","repo":"acme/toy","labels":["frontend"],
  "why":"Show the thing.","scope":["src/b.js"],
  "acceptance":["GET /b returns 200"],"consumes":["POST /a"],"produces":[],"depends_on":["a"]}
]}
JSON
# one card, no epic
cat > "$TMP/one.json" <<'JSON'
{"cards":[
 {"key":"a","title":"A","repo":"acme/toy","labels":["backend"],
  "why":"Expose the thing.","scope":["src/a.js"],
  "acceptance":["POST /a returns 201"],"consumes":[],"produces":["POST /a"]}
]}
JSON

# Fake claude: an import-plan --preview prompt copies the file named by $FIXTURE_PTR to the preview path;
# anything else is a planner chat turn.
FAKE_CLAUDE="$TMP/fake-claude.sh"
cat > "$FAKE_CLAUDE" <<'FAKE'
#!/bin/bash
prompt="${!#}"
case "$prompt" in
  */fleet-board:import-plan*)
    printf '%s\n' "$prompt" >> "$IMPORT_LOG"
    dest="$(printf '%s' "$prompt" | sed -n 's/.*--preview \([^ ]*\).*/\1/p')"
    cp "$(cat "$FIXTURE_PTR")" "$dest"
    echo '{"type":"result","result":"done"}'
    ;;
  *)
    echo '{"type":"system","session_id":"sess-1"}'
    echo '{"type":"assistant","session_id":"sess-1","message":{"content":[{"type":"text","text":"agreed plan: A then B"}]}}'
    echo '{"type":"result","session_id":"sess-1","result":"ok"}'
    ;;
esac
FAKE
chmod +x "$FAKE_CLAUDE"

# The create script: import-plan.sh, unless $CREATE_FAIL exists (then it creates nothing and fails).
FAKE_CREATE="$TMP/fake-create.sh"
cat > "$FAKE_CREATE" <<'FAKE'
#!/bin/bash
if [ -e "$CREATE_FAIL" ]; then echo "create blew up" >&2; exit 1; fi
exec bash "$REAL_IMPORT_PLAN" "$@"
FAKE
chmod +x "$FAKE_CREATE"

IMPORT_LOG="$TMP/import.log"
FIXTURE_PTR="$TMP/fixture.ptr"
CREATE_FAIL="$TMP/create-fail"
export FLEET_BOARD_CLAUDE="$FAKE_CLAUDE" FLEET_BOARD_CREATE="$FAKE_CREATE" IMPORT_LOG FIXTURE_PTR CREATE_FAIL
export REAL_IMPORT_PLAN="$SCRIPTS/import-plan.sh"

CASE_N=0
# new_case <fixture>: a fresh toy repo and server for one case
new_case() {
  stop_server
  [ -z "$REPO" ] || rm -rf "$REPO" 2>/dev/null
  CASE_N=$((CASE_N + 1))
  rm -f "$CREATE_FAIL"
  : > "$IMPORT_LOG"
  printf '%s\n' "$1" > "$FIXTURE_PTR"
  LOGS="$TMP/logs$CASE_N"
  REPO="$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXX")"
  git init -q "$REPO"
  git -C "$REPO" config user.email t@example.com
  git -C "$REPO" config user.name T
  printf 'board:\n  repo: acme/toy\nworktrees:\n  dir: .fw\n' > "$REPO/.fleet-board.yml"
  git -C "$REPO" add .fleet-board.yml
  git -C "$REPO" commit -q -m initial
  mkdir -p "$REPO/.fleet-board/cards" "$REPO/.fleet-board/active"
  echo 1 > "$REPO/.fleet-board/next"
  : > "$TMP/server.out"
  FLEET_BOARD_TEST_ARCHITECT_ID=conv1 FLEET_BOARD_TEST_IMPORT_ID=imp1 FLEET_BOARD_LOG_DIR="$LOGS" \
    python3 "$SCRIPTS/board-web.py" --root "$REPO" --port 0 --scripts "$SCRIPTS" \
    > "$TMP/server.out" 2> "$TMP/server.err" < /dev/null &
  SERVER_PID=$!
  PORT=""
  for _ in $(seq 1 50); do
    line="$(head -n 1 "$TMP/server.out" 2>/dev/null)"
    case "$line" in "listening on http://127.0.0.1:"*) PORT="${line##*:}"; break ;; esac
    sleep 0.1
  done
  [ -n "$PORT" ] || { echo "server did not start: $(cat "$TMP/server.err")"; exit 1; }
  IDIR="$LOGS/web/acme-toy/imports/imp1"
  ARCH="$LOGS/web/acme-toy/architect"
  STORE="$REPO/.fleet-board"
}

api() {
  local args=(-s --path-as-is -o "$BODY_FILE" -w '%{http_code}' -X "$1" -H 'X-Fleet-Board: 1')
  [ $# -ge 3 ] && args+=(-H 'Content-Type: application/json' --data-binary "$3")
  : > "$BODY_FILE"
  LAST_CODE="$(curl "${args[@]}" "http://127.0.0.1:$PORT$2")"
  LAST_REQ="$1 $2"
}
assert_code() { if [ "$LAST_CODE" = "$1" ]; then pass "$2 ($LAST_REQ -> $1)"; else fail "$2 ($LAST_REQ -> $1)" "got $LAST_CODE: $(cat "$BODY_FILE")"; fi; }
assert_body() {
  local got
  got="$(jq -r "$2" "$BODY_FILE" 2>/dev/null)"
  # shellcheck disable=SC2254
  case "$got" in $3) pass "$1" ;; *) fail "$1" "filter $2: expected '$3', got '$got'" ;; esac
}
assert_eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected '$3', got '$2'"; fi; }
wait_idle() {
  for _ in $(seq 1 80); do
    api GET "/api/architect/$1"
    [ "$(jq -r .running "$BODY_FILE" 2>/dev/null)" = false ] && return 0
    sleep 0.1
  done
}
wait_ready() {
  for _ in $(seq 1 100); do
    api GET "/api/import/$1"
    [ "$(jq -r .state "$BODY_FILE" 2>/dev/null)" = ready ] && return 0
    sleep 0.1
  done
}
# draft_conv: a conversation with one user turn, drafted into import imp1, once it is ready
draft_conv() {
  api POST /api/architect '{}'
  api POST /api/architect/conv1/messages '{"text":"please build the A and B endpoints"}'
  wait_idle conv1
}
draft_and_wait() {
  api POST /api/architect/conv1/draft '{}'
  wait_ready imp1
}
card_field() { jq -r "$2" "$STORE/cards/$1.json" 2>/dev/null; }
make_epic() {
  printf 'Existing epic' > "$TMP/t.txt"; printf 'Existing intent' > "$TMP/i.txt"
  (cd "$REPO" && bash "$SCRIPTS/epic.sh" create --title-file "$TMP/t.txt" --intent-file "$TMP/i.txt" >/dev/null)
}

echo "Case: a two-card import previews a drafted epic"
new_case "$TMP/two.json"
draft_conv
draft_and_wait
assert_body "preview epic has a non-empty title" '.epic.title | length > 0' 'true'
assert_body "preview epic has a non-empty intent" '.epic.intent | length > 0' 'true'
assert_body "preview epic has a non-empty design" '.epic.design | length > 0' 'true'

echo "Case: a one-card import previews epic null"
new_case "$TMP/one.json"
draft_conv
draft_and_wait
assert_body "preview epic is null" '.epic' 'null'

echo "Case: a one-card file that holds an epic object still previews epic null"
jq '. + {epic: {title: "T", intent: "I", design: "D"}}' "$TMP/one.json" > "$TMP/one-epic.json"
new_case "$TMP/one-epic.json"
draft_conv
draft_and_wait
assert_body "preview epic is null despite the epic object" '.epic' 'null'

echo "Case: PATCH epic edits the intent, and create makes the epic with its cards and conversation"
new_case "$TMP/two.json"
draft_conv
draft_and_wait
api PATCH /api/import/imp1/epic '{"intent":"Edited intent"}'
assert_code 200 "epic edit accepted"
api GET /api/import/imp1
assert_body "GET shows the edited intent" '.epic.intent' 'Edited intent'
assert_body "the title is unchanged" '.epic.title' 'Draft epic'
api POST /api/import/imp1/create '{}'
assert_code 200 "create accepted"
assert_body "reply names the epic" '.epic' '1'
assert_eq "the epic holds the edited intent" "$(jq -r .intent "$STORE/epics/1/epic.json")" "Edited intent"
assert_eq "the epic holds the design" "$(cat "$STORE/epics/1/design.md" 2>/dev/null)" "Drafted design"
assert_eq "card 1 has epic 1" "$(card_field 1 .epic)" "1"
assert_eq "card 2 has epic 1" "$(card_field 2 .epic)" "1"
assert_eq "only one epic exists" "$(ls "$STORE/epics" | grep -c '^[0-9]')" "1"
assert_eq "the epic's conversation is the draft's conversation" "$(jq -r .conversation "$STORE/epics/1/epic.json")" "conv1"
if [ -f "$STORE/epics/1/conversation/transcript.json" ]; then pass "the conversation folder is under the epic"; else fail "the conversation folder is under the epic" "$(ls -R "$STORE/epics/1" 2>&1)"; fi
if [ ! -e "$ARCH/conv1" ]; then pass "the conversation is gone from the state directory"; else fail "the conversation is gone from the state directory" "$(ls "$ARCH")"; fi
assert_eq "the moved conversation's meta names the epic" "$(jq -r .epic "$STORE/epics/1/conversation/meta.json" 2>/dev/null)" "1"
api GET /api/architect/conv1
assert_code 200 "the conversation is still served"
assert_body "its turns survive the move" '.turns | length >= 2' 'true'

echo "Case: create with the epic disabled makes plain cards"
new_case "$TMP/two.json"
draft_conv
draft_and_wait
api PATCH /api/import/imp1/epic '{"enabled":false}'
assert_code 200 "epic disabled"
api POST /api/import/imp1/create '{}'
assert_code 200 "create accepted"
assert_eq "card 1 has no epic" "$(card_field 1 'has("epic")')" "false"
assert_eq "card 2 has no epic" "$(card_field 2 'has("epic")')" "false"
if [ ! -e "$STORE/epics/1" ]; then pass "no epic folder"; else fail "no epic folder" "$(ls "$STORE/epics")"; fi
if [ -d "$ARCH/conv1" ]; then pass "the conversation stays in the state directory"; else fail "the conversation stays in the state directory" "moved"; fi

echo "Case: an import from the import form has an epic whose conversation is null"
new_case "$TMP/two.json"
api POST /api/import '{"plan":"build A then B"}'
assert_code 200 "import started"
wait_ready imp1
api POST /api/import/imp1/create '{}'
assert_code 200 "create accepted"
assert_eq "the epic has no conversation" "$(jq -r '.conversation | tostring' "$STORE/epics/1/epic.json")" "null"
assert_eq "card 1 has epic 1" "$(card_field 1 .epic)" "1"

echo "Case: an import from the conversation of epic 1 creates its cards in epic 1 and no second epic"
new_case "$TMP/two.json"
make_epic
draft_conv
jq '.epic = 1' "$ARCH/conv1/meta.json" > "$TMP/meta.json" && cp "$TMP/meta.json" "$ARCH/conv1/meta.json"
draft_and_wait
assert_body "no new epic is proposed" '.epic' 'null'
case "$(cat "$IMPORT_LOG")" in *"--epic 1"*) pass "the import session is told --epic 1" ;; *) fail "the import session is told --epic 1" "$(cat "$IMPORT_LOG")" ;; esac
api POST /api/import/imp1/create '{}'
assert_code 200 "create accepted"
assert_eq "card 1 has epic 1" "$(card_field 1 .epic)" "1"
assert_eq "card 2 has epic 1" "$(card_field 2 .epic)" "1"
assert_eq "no second epic" "$(ls "$STORE/epics" | grep -c '^[0-9]')" "1"

echo "Case: a failed card create after the epic was made names the epic and leaves it empty"
new_case "$TMP/two.json"
draft_conv
draft_and_wait
touch "$CREATE_FAIL"
api POST /api/import/imp1/create '{}'
assert_code 409 "create failed"
assert_body "the error names E1" '.error' '*E1*'
api GET /api/epics/1
assert_code 200 "the epic exists"
assert_body "the epic has no children" '.children | length' '0'

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
