#!/usr/bin/env bash
#
# Plain-bash tests for the offer to make an epic after a conversation with no epic creates its second card
# (card 583): offer_epic in the create reply, epic-offer/draft, /accept and /decline, and the page's question.
# A real server process on a toy repo with epics; a fake claude puts the files in $ACT_DIR into the outbox
# its argv names, and answers the epic proposal turn with JSON. Needs python3, curl, jq, node.
#
# Usage: bash plugins/fleet-board/tests/test-board-architect-epic-offer.sh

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
PROMPT_FILE="$TMP/prompt"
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
for a in "$@"; do last="$a"; done
case "$last" in
  "Propose an epic"*)
    printf '%s' "$last" > "$PROMPT_FILE.epic"
    printf '{"type":"system","session_id":"s2"}\n'
    printf '{"type":"assistant","session_id":"s2","message":{"content":[{"type":"text","text":"{\\"title\\":\\"Invoices\\",\\"intent\\":\\"Draft intent from the session.\\",\\"design\\":\\"Draft design.\\"}"}]}}\n'
    printf '{"type":"result","session_id":"s2","result":"ok","usage":{"input_tokens":1,"output_tokens":1}}\n'
    exit 0 ;;
esac
printf '%s' "$last" > "$PROMPT_FILE"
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
export FLEET_BOARD_CLAUDE="$FAKE_CLAUDE" PROMPT_FILE ACT_DIR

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
printf 'Billing' > "$TMP/t.txt"; printf 'Ship invoices.' > "$TMP/i.txt"
(cd "$REPO" && bash "$SCRIPTS/epic.sh" create --title-file "$TMP/t.txt" --intent-file "$TMP/i.txt" >/dev/null)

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
cardjson() { # <title>
  jq -nc --arg t "$1" '{title:$t,why:"because",scope:["plugins/x/run.sh"],acceptance:["it runs"],depends_on:[],labels:[]}'
}
offer() { # <conversation> <file name>:<json>...
  local conv="$1"; shift
  local spec
  for spec in "$@"; do printf '%s' "${spec#*:}" > "$ACT_DIR/${spec%%:*}"; done
  api POST "/api/architect/$conv/messages" '{"text":"a card please"}'
  wait_idle "$conv"
}
draft_id() { # <conversation> <index>
  api GET "/api/architect/$1"
  jq -r '[.turns[].drafts // [] | .[]] | map(.draft_id) | join(" ")' "$BODY_FILE" | cut -d' ' -f"$2"
}
create_n() { # <conversation> <index>: creates the nth draft; leaves the reply in BODY_FILE
  local d
  d="$(draft_id "$1" "$2")"
  api POST "/api/architect/$1/drafts/$d/create" '{"state":"backlog"}'
}
new_conv() { api POST /api/architect '{}'; jq -r .id "$BODY_FILE"; }

PC="$(new_conv)"
offer "$PC" "card-a.json:$(cardjson 'First card')" "card-b.json:$(cardjson 'Second card')" "card-c.json:$(cardjson 'Third card')"

echo "Case: the first and the second create in a conversation with no epic"
create_n "$PC" 1
check "the first create answers 200" "$LAST_CODE" 200
N1="$(jq -r .number "$BODY_FILE")"
check "the reply to the first create has no offer_epic" "$(jq -r '.offer_epic // false' "$BODY_FILE")" false
create_n "$PC" 2
N2="$(jq -r .number "$BODY_FILE")"
check "the reply to the second create has offer_epic true" "$(jq -r '.offer_epic // false' "$BODY_FILE")" true

echo "Case: in the conversation of an epic there is no offer"
api POST /api/epics/1/conversation '{}'
EC="$(jq -r .id "$BODY_FILE")"
offer "$EC" "card-a.json:$(cardjson 'Epic one')" "card-b.json:$(cardjson 'Epic two')"
create_n "$EC" 1
check "no offer_epic on the first create in an epic conversation" "$(jq -r '.offer_epic // false' "$BODY_FILE")" false
create_n "$EC" 2
check "no offer_epic on the second create in an epic conversation" "$(jq -r '.offer_epic // false' "$BODY_FILE")" false

echo "Case: epic-offer/draft proposes a title, intent and design"
api POST "/api/architect/$PC/epic-offer/draft" '{}'
check "draft answers 200" "$LAST_CODE" 200
check "title is not empty" "$(jq -r '.title | length > 0' "$BODY_FILE")" true
check "intent is not empty" "$(jq -r '.intent | length > 0' "$BODY_FILE")" true
check "design is not empty" "$(jq -r '.design | length > 0' "$BODY_FILE")" true
check "the proposal turn names the cards created so far" "$(grep -c "Second card" "$PROMPT_FILE.epic")" 1

echo "Case: epic-offer/accept stores the edited text"
api POST "/api/architect/$PC/epic-offer/accept" '{"title":"Invoices","intent":"Edited by the owner.","design":"Owner design."}'
check "accept answers 200" "$LAST_CODE" 200
EID="$(jq -r .epic "$BODY_FILE")"
check "the answer holds the epic id" "$([[ "$EID" =~ ^[0-9]+$ ]] && echo yes || echo no)" yes
check "the epic's intent is the edited text" "$(jq -r .intent "$B/epics/$EID/epic.json")" "Edited by the owner."
check "the first card has the epic" "$(jq -r .epic "$B/cards/$N1.json")" "$EID"
check "the second card has the epic" "$(jq -r .epic "$B/cards/$N2.json")" "$EID"
check "the conversation's folder is under the epic" "$([ -d "$B/epics/$EID/conversation" ] && echo yes || echo no)" yes
check "the epic's conversation is its id" "$(jq -r .conversation "$B/epics/$EID/epic.json")" "$PC"

echo "Case: accept in a conversation that already has an epic"
api POST "/api/architect/$PC/epic-offer/accept" '{"title":"Again","intent":"x","design":"y"}'
check "accept answers 409" "$LAST_CODE" 409
api POST "/api/architect/$EC/epic-offer/accept" '{"title":"Again","intent":"x","design":"y"}'
check "accept in epic 1's conversation answers 409" "$LAST_CODE" 409

echo "Case: decline stops the offer"
QC="$(new_conv)"
offer "$QC" "card-a.json:$(cardjson 'Q one')" "card-b.json:$(cardjson 'Q two')" "card-c.json:$(cardjson 'Q three')"
create_n "$QC" 1
create_n "$QC" 2
check "the second create offers" "$(jq -r '.offer_epic // false' "$BODY_FILE")" true
api POST "/api/architect/$QC/epic-offer/decline" '{}'
check "decline answers 200" "$LAST_CODE" 200
check "meta.json records declined" "$(jq -r .epic_offer "$TMP/logs/web/acme-toy/architect/$QC/meta.json")" declined
create_n "$QC" 3
check "the reply to a third create has no offer_epic" "$(jq -r '.offer_epic // false' "$BODY_FILE")" false

echo "Case: the page asks Make these an epic?"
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
  const draft = (id, title) => ({draft_id: id, title, why: "w", scope: ["a/b.py"], acceptance: ["x"], depends_on: [], labels: [], created: null});
  let creates = 0;
  const calls = [];
  const h = loadBoard(boardJs, async (url, opts) => {
    const method = (opts && opts.method) || "GET";
    let data = {};
    if (url === "/api/board") data = {repo: "acme/toy", states, cards: [], run: {state: "idle"}};
    else if (url === "/api/architect" && method === "POST") data = {id: "c1"};
    else if (url === "/api/architect/c1/messages") data = {running: true};
    else if (url === "/api/architect/c1") data = {running: false, turns: [
      {role: "assistant", text: "here", drafts: [draft("d1", "First"), draft("d2", "Second")]}]};
    else if (url.endsWith("/create")) { creates++; data = creates >= 2 ? {number: 50 + creates, offer_epic: true} : {number: 50 + creates}; }
    else if (url.indexOf("/epic-offer/") > 0) { calls.push(method + " " + url); data = {}; }
    else throw new Error("Unexpected request: " + method + " " + url);
    return {ok: true, status: 200, json: async () => data};
  });
  const tick = async () => { const t = h.timers.splice(0); for (const fn of t) { try { await fn(); } catch (e) {} } await h.flush(); };
  const text = () => h.$("pl-transcript").all().map(n => n.textContent || "").join("|");
  const nodes = cls => h.$("pl-transcript").querySelectorAll("." + cls);
  try {
    await h.flush();
    await h.$("plan-btn").fire("click");
    h.$("pl-input").value = "hi";
    await h.$("pl-send").fire("click");
    await tick(); await tick();
    const press = cls => { const b = nodes(cls)[0]; for (const fn of b.listeners.click) fn({target: b, preventDefault() {}}); return h.flush(); };
    await press("pl-draft-create");
    ok("the page does not ask after the first create", text().indexOf("Make these an epic?") < 0, text());
    await press("pl-draft-create");
    ok("the page asks Make these an epic? after the second create", text().indexOf("Make these an epic?") >= 0, text());
    const labels = h.$("pl-transcript").all().filter(n => n.tagName === "BUTTON").map(b => b.textContent.trim());
    ok("the question has Yes and No", labels.indexOf("Yes") >= 0 && labels.indexOf("No") >= 0, labels.join("|"));
  } catch (e) {
    ok("the page ran the offer without an error", false, String(e && e.stack || e));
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
