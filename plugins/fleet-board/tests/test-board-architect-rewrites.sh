#!/usr/bin/env bash
#
# Plain-bash tests for the Architect proposing card rewrites (card 579): a rewrite-<n>.json in the outbox
# becomes a proposal on the card, the card waits in Blocked, and the page's Approve and Reject routes settle
# it. A real server process on a toy repo whose origin/main ref exists; a fake claude moves the files in
# $ACT_DIR into the outbox its argv names. Needs python3, curl, jq, node.
#
# Usage: bash plugins/fleet-board/tests/test-board-architect-rewrites.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
SCRIPTS="$(cd "$SCRIPT_DIR/../scripts" && pwd)"
STATIC="$SCRIPTS/board-web/static"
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
check() { # <name> <got> <want>
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "want '$3' got '$2'"; fi
}

TMP="$(cd -P "$(mktemp -d)" && pwd)"
BODY_FILE="$TMP/body"
ACT_DIR="$TMP/act"
mkdir -p "$ACT_DIR"

NOGH_DIR="$TMP/nogh"
mkdir -p "$NOGH_DIR"
printf '#!/bin/sh\necho "gh must not be called: $*" >&2\nexit 99\n' > "$NOGH_DIR/gh"
chmod +x "$NOGH_DIR/gh"
PATH="$NOGH_DIR:$PATH"

FAKE_CLAUDE="$TMP/fake-claude.sh"
cat > "$FAKE_CLAUDE" <<'EOF'
#!/bin/bash
OUTBOX=""
for a in "$@"; do
  case "$a" in Edit\(//*/outbox/\*\*\)) OUTBOX="/${a#Edit(//}"; OUTBOX="${OUTBOX%/\*\*)}" ;; esac
done
if [ -n "$OUTBOX" ]; then
  for f in "$ACT_DIR"/*; do [ -f "$f" ] && mv "$f" "$OUTBOX/"; done
fi
printf '{"type":"system","session_id":"s1"}\n'
printf '{"type":"assistant","session_id":"s1","message":{"content":[{"type":"text","text":"ok"}]}}\n'
printf '{"type":"result","session_id":"s1","result":"ok","usage":{"input_tokens":1,"output_tokens":1}}\n'
EOF
chmod +x "$FAKE_CLAUDE"
export FLEET_BOARD_CLAUDE="$FAKE_CLAUDE" ACT_DIR

REPO="$(cd -P "$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXX")" && pwd)"
git init -q "$REPO"
git -C "$REPO" config user.email t@example.com
git -C "$REPO" config user.name T
printf 'board:\n  repo: acme/toy\nworktrees:\n  dir: .fw\n' > "$REPO/.fleet-board.yml"
git -C "$REPO" add .fleet-board.yml
git -C "$REPO" commit -q -m initial
HEAD_SHA="$(git -C "$REPO" rev-parse HEAD)"
git -C "$REPO" update-ref refs/remotes/origin/main "$HEAD_SHA"
B="$REPO/.fleet-board"
mkdir -p "$B/cards" "$B/active"
echo 100 > "$B/next"

seed() { # <n> <state> [extra jq object]
  local extra="${3:-}"; [ -n "$extra" ] || extra='{}'
  jq -nc --argjson n "$1" --arg s "$2" --argjson x "$extra" \
    '{number:$n,title:("card " + ($n|tostring)),state:$s,labels:[],body:"## Why\nw\n\n## Scope\n- `old/path.py`\n",
      acceptance:["old item"],blocked_by:[],comments:[],updated_at:"2026-11-11T10:00:00Z"} + $x' > "$B/cards/$1.json"
}
cardq() { jq -r "$2" "$B/cards/$1.json"; }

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
}
wait_idle() {
  for _ in $(seq 1 80); do
    api GET "/api/architect/$1"
    [ "$(jq -r .running "$BODY_FILE" 2>/dev/null)" = false ] && return 0
    sleep 0.1
  done
}
rewrite() { # <n> <scope> [summary]: the JSON of a rewrite-<n>.json
  jq -nc --argjson n "$1" --arg s "$2" --arg m "${3:-because the plan changed}" \
    '{card:$n,scope:$s,acceptance:["new item one","new item two"],summary:$m}'
}
OKSCOPE='- `new/path.py`'
offer() { # <conversation> <file name>:<json>...
  local conv="$1"; shift
  local spec
  for spec in "$@"; do printf '%s' "${spec#*:}" > "$ACT_DIR/${spec%%:*}"; done
  api POST "/api/architect/$conv/messages" '{"text":"change a card"}'
  wait_idle "$conv"
}
lastturn() { jq -c '[.turns[] | select(.role == "assistant")] | last' "$BODY_FILE"; }
newconv() { api POST /api/architect '{}'; jq -r .id "$BODY_FILE"; }
nmoves() { cardq "$1" '[.comments[]? | select(.body | startswith("Waiting for a person: approve this rewrite"))] | length'; }

echo "Case: a valid rewrite for a Backlog card"
seed 12 backlog
C="$(newconv)"
offer "$C" "rewrite-12.json:$(rewrite 12 "$OKSCOPE" 'Scope moves to new/path.py')"
check "the proposal source is architect" "$(cardq 12 .proposal.source)" architect
check "the proposal from is backlog" "$(cardq 12 .proposal.from)" backlog
check "the proposal kind is rewrite" "$(cardq 12 .proposal.kind)" rewrite
check "the proposal head is 40 hex" "$(cardq 12 '.proposal.head | test("^[0-9a-f]{40}$")')" true
check "the proposal head is the default branch's head" "$(cardq 12 .proposal.head)" "$HEAD_SHA"
check "the card is Blocked" "$(cardq 12 .state)" blocked
check "no blocked_from is written" "$(grep -c blocked_from "$B/cards/12.json")" 0
check "one waiting comment" "$(nmoves 12)" 1
check "the comment holds the summary" "$(cardq 12 '[.comments[] | select(.body | startswith("Waiting for a person")) | .body | contains("Scope moves to new/path.py")] | first')" true
check "the comment shows the proposed Scope" "$(cardq 12 '[.comments[] | select(.body | startswith("Waiting for a person")) | .body | contains("new/path.py")] | first')" true
check "the comment shows the current Scope" "$(cardq 12 '[.comments[] | select(.body | startswith("Waiting for a person")) | .body | contains("old/path.py")] | first')" true
check "the turn's rewrites holds the card and summary" "$(lastturn | jq -c .rewrites)" '[{"card":12,"summary":"Scope moves to new/path.py"}]'
check "nothing is dropped" "$(lastturn | jq '(.dropped // []) | length')" 0

echo "Case: approving through the page's route"
api POST /api/cards/12/premise/approve '{}'
check "approve answers 200" "$LAST_CODE" 200
check "the card is back in Backlog" "$(cardq 12 .state)" backlog
check "the Scope is the proposed one" "$(cardq 12 '.body | contains("new/path.py") and (contains("old/path.py") | not)')" true
check "the acceptance is the proposed one" "$(cardq 12 '.acceptance | join("|")')" "new item one|new item two"
check "the proposal is cleared" "$(cardq 12 .proposal)" null

echo "Case: rejecting through the page's route"
seed 12 backlog
C="$(newconv)"
offer "$C" "rewrite-12.json:$(rewrite 12 "$OKSCOPE")"
check "the card waits in Blocked" "$(cardq 12 .state)" blocked
api POST /api/cards/12/premise/reject '{}'
check "reject answers 200" "$LAST_CODE" 200
check "the card is back in Backlog" "$(cardq 12 .state)" backlog
check "the Scope is unchanged" "$(cardq 12 '.body | contains("old/path.py") and (contains("new/path.py") | not)')" true
check "the acceptance is unchanged" "$(cardq 12 '.acceptance | join("|")')" "old item"

echo "Case: a Ready card"
seed 12 ready
C="$(newconv)"
offer "$C" "rewrite-12.json:$(rewrite 12 "$OKSCOPE")"
check "from is ready" "$(cardq 12 .proposal.from)" ready
check "the card is Blocked" "$(cardq 12 .state)" blocked
api POST /api/cards/12/premise/approve '{}'
check "approving returns the card to Ready" "$(cardq 12 .state)" ready

echo "Case: a card in In Review is dropped"
seed 12 in_review
C="$(newconv)"
offer "$C" "rewrite-12.json:$(rewrite 12 "$OKSCOPE")"
check "the reason is shown" "$(lastturn | jq -r '.dropped[0].reason')" "C12 is in_review; only a Backlog or Ready card can be rewritten"
check "the card is unchanged" "$(cardq 12 '[.state, .proposal] | tostring')" '["in_review",null]'
check "the turn has no rewrites" "$(lastturn | jq '(.rewrites // []) | length')" 0

echo "Case: a card with a pull request is dropped"
seed 12 ready '{"pr_url":"https://github.com/acme/toy/pull/5"}'
C="$(newconv)"
offer "$C" "rewrite-12.json:$(rewrite 12 "$OKSCOPE")"
check "the reason is shown" "$(lastturn | jq -r '.dropped[0].reason')" "C12 has a pull request"
check "the card is unchanged" "$(cardq 12 '[.state, .proposal] | tostring')" '["ready",null]'

echo "Case: a card holding a premise-check proposal is dropped"
seed 12 blocked '{"proposal":{"kind":"rewrite","scope":"- `p/q.py`","acceptance":["a"],"summary":"s","head":"'"$HEAD_SHA"'","at":"2026-11-11T10:00:00Z"}}'
C="$(newconv)"
offer "$C" "rewrite-12.json:$(rewrite 12 "$OKSCOPE")"
check "the reason is shown" "$(lastturn | jq -r '.dropped[0].reason')" "C12 already has a premise-check proposal"
check "that proposal is unchanged" "$(cardq 12 '.proposal.scope')" '- `p/q.py`'
check "the proposal has no source" "$(cardq 12 '.proposal | has("source")')" false

echo "Case: a card that does not exist is dropped"
C="$(newconv)"
offer "$C" "rewrite-99.json:$(rewrite 99 "$OKSCOPE")"
check "a reason is shown" "$(lastturn | jq -r '.dropped[0].name')" "rewrite-99.json"
check "no card 99 appears" "$([ -e "$B/cards/99.json" ] && echo yes || echo no)" no

echo "Case: a second rewrite replaces the first"
seed 12 backlog
C="$(newconv)"
offer "$C" "rewrite-12.json:$(rewrite 12 "$OKSCOPE" 'first')"
offer "$C" "rewrite-12.json:$(rewrite 12 '- `newer/path.py`' 'second')"
check "the stored proposal is the second" "$(cardq 12 .proposal.summary)" second
check "the proposal from is still backlog" "$(cardq 12 .proposal.from)" backlog
check "the card is still Blocked" "$(cardq 12 .state)" blocked
check "still one waiting comment" "$(nmoves 12)" 1
check "the second turn lists the rewrite" "$(lastturn | jq -c '.rewrites | map(.card)')" '[12]'

echo "Case: a Scope naming no path is dropped"
seed 12 backlog
C="$(newconv)"
offer "$C" "rewrite-12.json:$(rewrite 12 'somewhere in the code')"
check "the reason is shown" "$(lastturn | jq -r '.dropped[0].reason')" "Scope names no repository path"
check "the card is unchanged" "$(cardq 12 '[.state, .proposal] | tostring')" '["backlog",null]'

echo "Case: the chat draws a rewrite"
command -v node >/dev/null 2>&1 || { echo "skipped: node not on PATH"; echo "passed: $PASS failed: $FAIL"; [ "$FAIL" -eq 0 ]; exit; }
DRIVER="$TMP/driver.js"
cat > "$DRIVER" <<'JS'
"use strict";
const path = require("node:path");
const loadBoard = require(path.join(process.argv[2], "board-interaction-harness.js"));
const boardJs = path.join(process.argv[3], "board.js");
process.on("unhandledRejection", () => {});
const ok = (name, cond, info) => console.log((cond ? "ok   " : "FAIL ") + name + (cond ? "" : "\t" + info));
(async () => {
  const states = [{key: "backlog", name: "Backlog"}, {key: "ready", name: "Ready"}];
  const h = loadBoard(boardJs, async (url, opts) => {
    let data;
    if (url === "/api/board") data = {repo: "acme/toy", states, cards: [], run: {state: "idle"}};
    else if (url === "/api/architect" && opts.method === "POST") data = {id: "c1"};
    else if (url === "/api/architect/c1/messages") data = {running: true};
    else if (url === "/api/architect/c1") data = {running: false, turns: [
      {role: "user", text: "hi"},
      {role: "assistant", text: "here", rewrites: [{card: 12, summary: "Scope moves"}, {card: 13, summary: "Another"}]}]};
    else throw new Error("Unexpected request: " + opts.method + " " + url);
    return {ok: true, status: 200, json: async () => data};
  });
  const runTimers = async () => { const t = h.timers.splice(0); for (const fn of t) { try { await fn(); } catch (e) {} } await h.flush(); };
  await h.flush();
  try {
    await h.$("plan-btn").fire("click");
    h.$("pl-input").value = "hi";
    await h.$("pl-send").fire("click");
    await runTimers(); await runTimers();
    const all = h.$("pl-transcript").all();
    const links = all.filter(n => n.tagName === "A" && /^\/cards\/1[23]$/.test(n.getAttribute("href") || ""));
    ok("one link per rewrite to /cards/<n>", links.length === 2, "links " + links.length);
    ok("the summary is shown", all.some(n => /Scope moves/.test(n.textContent || "")), "no summary");
  } catch (e) {
    ok("the chat drew the rewrites without an error", false, String(e && e.message || e));
  }
})();
JS
OUT="$(node "$DRIVER" "$SCRIPT_DIR" "$STATIC" 2>&1)"
while IFS= read -r line; do
  case "$line" in
    "ok   "*) pass "${line#ok   }" ;;
    "FAIL "*) fail "${line#FAIL }" "" ;;
  esac
done <<EOF
$OUT
EOF
case "$OUT" in *"ok   "*) ;; *) fail "driver produced results" "$OUT" ;; esac

echo
echo "passed: $PASS failed: $FAIL"
[ "$FAIL" -eq 0 ]
