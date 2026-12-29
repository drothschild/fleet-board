#!/usr/bin/env bash
#
# Plain-bash tests for card drafts in an Architect conversation (card 578): editing a draft, creating it
# (one and all), the epic, the linter, the system line in the next prompt, and how the chat draws a draft.
# A real server process on a toy repo with epics; a fake claude puts the files in $ACT_DIR into the
# outbox its argv names. Needs python3, curl, jq, node.
#
# Usage: bash plugins/fleet-board/tests/test-board-architect-card-drafts.sh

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
jq -nc '{number:1,title:"existing",state:"backlog",labels:[],body:"## Scope\n- `a/b.py`",acceptance:["x"],
  blocked_by:[],updated_at:"2026-11-11T10:00:00Z"}' > "$B/cards/1.json"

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
cardjson() { # <title> <acceptance json> [depends_on json]
  jq -nc --arg t "$1" --argjson a "$2" --argjson d "${3:-[]}" \
    '{title:$t,why:"because",scope:["plugins/x/run.sh"],acceptance:$a,depends_on:$d,labels:["l1"]}'
}
offer() { # <conversation> <file name>:<json>...: the fake claude drops the files in the outbox on the next turn
  local conv="$1"; shift
  local spec
  for spec in "$@"; do printf '%s' "${spec#*:}" > "$ACT_DIR/${spec%%:*}"; done
  api POST "/api/architect/$conv/messages" '{"text":"a card please"}'
  wait_idle "$conv"
}
drafts() { jq -r '[.turns[].drafts // [] | .[]] | map(.draft_id) | join(" ")' "$BODY_FILE"; }
draft_id() { # <conversation> <index>
  api GET "/api/architect/$1"; drafts | cut -d' ' -f"$2"
}

api POST /api/epics/1/conversation '{}'
EC="$(jq -r .id "$BODY_FILE")"
api POST /api/architect '{}'
PC="$(jq -r .id "$BODY_FILE")"

echo "Case: PATCH edits a draft that is not created"
offer "$PC" "card-a.json:$(cardjson 'Plain card' '["it runs"]' '[1]')"
D1="$(draft_id "$PC" 1)"
api PATCH "/api/architect/$PC/drafts/$D1" '{"title":"Renamed card"}'
check "PATCH answers 200" "$LAST_CODE" 200
api GET "/api/architect/$PC"
check "the next GET returns the new title" "$(jq -r '[.turns[].drafts // [] | .[]][0].title' "$BODY_FILE")" "Renamed card"

echo "Case: creating a draft in a conversation with no epic"
api POST "/api/architect/$PC/drafts/$D1/create" '{"state":"backlog"}'
check "create answers 200" "$LAST_CODE" 200
N1="$(jq -r .number "$BODY_FILE")"
check "the answer holds the card number" "$([[ "$N1" =~ ^[0-9]+$ ]] && echo yes || echo no)" yes
check "the card has no epic" "$(jq -r '.epic' "$B/cards/$N1.json")" null
check "the card is in Backlog" "$(jq -r '.state' "$B/cards/$N1.json")" backlog
check "the card holds the draft's title" "$(jq -r '.title' "$B/cards/$N1.json")" "Renamed card"
check "the card's acceptance is the draft's" "$(jq -c '.acceptance' "$B/cards/$N1.json")" '["it runs"]'
check "the card's blocked_by is the draft's depends_on" "$(jq -c '.blocked_by' "$B/cards/$N1.json")" '[1]'
check "the body has the Why and Scope sections" "$(jq -r '.body' "$B/cards/$N1.json" | grep -cE '^## (Why|Scope)$')" 2
api PATCH "/api/architect/$PC/drafts/$D1" '{"title":"Too late"}'
check "PATCH on a created draft answers 409" "$LAST_CODE" 409

echo "Case: creating the same draft twice"
before="$(ls "$B/cards" | wc -l | tr -d ' ')"
api POST "/api/architect/$PC/drafts/$D1/create" '{"state":"backlog"}'
check "the second create returns the first number" "$(jq -r .number "$BODY_FILE")" "$N1"
check "no second card is made" "$(ls "$B/cards" | wc -l | tr -d ' ')" "$before"
api GET "/api/architect/$PC"
check "the draft records created" "$(jq -r '[.turns[].drafts // [] | .[]][0].created' "$BODY_FILE")" "$N1"

echo "Case: the system line and the next prompt"
check "the conversation holds Created C<n>: <title>" \
  "$(jq -r --arg l "Created C$N1: Renamed card" '[.turns[] | select(.role == "system" and .text == $l)] | length' "$BODY_FILE")" 1
api POST "/api/architect/$PC/messages" '{"text":"and now?"}'
wait_idle "$PC"
check "the next turn's prompt contains the line" "$(grep -c "Created C$N1: Renamed card" "$PROMPT_FILE")" 1

echo "Case: creating a draft in epic 1's conversation"
offer "$EC" "card-b.json:$(cardjson 'Epic card' '["it works"]')"
D2="$(draft_id "$EC" 1)"
api POST "/api/architect/$EC/drafts/$D2/create" '{"state":"ready"}'
N2="$(jq -r .number "$BODY_FILE")"
check "the card's epic is 1" "$(jq -r '.epic' "$B/cards/$N2.json")" 1
check "the card is in Ready" "$(jq -r '.state' "$B/cards/$N2.json")" ready

echo "Case: a device-only acceptance bullet is refused by the card linter"
offer "$PC" "card-c.json:$(cardjson 'Device card' '["verify on device that it renders"]')"
D3="$(drafts_last=$(draft_id "$PC" 2); echo "$drafts_last")"
before="$(ls "$B/cards" | wc -l | tr -d ' ')"
api POST "/api/architect/$PC/drafts/$D3/create" '{"state":"backlog"}'
check "create answers 409" "$LAST_CODE" 409
check "the error is the linter's line for that bullet" "$(jq -r .error "$BODY_FILE" | grep -c '^manual-check: verify on device that it renders$')" 1
check "no card is created" "$(ls "$B/cards" | wc -l | tr -d ' ')" "$before"

echo "Case: create-all stops at the first failure"
api POST /api/architect '{}'
AC="$(jq -r .id "$BODY_FILE")"
offer "$AC" "card-1.json:$(cardjson 'One' '["a"]')" "card-2.json:$(cardjson 'Two' '["verify on device that two works"]')" \
  "card-3.json:$(cardjson 'Three' '["c"]')"
api GET "/api/architect/$AC"
check "three drafts are listed" "$(drafts | wc -w | tr -d ' ')" 3
api POST "/api/architect/$AC/drafts/create-all" '{"state":"backlog"}'
check "the answer reports the first as created" "$(jq -r '.created | length' "$BODY_FILE")" 1
check "the answer reports the failure of the second" "$(jq -r '.failed.error // "" | contains("manual-check")' "$BODY_FILE")" true
api GET "/api/architect/$AC"
check "draft one is created" "$(jq -r '[.turns[].drafts // [] | .[]] | map(select(.title == "One"))[0].created | type' "$BODY_FILE")" number
check "draft two is not created" "$(jq -r '[.turns[].drafts // [] | .[]] | map(select(.title == "Two"))[0].created' "$BODY_FILE")" null
check "draft three is not created" "$(jq -r '[.turns[].drafts // [] | .[]] | map(select(.title == "Three"))[0].created' "$BODY_FILE")" null

echo "Case: the chat draws a draft"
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
  const draft = (id, n, title) => ({draft_id: id, title, why: "w", scope: ["a/b.py"], acceptance: ["x"], depends_on: [], labels: [], created: n});
  const h = loadBoard(boardJs, async (url, opts) => {
    let data;
    if (url === "/api/board") data = {repo: "acme/toy", states, cards: [], run: {state: "idle"}};
    else if (url === "/api/architect" && opts.method === "POST") data = {id: "c1"};
    else if (url === "/api/architect/c1/messages") data = {running: true};
    else if (url === "/api/architect/c1") data = {running: false, turns: [
      {role: "user", text: "hi"},
      {role: "assistant", text: "here", drafts: [draft("d1", null, "Open draft"), draft("d2", 41, "Made draft")], dropped: []}]};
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
    const buttons = all.filter(n => n.tagName === "BUTTON");
    const links = all.filter(n => n.tagName === "A" && n.getAttribute("href") === "/cards/41");
    ok("an uncreated draft has a Create button", buttons.some(b => /^Create$/.test(b.textContent.trim())), buttons.map(b => b.textContent).join("|"));
    ok("a created draft links to /cards/<n>", links.length === 1, "links " + links.length);
    ok("a created draft has no Create button of its own", buttons.filter(b => /^Create$/.test(b.textContent.trim())).length === 1, buttons.map(b => b.textContent).join("|"));
  } catch (e) {
    ok("the chat drew the drafts without an error", false, String(e && e.message || e));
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
