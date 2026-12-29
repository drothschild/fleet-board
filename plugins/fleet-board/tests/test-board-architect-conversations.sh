#!/usr/bin/env bash
#
# Plain-bash tests for stored, listed Architect conversations on board-web.py:
# meta.json title and times, GET /api/architect, POST /api/architect/<id>/delete,
# and resuming an unknown provider session from the stored transcript.
# Needs python3, curl, jq.
#
# Usage: bash plugins/fleet-board/tests/test-board-architect-conversations.sh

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
REPO=""
BODY_FILE="$TMP/body"
ARGV_LOG="$TMP/argv.log"
NOSESS="$TMP/nosess"
: > "$ARGV_LOG"

NOGH_DIR="$TMP/nogh"
mkdir -p "$NOGH_DIR"
printf '#!/bin/sh\necho "gh must not be called: $*" >&2\nexit 99\n' > "$NOGH_DIR/gh"
chmod +x "$NOGH_DIR/gh"
PATH="$NOGH_DIR:$PATH"

# Fake claude: one argv line per call; while $NOSESS exists a call with --resume says
# "no such session" and fails; otherwise it replies with session sess-<call number>.
FAKE_CLAUDE="$TMP/fake-claude.sh"
cat > "$FAKE_CLAUDE" <<'EOF'
#!/bin/bash
n=$(( $(wc -l < "$ARGV_LOG") + 1 ))
printf '%s\037' "$@" | tr '\n' '\036' >> "$ARGV_LOG"; echo >> "$ARGV_LOG"
if [ -e "$NOSESS" ]; then
  for a in "$@"; do
    if [ "$a" = "--resume" ]; then
      printf '{"type":"result","is_error":true,"result":"No such session"}\n'
      echo "Error: no such session" >&2
      exit 1
    fi
  done
fi
text="reply $n"
printf '{"type":"system","session_id":"sess-%d"}\n' "$n"
printf '{"type":"assistant","session_id":"sess-%d","message":{"content":[{"type":"text","text":"%s"}]}}\n' "$n" "$text"
printf '{"type":"result","session_id":"sess-%d","result":"%s","usage":{"input_tokens":11,"output_tokens":5,"cache_creation_input_tokens":3,"cache_read_input_tokens":2}}\n' "$n" "$text"
EOF
chmod +x "$FAKE_CLAUDE"
export FLEET_BOARD_CLAUDE="$FAKE_CLAUDE" ARGV_LOG NOSESS

REPO="$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXX")"
git init -q "$REPO"
git -C "$REPO" config user.email t@example.com
git -C "$REPO" config user.name T
printf 'board:\n  repo: acme/toy\nworktrees:\n  dir: .fw\n' > "$REPO/.fleet-board.yml"
git -C "$REPO" add .fleet-board.yml
git -C "$REPO" commit -q -m initial
mkdir -p "$REPO/.fleet-board/cards" "$REPO/.fleet-board/active"
echo 1 > "$REPO/.fleet-board/next"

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
assert_code() { if [ "$LAST_CODE" = "$1" ]; then pass "$2 ($LAST_REQ -> $1)"; else fail "$2 ($LAST_REQ -> $1)" "got $LAST_CODE: $(cat "$BODY_FILE")"; fi; }
assert_body() {
  local got
  got="$(jq -r "$2" "$BODY_FILE" 2>/dev/null)"
  # shellcheck disable=SC2254
  case "$got" in $3) pass "$1" ;; *) fail "$1" "filter $2: expected '$3', got '$got'" ;; esac
}
wait_idle() {
  for _ in $(seq 1 80); do
    api GET "/api/architect/$1"
    [ "$(jq -r .running "$BODY_FILE" 2>/dev/null)" = false ] && return 0
    sleep 0.1
  done
}
new_conv() { api POST /api/architect '{}'; jq -r .id "$BODY_FILE"; }

ADIR="$TMP/logs/web/acme-toy/architect"

echo "Case: after one turn meta.json holds the title: the first 60 characters of the message, newlines as spaces"
A="$(new_conv)"
LONG=$'line one\nline two is here and it goes on and on and on and on and on and on'
api POST "/api/architect/$A/messages" "$(jq -nc --arg t "$LONG" '{text:$t}')"
assert_code 200 "first message accepted"
wait_idle "$A"
want="$(printf '%s' "$LONG" | tr '\n' ' ' | cut -c1-60)"
got="$(jq -r .title "$ADIR/$A/meta.json" 2>/dev/null)"
if [ "$got" = "$want" ] && [ "${#got}" -eq 60 ]; then pass "meta.json title is the first 60 characters on one line"; else fail "meta.json title is the first 60 characters on one line" "want '$want' got '$got'"; fi
for k in created_at updated_at; do
  if [ -n "$(jq -r ".$k // empty" "$ADIR/$A/meta.json" 2>/dev/null)" ]; then pass "meta.json holds $k"; else fail "meta.json holds $k" "$(cat "$ADIR/$A/meta.json")"; fi
done
if [ "$(jq -r '.epic' "$ADIR/$A/meta.json" 2>/dev/null)" = null ] && [ "$(jq 'has("epic")' "$ADIR/$A/meta.json" 2>/dev/null)" = true ]; then pass "meta.json holds epic null"; else fail "meta.json holds epic null" "$(cat "$ADIR/$A/meta.json")"; fi

echo "Case: GET /api/architect lists two conversations newest first with id, title, updated_at, epic and running"
sleep 1.1
B="$(new_conv)"
api POST "/api/architect/$B/messages" '{"text":"second conversation"}'
wait_idle "$B"
api GET /api/architect
assert_code 200 "list answers"
assert_body "two conversations listed" 'length' '2'
assert_body "newest first" '.[0].id' "$B"
assert_body "older second" '.[1].id' "$A"
assert_body "each entry has exactly id, title, updated_at, epic, running" '[.[] | keys | join(",")] | unique | join(";")' 'epic,id,running,title,updated_at'
assert_body "entry title" '.[0].title' 'second conversation'
assert_body "entry running false" '.[0].running' 'false'

echo "Case: a conversation without a message is not listed; one stored before titles is listed by its first message"
E="$(new_conv)"
api GET /api/architect
assert_body "a conversation without a message is not listed" '[.[].id] | index("'"$E"'")' 'null'
api POST "/api/architect/$E/delete" '{}'
cp "$ADIR/$A/meta.json" "$TMP/meta.keep"
jq 'del(.title, .created_at, .updated_at, .epic)' "$TMP/meta.keep" > "$ADIR/$A/meta.json"
api GET /api/architect
assert_body "a conversation stored before titles is listed by its first message" '.[] | select(.id == "'"$A"'") | .title' "$want"
cp "$TMP/meta.keep" "$ADIR/$A/meta.json"

echo "Case: reopening a listed conversation shows its turns and a new message continues it"
api GET "/api/architect/$A"
assert_body "earlier turns come back" '.turns | length' '2'
: > "$ARGV_LOG"
api POST "/api/architect/$A/messages" '{"text":"carry on"}'
wait_idle "$A"
api GET "/api/architect/$A"
assert_body "turns grow to four" '.turns | length' '4'
if sed -n 1p "$ARGV_LOG" | tr '\037' '\n' | grep -A1 -x -e '--resume' | grep -c 'sess-' >/dev/null; then pass "new message resumes the stored session"; else fail "new message resumes the stored session" "$(sed -n 1p "$ARGV_LOG" | tr '\037' '\n')"; fi

echo "Case: a delete request without the X-Fleet-Board header is refused"
code="$(curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' --data-binary '{}' "http://127.0.0.1:$PORT/api/architect/$B/delete")"
if [ "$code" = 403 ] && [ -d "$ADIR/$B" ]; then pass "delete without header -> 403 and folder kept"; else fail "delete without header -> 403 and folder kept" "code $code"; fi

echo "Case: POST /api/architect/<id>/delete removes the folder and the conversation leaves the list"
api POST "/api/architect/$B/delete" '{}'
assert_code 200 "delete accepted"
if [ ! -e "$ADIR/$B" ]; then pass "conversation folder removed"; else fail "conversation folder removed" "still there"; fi
api GET /api/architect
assert_body "list holds one conversation" 'length' '1'
assert_body "the deleted one is gone" '[.[].id] | index("'"$B"'")' 'null'

echo "Case: deleting a conversation that names epic 1 returns 409 and removes nothing"
jq '.epic = 1' "$ADIR/$A/meta.json" > "$TMP/meta.new" && cp "$TMP/meta.new" "$ADIR/$A/meta.json"
api POST "/api/architect/$A/delete" '{}'
assert_code 409 "delete of an epic conversation refused"
assert_body "error names the epic" '.error' 'conversation belongs to E1'
if [ -d "$ADIR/$A" ]; then pass "epic conversation kept"; else fail "epic conversation kept" "folder removed"; fi
jq '.epic = null' "$ADIR/$A/meta.json" > "$TMP/meta.new" && cp "$TMP/meta.new" "$ADIR/$A/meta.json"

echo "Case: an unknown session resumes from the stored transcript, once, with a system line"
: > "$ARGV_LOG"
touch "$NOSESS"
api POST "/api/architect/$A/messages" '{"text":"after the loss"}'
for _ in $(seq 1 80); do
  api GET "/api/architect/$A"
  [ "$(jq -r .running "$BODY_FILE")" = false ] && break
  sleep 0.1
done
rm -f "$NOSESS"
prompt="$(tail -n 1 "$ARGV_LOG" | awk -F'\037' '{print $(NF-1)}' | tr '\036' '\n')"
case "$prompt" in "Earlier in this conversation:"*) pass "the new session's prompt starts with Earlier in this conversation:" ;; *) fail "the new session's prompt starts with Earlier in this conversation:" "$prompt" ;; esac
case "$prompt" in *"carry on"*"reply"*) pass "the prompt carries the stored turns" ;; *) fail "the prompt carries the stored turns" "$prompt" ;; esac
case "$(tail -n 1 "$ARGV_LOG")" in *--resume*) fail "the new session does not pass --resume" "$(tail -n 1 "$ARGV_LOG")" ;; *) pass "the new session does not pass --resume" ;; esac
n="$(wc -l < "$ARGV_LOG" | tr -d ' ')"
if [ "$(jq -r .session_id "$ADIR/$A/meta.json")" = "sess-$n" ]; then pass "meta.json holds the new session id"; else fail "meta.json holds the new session id" "$(cat "$ADIR/$A/meta.json") calls=$n"; fi
api GET "/api/architect/$A"
LINE='The earlier session could not be resumed; continuing from the saved transcript.'
assert_body "the system line is in the conversation exactly once" '[.turns[] | select(.text == "'"$LINE"'")] | length' '1'
api POST "/api/architect/$A/messages" '{"text":"and again"}'
wait_idle "$A"
api GET "/api/architect/$A"
assert_body "a later turn does not add the line again" '[.turns[] | select(.text == "'"$LINE"'")] | length' '1'

echo "Case: the page lists earlier conversations and reopens one"
if command -v node >/dev/null 2>&1; then
  cat > "$TMP/page.js" <<'JS'
"use strict";
const path = require("node:path");
const loadBoard = require(process.argv[2]);
const ok = (name, cond, info) => console.log((cond ? "ok   " : "FAIL ") + name + (cond ? "" : "\t" + info));
(async () => {
  const posts = [];
  let hold = null;
  const turns = [{role: "user", text: "an old plan"}, {role: "assistant", text: "an old reply"}];
  const h = loadBoard(path.join(process.argv[3], "board.js"), async (url, opts) => {
    let data = {};
    if (url === "/api/board") data = {repo: "acme/toy", states: [{key: "backlog", name: "Backlog"}], cards: [], run: {state: "idle"}};
    else if (url === "/api/run") data = {state: "idle"};
    else if (url === "/api/architect" && opts.method === "POST") data = {id: "c1"};
    else if (url === "/api/architect") data = [{id: "c1", title: "now"}, {id: "c0", title: "an old plan"}];
    else if (opts.method === "POST") posts.push(url);
    else if (url === "/api/architect/c0") { if (hold) await hold; data = {running: false, turns}; }
    else if (url === "/api/architect/c1") data = {running: true, turns: []};
    else throw new Error("Unexpected request: " + opts.method + " " + url);
    return {ok: true, status: 200, json: async () => data};
  });
  const S = h.ctx.__test.S;
  h.ctx.matchMedia = () => ({matches: true});
  const names = () => h.$("pl-list").children.map((b) => b.textContent).join("|");
  await h.flush();
  await h.$("plan-btn").fire("click");
  await h.flush();
  ok("the page lists the other conversations by title", names() === "an old plan", names());
  // A message sent while the other conversation loads keeps the open conversation.
  let release;
  hold = new Promise((r) => { release = r; });
  const opening = h.$("pl-list").children[0].fire("click");
  h.$("pl-input").value = "a new message";
  await h.$("pl-send").fire("click");
  release();
  await opening;
  await h.flush();
  ok("a message sent while another conversation loads stays in the open one", S.pl.id === "c1" && S.pl.turns.length === 1, S.pl.id + " " + JSON.stringify(S.pl.turns));
  hold = null;
  await h.$("pl-close").fire("click");
  await h.$("plan-btn").fire("click");
  await h.flush();
  await h.$("pl-list").children[0].fire("click");
  await h.flush();
  ok("clicking a listed conversation shows its turns", S.pl.id === "c0" && h.$("pl-transcript").children.length === 2, S.pl.id);
  ok("after reopening, the list leaves out the open conversation", names() === "now", names());
  h.$("pl-input").value = "go on";
  await h.$("pl-send").fire("click");
  ok("the next message goes to the reopened conversation", posts[posts.length - 1] === "/api/architect/c0/messages", posts.join(" "));
  process.exit(0);
})().catch((e) => { ok("the page case ran without an error", false, String(e && e.stack || e)); process.exit(0); });
JS
  OUT="$(node "$TMP/page.js" "$SCRIPT_DIR/board-interaction-harness.js" "$SCRIPTS/board-web/static" 2>&1)"
  while IFS= read -r line; do
    case "$line" in
      "ok   "*) pass "${line#ok   }" ;;
      "FAIL "*) fail "${line#FAIL }" "" ;;
    esac
  done <<EOF2
$OUT
EOF2
  case "$OUT" in *"ok   "*|*"FAIL "*) ;; *) fail "the page case produced results" "$OUT" ;; esac
else
  echo "  skipped: node not on PATH"
fi

echo
echo "passed: $PASS failed: $FAIL"
[ "$FAIL" -eq 0 ]
