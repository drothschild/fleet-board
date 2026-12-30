#!/usr/bin/env bash
#
# Plain-bash tests for sample layouts and drawn graphics (card 581): sample-<slug>.html and .svg files in the
# outbox become samples of the turn, GET /samples/<conversation>/<sid>/ serves them under a sandbox policy,
# the write routes check the header and Origin for PUT and DELETE too, the owner chooses a sample into the
# epic, and the chat draws each sample of a turn as Option A, Option B. A real server process on a toy repo; a
# fake claude moves the files in $ACT_DIR into the outbox its argv names.
# Needs python3, curl, jq, node.
#
# Usage: bash plugins/fleet-board/tests/test-board-samples.sh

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
PNG="$STATIC/zz-samples-test-$$.png"
for t in python3 curl jq; do command -v "$t" >/dev/null 2>&1 || { echo "skipped: $t not on PATH"; exit 0; }; done

cleanup() {
  [ -z "$SERVER_PID" ] || { kill "$SERVER_PID" 2>/dev/null; wait "$SERVER_PID" 2>/dev/null; }
  rm -rf "$TMP" "$REPO" "$PNG" 2>/dev/null
}
trap cleanup EXIT
pass() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; printf '       %s\n' "$2"; }
check() { # <name> <got> <want>
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "want '$3' got '$2'"; fi
}

TMP="$(cd -P "$(mktemp -d)" && pwd)"
BODY_FILE="$TMP/body"
HEAD_FILE="$TMP/head"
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
epicread() { (cd "$REPO" && bash "$EPIC" read "$1"); }
mkepic "Billing" "Ship invoices." $'Line one\n'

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
raw() { # <method> <path> [curl args...]: no X-Fleet-Board header unless given; headers go to HEAD_FILE
  local m="$1" p="$2"; shift 2
  : > "$BODY_FILE"
  LAST_CODE="$(curl -s --path-as-is -o "$BODY_FILE" -D "$HEAD_FILE" -w '%{http_code}' -X "$m" "$@" "http://127.0.0.1:$PORT$p")"
}
header() { # <name>: the value of a response header from HEAD_FILE
  grep -i "^$1:" "$HEAD_FILE" | head -n 1 | sed -e "s/^[^:]*: *//" -e 's/\r$//'
}
wait_idle() {
  for _ in $(seq 1 80); do
    api GET "/api/architect/$1"
    [ "$(jq -r .running "$BODY_FILE" 2>/dev/null)" = false ] && return 0
    sleep 0.1
  done
}
offer() { # <conversation> <file name>:<text>...
  local conv="$1"; shift
  local spec
  for spec in "$@"; do printf '%s' "${spec#*:}" > "$ACT_DIR/${spec%%:*}"; done
  api POST "/api/architect/$conv/messages" '{"text":"show me a layout"}'
  wait_idle "$conv"
}
lastturn() { jq -c '[.turns[] | select(.role == "assistant")] | last' "$BODY_FILE"; }
cardjson() { # <title>
  jq -nc --arg t "$1" '{title:$t,why:"because",scope:["plugins/x/run.sh"],acceptance:["it runs"],depends_on:[],labels:[]}'
}

api POST /api/epics/1/conversation '{}'
C1="$(jq -r .id "$BODY_FILE")"
CDIR="$B/epics/1/conversation"
api POST /api/architect '{}'
PLAIN="$(jq -r .id "$BODY_FILE")"

HTML_A='<!doctype html><html><head><title>Checkout</title><style>b{color:red}</style></head><body><b>A</b></body></html>'
HTML_B='<!doctype html><html><body><b>no title</b></body></html>'

echo "Case: a sample-a.html in the outbox becomes a sample of the turn"
offer "$C1" "sample-a.html:$HTML_A"
check "the turn lists one sample" "$(lastturn | jq '.samples | length')" 1
S1="$(lastturn | jq -r '.samples[0]')"
check "nothing is dropped" "$(lastturn | jq '(.dropped // []) | length')" 0
check "the file is stored as index.html" "$(cat "$CDIR/samples/$S1/index.html" 2>/dev/null)" "$HTML_A"
check "meta.json kind is html" "$(jq -r .kind "$CDIR/samples/$S1/meta.json" 2>/dev/null)" html
check "meta.json chosen is false" "$(jq -r .chosen "$CDIR/samples/$S1/meta.json" 2>/dev/null)" false
check "meta.json sid is the sample's id" "$(jq -r .sid "$CDIR/samples/$S1/meta.json" 2>/dev/null)" "$S1"
check "meta.json has made_at" "$(jq -r '.made_at | type' "$CDIR/samples/$S1/meta.json" 2>/dev/null)" string
check "meta.json has head (a commit or null)" "$(jq -r 'has("head")' "$CDIR/samples/$S1/meta.json" 2>/dev/null)" true

echo "Case: the title is the document's <title>, else the slug"
check "the title is Checkout" "$(jq -r .title "$CDIR/samples/$S1/meta.json" 2>/dev/null)" Checkout
offer "$C1" "sample-plain.html:$HTML_B"
S2="$(lastturn | jq -r '.samples[0]')"
check "a document with no title gets its slug" "$(jq -r .title "$CDIR/samples/$S2/meta.json" 2>/dev/null)" plain

echo "Case: a sample-a.svg is stored with kind svg"
SVG='<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"><rect width="10" height="10"/></svg>'
offer "$C1" "sample-a.svg:$SVG"
S3="$(lastturn | jq -r '.samples[0]')"
check "meta.json kind is svg" "$(jq -r .kind "$CDIR/samples/$S3/meta.json" 2>/dev/null)" svg
check "the file is stored as image.svg" "$(cat "$CDIR/samples/$S3/image.svg" 2>/dev/null)" "$SVG"

echo "Case: a 2 MiB sample is dropped"
head -c 2097152 /dev/zero | tr '\0' 'x' > "$TMP/big.html"
offer "$C1" "sample-big.html:$(cat "$TMP/big.html")"
check "the turn has no samples" "$(lastturn | jq 'has("samples")')" false
check "the reason is larger than 1 MiB" "$(lastturn | jq -r '.dropped[0].reason')" "larger than 1 MiB"
check "the name is the file's" "$(lastturn | jq -r '.dropped[0].name')" sample-big.html

echo "Case: GET /samples/<conversation>/<sid>/ serves the file under the sandbox policy"
raw GET "/samples/$C1/$S1/"
check "answers 200" "$LAST_CODE" 200
check "the body is the document" "$(cat "$BODY_FILE")" "$HTML_A"
CSP="$(header Content-Security-Policy)"
case "$CSP" in "sandbox allow-scripts"*) pass "the policy starts with sandbox allow-scripts" ;; *) fail "the policy starts with sandbox allow-scripts" "got '$CSP'" ;; esac
case "$CSP" in *"default-src 'none'"*) pass "the policy holds default-src 'none'" ;; *) fail "the policy holds default-src 'none'" "got '$CSP'" ;; esac
check "X-Content-Type-Options is nosniff" "$(header X-Content-Type-Options)" nosniff
check "Cache-Control is no-store" "$(header Cache-Control)" no-store
check "the document is served as html" "$(header Content-Type | cut -d';' -f1)" text/html
for bad in connect-src form-action frame-src allow-same-origin; do
  case "$CSP" in *"$bad"*) fail "the policy holds no $bad" "got '$CSP'" ;; *) pass "the policy holds no $bad" ;; esac
done
raw GET "/samples/$C1/$S3/"
check "an svg answers 200" "$LAST_CODE" 200
check "an svg is served as image/svg+xml" "$(header Content-Type | cut -d';' -f1)" image/svg+xml
case "$(header Content-Security-Policy)" in "sandbox allow-scripts"*) pass "an svg carries the same policy" ;; *) fail "an svg carries the same policy" "got '$(header Content-Security-Policy)'" ;; esac

echo "Case: any other path under /samples/ is 404"
raw GET "/samples/$C1/../../epic.json"
check "a path out of the sample folder is 404" "$LAST_CODE" 404
raw GET "/samples/$C1/s99/"
check "an unknown sid is 404" "$LAST_CODE" 404
raw GET "/samples/$C1/$S1/meta.json"
check "meta.json under a sample is 404" "$LAST_CODE" 404
raw GET "/samples/nosuch/$S1/"
check "an unknown conversation is 404" "$LAST_CODE" 404

echo "Case: the header and Origin check applies to every write method"
raw POST /api/cards -H 'X-Fleet-Board: 1' -H 'Origin: null' -H 'Content-Type: application/json' --data-binary '{}'
check "a POST with Origin: null is refused" "$LAST_CODE" 403
raw DELETE "/api/architect/$PLAIN"
check "a DELETE without X-Fleet-Board is refused" "$LAST_CODE" 403
raw PUT "/api/architect/$PLAIN" -H 'Content-Type: application/json' --data-binary '{}'
check "a PUT without X-Fleet-Board is refused" "$LAST_CODE" 403
raw DELETE "/api/architect/$PLAIN" -H 'X-Fleet-Board: 1' -H 'Origin: http://evil.example'
check "a DELETE with a foreign Origin is refused" "$LAST_CODE" 403

echo "Case: a .png under the static directory is served as image/png"
printf '\211PNG\r\n\032\n' > "$PNG"
raw GET "/static/$(basename "$PNG")"
check "the png answers 200" "$LAST_CODE" 200
check "the png is served as image/png" "$(header Content-Type)" image/png

echo "Case: choosing a sample in an epic's conversation records it in the epic"
api POST "/api/architect/$C1/samples/$S1/choose" '{"chosen":true}'
check "choose answers 200" "$LAST_CODE" 200
check "the file is copied under the epic" "$(cat "$B/epics/1/samples/$S1/index.html" 2>/dev/null)" "$HTML_A"
check "the copy's meta.json is chosen" "$(jq -r .chosen "$B/epics/1/samples/$S1/meta.json" 2>/dev/null)" true
check "epic.sh read lists the sample" "$(epicread 1 | jq -c '[.samples[].sid]')" "[\"$S1\"]"
check "the listed sample has its title and kind" "$(epicread 1 | jq -c '.samples[0] | [.title, .kind]')" '["Checkout","html"]'
check "the listed sample has no chosen key" "$(epicread 1 | jq '.samples[0] | has("chosen")')" false
api POST "/api/architect/$C1/samples/s99/choose" '{"chosen":true}'
check "choosing an unknown sample is 404" "$LAST_CODE" 404
api POST "/api/architect/$C1/samples/$S1/choose" '{"chosen":"yes"}'
check "a body without a boolean chosen is 400" "$LAST_CODE" 400

echo "Case: clearing the choice removes it from the epic"
api POST "/api/architect/$C1/samples/$S1/choose" '{"chosen":false}'
check "clear answers 200" "$LAST_CODE" 200
check "epic.sh read lists no sample" "$(epicread 1 | jq -c '.samples')" '[]'
check "the epic's copy is gone" "$([ -e "$B/epics/1/samples/$S1" ] && echo there || echo gone)" gone

echo "Case: a sample chosen before the epic existed is listed once the conversation is attached"
offer "$PLAIN" "card-a.json:$(cardjson 'First card')" "card-b.json:$(cardjson 'Second card')" "sample-a.html:$HTML_A"
PS="$(lastturn | jq -r '.samples[0]')"
api POST "/api/architect/$PLAIN/samples/$PS/choose" '{"chosen":true}'
check "choose with no epic answers 200" "$LAST_CODE" 200
PDIR="$TMP/logs/web/acme-toy/architect/$PLAIN"
check "the choice is kept in the conversation" "$(jq -r .chosen "$PDIR/samples/$PS/meta.json" 2>/dev/null)" true
api GET "/api/architect/$PLAIN"
D1="$(jq -r '[.turns[] | select(.role == "assistant")] | last | .drafts[0].draft_id' "$BODY_FILE")"
D2="$(jq -r '[.turns[] | select(.role == "assistant")] | last | .drafts[1].draft_id' "$BODY_FILE")"
api POST "/api/architect/$PLAIN/drafts/$D1/create" '{"state":"backlog"}'
api POST "/api/architect/$PLAIN/drafts/$D2/create" '{"state":"backlog"}'
api POST "/api/architect/$PLAIN/epic-offer/accept" '{"title":"Invoices","intent":"Ship.","design":"d"}'
check "accept answers 200" "$LAST_CODE" 200
NEWEPIC="$(jq -r .epic "$BODY_FILE")"
check "epic.sh read lists the sample chosen before" "$(epicread "$NEWEPIC" | jq -c '[.samples[].sid]')" "[\"$PS\"]"
check "the epic holds its file" "$(cat "$B/epics/$NEWEPIC/samples/$PS/index.html" 2>/dev/null)" "$HTML_A"

echo "Case: epic.sh choose-sample run inside a session is blocked by the gate"
GATE_REPO="$(cd -P "$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXX")" && pwd)"
git init -q "$GATE_REPO"
printf 'board:\n  repo: acme/toy\nmerge:\n  policy: human\nworktrees:\n  dir: .fw\n' > "$GATE_REPO/.fleet-board.yml"
GATE_PAYLOAD="$(jq -cn --arg d "$GATE_REPO" --arg c "bash scripts/epic.sh choose-sample 1 a" \
  '{session_id:"t",hook_event_name:"PreToolUse",cwd:$d,tool_name:"Bash",tool_input:{command:$c},tool_use_id:"toolu_t"}')"
printf '%s' "$GATE_PAYLOAD" > "$TMP/gate-payload.json"
GATE_ERR="$(bash "$SCRIPT_DIR/../hooks/gate.sh" < "$TMP/gate-payload.json" 2>&1 >/dev/null)"
GATE_EXIT=$?
rm -rf "$GATE_REPO"
check "the gate exits 2 on epic.sh choose-sample" "$GATE_EXIT" 2
case "$GATE_ERR" in
  *"only a person or the supervisor changes an epic"*) pass "the gate names the epic rule" ;;
  *) fail "the gate names the epic rule" "stderr: $GATE_ERR" ;;
esac

echo "Case: the chat draws two samples of one turn as Option A and Option B"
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
  try {
    const states = [{key: "backlog", name: "Backlog"}, {key: "ready", name: "Ready"}];
    const h = loadBoard(boardJs, async (url, opts) => {
      let data;
      if (url === "/api/board") data = {repo: "acme/toy", states, cards: [], run: {state: "idle"}};
      else if (url === "/api/architect" && opts.method === "POST") data = {id: "c1"};
      else if (url === "/api/architect/c1/messages") data = {running: true};
      else if (url === "/api/architect/c1") data = {running: false, turns: [
        {role: "user", text: "hi"}, {role: "assistant", text: "two options", samples: ["s1", "s2"]}]};
      else throw new Error("Unexpected request: " + opts.method + " " + url);
      return {ok: true, status: 200, json: async () => data};
    });
    const runTimers = async () => { const t = h.timers.splice(0); for (const fn of t) { try { await fn(); } catch (e) {} } await h.flush(); };
    await h.flush();
    await h.$("plan-btn").fire("click");
    h.$("pl-input").value = "hi";
    await h.$("pl-send").fire("click");
    await runTimers(); await runTimers(); await runTimers();
    const all = h.$("pl-transcript").all();
    const links = all.filter(n => n.tagName === "A" && /^Option /.test(n.textContent || ""));
    ok("two Option links are drawn", links.length === 2, "links " + links.length);
    ok("the first is Option A", links[0] && links[0].textContent === "Option A", links[0] && links[0].textContent);
    ok("the second is Option B", links[1] && links[1].textContent === "Option B", links[1] && links[1].textContent);
    ok("each opens its sample's route", links.length === 2 && links[0].attrs.href === "/samples/c1/s1/" && links[1].attrs.href === "/samples/c1/s2/",
       JSON.stringify(links.map(l => l.attrs.href)));
    ok("each link has target _blank", links.length === 2 && links.every(l => l.attrs.target === "_blank"), JSON.stringify(links.map(l => l.attrs.target)));
    ok("each link has rel noopener", links.length === 2 && links.every(l => l.attrs.rel === "noopener"), JSON.stringify(links.map(l => l.attrs.rel)));
    const choose = all.filter(n => n.tagName === "BUTTON" && (n.textContent || "") === "Choose");
    ok("each sample has a Choose control", choose.length === 2, "Choose " + choose.length);
  } catch (e) {
    ok("the chat drew the samples without an error", false, String(e && e.stack || e));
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
