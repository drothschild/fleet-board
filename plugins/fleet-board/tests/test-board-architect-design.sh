#!/usr/bin/env bash
#
# Plain-bash tests for the Architect proposing a design (card 580): a design.md in the outbox of an
# epic's conversation becomes a design proposal, the page's routes show, approve and reject it, and
# the chat draws Approve and Reject. A real server process on a toy repo; epics are built through the
# contract script; a fake claude moves the files in $ACT_DIR into the outbox its argv names.
# Needs python3, curl, jq, node.
#
# Usage: bash plugins/fleet-board/tests/test-board-architect-design.sh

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
B="$REPO/.fleet-board"
mkdir -p "$B/cards" "$B/active"
echo 10 > "$B/next"

EPIC="$SCRIPTS/epic"".sh"
mkepic() { # <title> <intent> <design text>
  printf '%s' "$1" > "$TMP/t.txt"; printf '%s' "$2" > "$TMP/i.txt"; printf '%s' "$3" > "$TMP/d.txt"
  (cd "$REPO" && bash "$EPIC" create --title-file "$TMP/t.txt" --intent-file "$TMP/i.txt" --design-file "$TMP/d.txt" >/dev/null)
}
mkepic "Billing" "Ship invoices." $'Line one\nLine two\nLine three\n'
mkepic "Second" "Another intent." $'Second design\n'
printf '{"card":2,"pr":5,"built":"b"}\n' > "$B/epics/1/log.jsonl"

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
offer() { # <conversation> <file name>:<text>
  local conv="$1"; shift
  local spec
  for spec in "$@"; do printf '%s' "${spec#*:}" > "$ACT_DIR/${spec%%:*}"; done
  api POST "/api/architect/$conv/messages" '{"text":"change the design"}'
  wait_idle "$conv"
}
lastturn() { jq -c '[.turns[] | select(.role == "assistant")] | last' "$BODY_FILE"; }
epicq() { jq -r "$1" "$B/epics/$2/epic.json"; }

api POST /api/epics/1/conversation '{}'
C1="$(jq -r .id "$BODY_FILE")"
api POST /api/epics/2/conversation '{}'
C2="$(jq -r .id "$BODY_FILE")"
api POST /api/architect '{}'
PLAIN="$(jq -r .id "$BODY_FILE")"

NEWDESIGN=$'Line one\nLine 2 changed\nLine three\nLine four\n'

echo "Case: a design.md in an epic's conversation becomes a proposal"
offer "$C1" "design.md:$NEWDESIGN"
check "the turn's design_proposal is a pid" "$(lastturn | jq -r '.design_proposal | type')" string
PID="$(lastturn | jq -r .design_proposal)"
api GET "/api/architect/$C1/design/$PID"
check "GET answers 200" "$LAST_CODE" 200
check "the status is open" "$(jq -r .status "$BODY_FILE")" open
check "base_rev is the epic's design_rev" "$(jq -r .base_rev "$BODY_FILE")" "$(epicq .design_rev 1)"
check "nothing is dropped" "$(api GET "/api/architect/$C1"; lastturn | jq '(.dropped // []) | length')" 0
check "the proposal is kept as design-proposals/<pid>.md" "$(cat "$B/epics/1/conversation/design-proposals/$PID.md")" "${NEWDESIGN%$'\n'}"

echo "Case: GET returns the proposed text and the current design"
api GET "/api/architect/$C1/design/$PID"
check "pid" "$(jq -r .pid "$BODY_FILE")" "$PID"
check "current_rev" "$(jq -r .current_rev "$BODY_FILE")" 1
check "text is the proposed design" "$(jq -r .text "$BODY_FILE")" "${NEWDESIGN%$'\n'}"
check "current is the epic's design" "$(jq -r .current "$BODY_FILE")" "$(cat "$B/epics/1/design.md")"
api GET "/api/architect/$C1/design/nosuch"
check "an unknown pid is 404" "$LAST_CODE" 404

echo "Case: a conversation with no epic drops design.md"
offer "$PLAIN" "design.md:$NEWDESIGN"
check "the reason is shown" "$(lastturn | jq -r '.dropped[0].reason')" "this conversation has no epic"
check "the name is design.md" "$(lastturn | jq -r '.dropped[0].name')" design.md
check "the turn has no design_proposal" "$(lastturn | jq 'has("design_proposal")')" false

echo "Case: an empty design.md is dropped"
offer "$C2" "design.md:"
check "the turn has no design_proposal" "$(lastturn | jq 'has("design_proposal")')" false
check "the file is dropped" "$(lastturn | jq -r '.dropped[0].name')" design.md
offer "$C2" "design.md:   "
check "a blank design.md has no design_proposal" "$(lastturn | jq 'has("design_proposal")')" false

echo "Case: a design.md over 200 KiB is dropped"
head -c 204900 /dev/zero | tr '\0' 'x' > "$TMP/big.md"
offer "$C2" "design.md:$(cat "$TMP/big.md")"
check "the turn has no design_proposal" "$(lastturn | jq 'has("design_proposal")')" false
check "the reason names the limit" "$(lastturn | jq -r '.dropped[0].reason')" "larger than 200 KiB"

echo "Case: approving an open proposal"
cp "$B/epics/1/design.md" "$TMP/old-design.md"
INTENT_BEFORE="$(jq -c .intent "$B/epics/1/epic.json")"
LOG_BEFORE="$(cat "$B/epics/1/log.jsonl")"
api POST "/api/architect/$C1/design/$PID/approve" '{}'
check "approve answers 200" "$LAST_CODE" 200
check "design_rev rose by one" "$(epicq .design_rev 1)" 2
check "design.md is the proposed text" "$(cat "$B/epics/1/design.md")" "${NEWDESIGN%$'\n'}"
check "the old text is kept under revisions/" "$(cmp -s "$B/epics/1/revisions/1.md" "$TMP/old-design.md" && echo same || echo differs)" same
check "log.jsonl is unchanged" "$(cat "$B/epics/1/log.jsonl")" "$LOG_BEFORE"
check "the intent is unchanged" "$(jq -c .intent "$B/epics/1/epic.json")" "$INTENT_BEFORE"
api GET "/api/architect/$C1/design/$PID"
check "the proposal is approved" "$(jq -r .status "$BODY_FILE")" approved

echo "Case: approving when the revision has moved"
offer "$C1" "design.md:$(printf 'Proposal A\n')"
PA="$(lastturn | jq -r .design_proposal)"
offer "$C1" "design.md:$(printf 'Proposal B\n')"
PB="$(lastturn | jq -r .design_proposal)"
api POST "/api/architect/$C1/design/$PA/approve" '{}'
check "the first approve answers 200" "$LAST_CODE" 200
SETTLED="$(cat "$B/epics/1/design.md")"
api POST "/api/architect/$C1/design/$PB/approve" '{}'
check "the stale approve answers 409" "$LAST_CODE" 409
check "the error names both revisions" "$(jq -r .error "$BODY_FILE")" "the design changed since this was proposed (revision 2, now 3)"
check "design.md is unchanged" "$(cat "$B/epics/1/design.md")" "$SETTLED"
check "design_rev is unchanged" "$(epicq .design_rev 1)" 3
api GET "/api/architect/$C1/design/$PB"
check "the stale proposal stays open" "$(jq -r .status "$BODY_FILE")" open

echo "Case: rejecting"
REV_BEFORE="$(epicq .design_rev 1)"
api POST "/api/architect/$C1/design/$PB/reject" '{}'
check "reject answers 200" "$LAST_CODE" 200
api GET "/api/architect/$C1/design/$PB"
check "the proposal is rejected" "$(jq -r .status "$BODY_FILE")" rejected
check "design_rev is unchanged" "$(epicq .design_rev 1)" "$REV_BEFORE"
check "design.md is unchanged" "$(cat "$B/epics/1/design.md")" "$SETTLED"

echo "Case: approving a rejected proposal"
api POST "/api/architect/$C1/design/$PB/approve" '{}'
check "approve answers 409" "$LAST_CODE" 409
check "design_rev is unchanged" "$(epicq .design_rev 1)" "$REV_BEFORE"

echo "Case: approving a rejected proposal whose base revision is current"
offer "$C1" "design.md:$(printf 'Proposal C\n')"
PC="$(lastturn | jq -r .design_proposal)"
api POST "/api/architect/$C1/design/$PC/reject" '{}'
check "reject of the current-base proposal answers 200" "$LAST_CODE" 200
SETTLED_C="$(cat "$B/epics/1/design.md")"
api POST "/api/architect/$C1/design/$PC/approve" '{}'
check "approve answers 409" "$LAST_CODE" 409
check "the error names the status" "$(jq -r .error "$BODY_FILE")" "design proposal $PC is already rejected"
check "design.md is unchanged" "$(cat "$B/epics/1/design.md")" "$SETTLED_C"
check "design_rev is unchanged" "$(epicq .design_rev 1)" "$REV_BEFORE"

echo "Case: the chat draws Approve and Reject"
command -v node >/dev/null 2>&1 || { echo "skipped: node not on PATH"; echo "passed: $PASS failed: $FAIL"; [ "$FAIL" -eq 0 ]; exit; }
DRIVER="$TMP/driver.js"
cat > "$DRIVER" <<'JS'
"use strict";
const path = require("node:path");
const loadBoard = require(path.join(process.argv[2], "board-interaction-harness.js"));
const boardJs = path.join(process.argv[3], "board.js");
process.on("unhandledRejection", () => {});
const ok = (name, cond, info) => console.log((cond ? "ok   " : "FAIL ") + name + (cond ? "" : "\t" + info));
async function run(status) {
  const states = [{key: "backlog", name: "Backlog"}, {key: "ready", name: "Ready"}];
  const h = loadBoard(boardJs, async (url, opts) => {
    let data;
    if (url === "/api/board") data = {repo: "acme/toy", states, cards: [], run: {state: "idle"}};
    else if (url === "/api/architect" && opts.method === "POST") data = {id: "c1"};
    else if (url === "/api/architect/c1/messages") data = {running: true};
    else if (url === "/api/architect/c1/design/p1") data = {pid: "p1", status, base_rev: 1, current_rev: 1,
      text: "Line one\nLine 2 changed\n", current: "Line one\nLine two\n"};
    else if (url === "/api/architect/c1") data = {running: false, turns: [
      {role: "user", text: "hi"}, {role: "assistant", text: "here", design_proposal: "p1"}]};
    else throw new Error("Unexpected request: " + opts.method + " " + url);
    return {ok: true, status: 200, json: async () => data};
  });
  const runTimers = async () => { const t = h.timers.splice(0); for (const fn of t) { try { await fn(); } catch (e) {} } await h.flush(); };
  await h.flush();
  await h.$("plan-btn").fire("click");
  h.$("pl-input").value = "hi";
  await h.$("pl-send").fire("click");
  await runTimers(); await runTimers(); await runTimers();
  return h.$("pl-transcript").all();
}
const labels = (all, want) => all.filter(n => n.tagName === "BUTTON" && (n.textContent || "") === want).length;
(async () => {
  try {
    const open = await run("open");
    ok("an open proposal has Approve", labels(open, "Approve") === 1, "Approve " + labels(open, "Approve"));
    ok("an open proposal has Reject", labels(open, "Reject") === 1, "Reject " + labels(open, "Reject"));
    ok("the proposed text is shown", open.some(n => /Line 2 changed/.test(n.textContent || "")), "no text");
    const done = await run("approved");
    ok("an approved proposal has no Approve", labels(done, "Approve") === 0, "Approve " + labels(done, "Approve"));
    ok("an approved proposal has no Reject", labels(done, "Reject") === 0, "Reject " + labels(done, "Reject"));
    ok("an approved proposal shows its outcome", done.some(n => /approved/i.test(n.textContent || "")), "no outcome");
  } catch (e) {
    ok("the chat drew the proposal without an error", false, String(e && e.message || e));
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
