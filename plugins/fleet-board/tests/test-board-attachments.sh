#!/usr/bin/env bash
#
# Plain-bash tests for the pictures the owner attaches to an Architect conversation (card 582): the upload
# route, the message route's `attachments`, the prompt and argv of the turn, the GET route, a conversation
# that moves under an epic, and the chat's attach control and thumbnails (a node DOM-harness run of board.js).
# A real server process on a toy repo with a fake claude. Needs python3, curl, jq, node.
#
# Usage: bash plugins/fleet-board/tests/test-board-attachments.sh

set -uo pipefail
unset CDPATH

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
SCRIPTS="$(cd "$SCRIPT_DIR/../scripts" && pwd)"
STATIC="$SCRIPTS/board-web/static"
unset FLEET_BOARD_CONFIG FLEET_BOARD_LOCK_WAIT FLEET_BOARD_TEST_ARCHITECT_ID FLEET_BOARD_TEST_PLANNER_ID || true
FLEET_BOARD_USER=tester
export FLEET_BOARD_USER

PASS=0
FAIL=0
SERVER_PID=""
REPOS=()
for t in python3 curl jq; do command -v "$t" >/dev/null 2>&1 || { echo "skipped: $t not on PATH"; exit 0; }; done

cleanup() {
  [ -z "$SERVER_PID" ] || { kill "$SERVER_PID" 2>/dev/null; wait "$SERVER_PID" 2>/dev/null; }
  rm -rf "$TMP" "${REPOS[@]}" 2>/dev/null
}
trap cleanup EXIT
pass() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; printf '       %s\n' "$2"; }
check() { # <name> <got> <want>
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "want '$3' got '$2'"; fi
}

TMP="$(cd -P "$(mktemp -d)" && pwd)"
BODY_FILE="$TMP/body"
HDR_FILE="$TMP/hdr"
ARGV_LOG="$TMP/argv.log"

NOGH_DIR="$TMP/nogh"
mkdir -p "$NOGH_DIR"
printf '#!/bin/sh\necho "gh must not be called: $*" >&2\nexit 99\n' > "$NOGH_DIR/gh"
chmod +x "$NOGH_DIR/gh"
PATH="$NOGH_DIR:$PATH"

# two cards and a drafted epic, for the case that moves a conversation under an epic
cat > "$TMP/two.json" <<'JSON'
{"epic":{"title":"Draft epic","intent":"Drafted intent","design":"Drafted design"},
 "cards":[
 {"key":"a","title":"A","repo":"acme/toy","labels":["backend"],"why":"Expose the thing.","scope":["src/a.js"],
  "acceptance":["POST /a returns 201"],"consumes":[],"produces":["POST /a"]},
 {"key":"b","title":"B","repo":"acme/toy","labels":["frontend"],"why":"Show the thing.","scope":["src/b.js"],
  "acceptance":["GET /b returns 200"],"consumes":["POST /a"],"produces":[],"depends_on":["a"]}
]}
JSON
echo "$TMP/two.json" > "$TMP/fixture.ptr"

# Fake claude: logs its argv, one argument a line; an import-plan preview prompt copies the fixture.
FAKE_CLAUDE="$TMP/fake-claude.sh"
cat > "$FAKE_CLAUDE" <<'EOF'
#!/bin/bash
prompt="${!#}"
case "$prompt" in
  */fleet-board:import-plan*)
    dest="$(printf '%s' "$prompt" | sed -n 's/.*--preview \([^ ]*\).*/\1/p')"
    cp "$(cat "$FIXTURE_PTR")" "$dest"
    echo '{"type":"result","result":"done"}'
    exit 0 ;;
esac
{ printf -- '--CALL--\n'; for a in "$@"; do printf '%s\n' "$a"; done; } >> "$ARGV_LOG"
printf '{"type":"system","session_id":"s1"}\n'
printf '{"type":"assistant","session_id":"s1","message":{"content":[{"type":"text","text":"ok"}]}}\n'
printf '{"type":"result","session_id":"s1","result":"ok","usage":{"input_tokens":1,"output_tokens":1}}\n'
EOF
chmod +x "$FAKE_CLAUDE"
FAKE_CODEX="$TMP/fake-codex.sh"
cat > "$FAKE_CODEX" <<'EOF'
#!/bin/bash
{ printf -- '--CALL--\n'; for a in "$@"; do printf '%s\n' "$a"; done; } >> "$ARGV_LOG"
out=""
while [ $# -gt 0 ]; do [ "$1" = "-o" ] && out="$2"; shift; done
printf '{"type":"thread.started","thread_id":"thr-1"}\n{"type":"turn.completed","usage":{"input_tokens":1,"output_tokens":1}}\n'
[ -n "$out" ] && printf 'codex reply' > "$out"
EOF
chmod +x "$FAKE_CODEX"
export FLEET_BOARD_CLAUDE="$FAKE_CLAUDE" FLEET_BOARD_CODEX="$FAKE_CODEX" ARGV_LOG FIXTURE_PTR="$TMP/fixture.ptr"

api() { # <method> <path> [json body]
  local args=(-s --path-as-is -o "$BODY_FILE" -w '%{http_code}' -X "$1" -H 'X-Fleet-Board: 1')
  [ $# -ge 3 ] && args+=(-H 'Content-Type: application/json' --data-binary "$3")
  : > "$BODY_FILE"
  LAST_CODE="$(curl "${args[@]}" "http://127.0.0.1:$PORT$2")"
}
upload() { # <path> <content type> <file> [extra curl args...]: raw bytes as the body
  local path="$1" type="$2" file="$3"; shift 3
  : > "$BODY_FILE"
  LAST_CODE="$(curl -s --path-as-is -o "$BODY_FILE" -w '%{http_code}' -X POST "$@" -H "Content-Type: $type" \
    --data-binary "@$file" "http://127.0.0.1:$PORT$path")"
}
wait_idle() {
  for _ in $(seq 1 80); do
    api GET "/api/architect/$1"
    [ "$(jq -r .running "$BODY_FILE" 2>/dev/null)" = false ] && return 0
    sleep 0.1
  done
}
start_server() { # <provider> <conversation id>
  if [ -n "$SERVER_PID" ]; then kill "$SERVER_PID" 2>/dev/null; wait "$SERVER_PID" 2>/dev/null; SERVER_PID=""; fi
  local repo
  repo="$(cd -P "$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXX")" && pwd)"
  REPOS+=("$repo")
  REPO="$repo"
  git init -q "$repo"
  git -C "$repo" config user.email t@example.com
  git -C "$repo" config user.name T
  printf 'board:\n  repo: acme/toy\nworktrees:\n  dir: .fw\narchitect:\n  provider: %s\n' "$1" > "$repo/.fleet-board.yml"
  git -C "$repo" add .fleet-board.yml
  git -C "$repo" commit -q -m initial
  mkdir -p "$repo/.fleet-board/cards" "$repo/.fleet-board/active"
  echo 1 > "$repo/.fleet-board/next"
  export FLEET_BOARD_TEST_ARCHITECT_ID="$2" FLEET_BOARD_TEST_IMPORT_ID=imp1
  FLEET_BOARD_LOG_DIR="$TMP/logs-$2" python3 "$SCRIPTS/board-web.py" --root "$repo" --port 0 --scripts "$SCRIPTS" \
    > "$TMP/server.out" 2> "$TMP/server.err" < /dev/null &
  SERVER_PID=$!
  PORT=""
  for _ in $(seq 1 50); do
    line="$(head -n 1 "$TMP/server.out" 2>/dev/null)"
    case "$line" in "listening on http://127.0.0.1:"*) PORT="${line##*:}"; break ;; esac
    sleep 0.1
  done
  [ -n "$PORT" ] || { echo "server did not start: $(cat "$TMP/server.err")"; exit 1; }
  : > "$TMP/server.out"
  api POST /api/architect '{}'
  ARCH="$TMP/logs-$2/web/acme-toy/architect"
}

# a real-looking PNG header plus filler; a text file; 6 MiB of PNG-looking bytes
PNG="$TMP/pic.png"
printf '\x89PNG\r\n\x1a\n' > "$PNG"; head -c 200 /dev/zero >> "$PNG"
TEXT="$TMP/notes.txt"; printf 'this is not a picture at all\n' > "$TEXT"
BIG="$TMP/big.png"; { printf '\x89PNG\r\n\x1a\n'; head -c $((6 * 1024 * 1024)) /dev/zero; } > "$BIG"
JPG="$TMP/pic.jpg"; { printf '\xff\xd8\xff\xe0'; head -c 50 /dev/zero; } > "$JPG"
SVG="$TMP/pic.svg"; printf '<svg xmlns="http://www.w3.org/2000/svg"/>' > "$SVG"

echo "Case: uploading a PNG"
start_server claude conv1
upload "/api/architect/conv1/attachments?name=shot.png" image/png "$PNG" -H 'X-Fleet-Board: 1'
check "the upload is accepted" "$LAST_CODE" 200
AID="$(jq -r .aid "$BODY_FILE")"
check "the reply names the file" "$(jq -r .name "$BODY_FILE")" shot.png
check "the reply counts the bytes" "$(jq -r .bytes "$BODY_FILE")" "$(wc -c < "$PNG" | tr -d ' ')"
check "the reply holds an aid" "$([ -n "$AID" ] && [ "$AID" != null ] && echo yes || echo no)" yes
check "a .png file is stored in the conversation's attachments folder" \
  "$([ -f "$ARCH/conv1/attachments/$AID.png" ] && echo yes || echo no)" yes
check "the stored bytes are the uploaded bytes" "$(cmp -s "$PNG" "$ARCH/conv1/attachments/$AID.png" && echo same || echo differ)" same

echo "Case: refused uploads store nothing"
COUNT0="$(ls "$ARCH/conv1/attachments" | wc -l | tr -d ' ')"
upload "/api/architect/conv1/attachments?name=big.png" image/png "$BIG" -H 'X-Fleet-Board: 1'
check "6 MiB is a 413" "$LAST_CODE" 413
check "6 MiB stores nothing" "$(ls "$ARCH/conv1/attachments" | wc -l | tr -d ' ')" "$COUNT0"
upload "/api/architect/conv1/attachments?name=notes.png" image/png "$TEXT" -H 'X-Fleet-Board: 1'
check "text bytes declared image/png are a 400" "$LAST_CODE" 400
check "the refusal says the file is not a PNG" "$(jq -r .error "$BODY_FILE")" "the file is not a PNG"
upload "/api/architect/conv1/attachments?name=pic.svg" image/svg+xml "$SVG" -H 'X-Fleet-Board: 1'
check "image/svg+xml is a 415" "$LAST_CODE" 415
upload "/api/architect/conv1/attachments?name=pic.png" image/png "$PNG"
check "no X-Fleet-Board header is a 403" "$LAST_CODE" 403
check "none of the refusals stored a file" "$(ls "$ARCH/conv1/attachments" | wc -l | tr -d ' ')" "$COUNT0"

echo "Case: the file name does not decide where the file goes"
upload "/api/architect/conv1/attachments?name=../../x.png" image/png "$PNG" -H 'X-Fleet-Board: 1'
check "a path-like name is accepted as a label" "$LAST_CODE" 200
AID2="$(jq -r .aid "$BODY_FILE")"
check "it is stored under attachments/<aid>.png" "$([ -f "$ARCH/conv1/attachments/$AID2.png" ] && echo yes || echo no)" yes
check "no x.png appears next to the conversation" "$(find "$ARCH" "$TMP/logs-conv1" -name 'x.png' | wc -l | tr -d ' ')" 0
check "the stored folder holds only <aid>.png files and the names label file" \
  "$(ls "$ARCH/conv1/attachments" | grep -vcE '^([A-Za-z0-9]+\.png|names\.json)$')" 0

echo "Case: a JPEG is stored with a .jpg extension"
upload "/api/architect/conv1/attachments?name=pic.jpg" image/jpeg "$JPG" -H 'X-Fleet-Board: 1'
check "the JPEG is accepted" "$LAST_CODE" 200
check "it is stored as .jpg" "$([ -f "$ARCH/conv1/attachments/$(jq -r .aid "$BODY_FILE").jpg" ] && echo yes || echo no)" yes

echo "Case: a message with an attachment"
: > "$ARGV_LOG"
api POST /api/architect/conv1/messages "$(jq -nc --arg a "$AID" '{text:"see the picture", attachments:[$a]}')"
check "the message is accepted" "$LAST_CODE" 200
wait_idle conv1
STORED="$ARCH/conv1/attachments/$AID.png"
check "the prompt holds Attached image: and the stored file's absolute path" \
  "$(grep -cxF "Attached image: $STORED" "$ARGV_LOG")" 1
check "the argv holds a read rule for the attachments folder" \
  "$(grep -cxF "Read(//${ARCH#/}/conv1/attachments/**)" "$ARGV_LOG")" 1
api GET /api/architect/conv1
check "the stored turn lists its attachment" \
  "$(jq -c '[.turns[] | select(.role == "user")][0].attachments | map({aid, name})' "$BODY_FILE")" "[{\"aid\":\"$AID\",\"name\":\"shot.png\"}]"

echo "Case: an unknown aid"
api POST /api/architect/conv1/messages '{"text":"again","attachments":["nope"]}'
check "an unknown aid is a 400" "$LAST_CODE" 400
api POST /api/architect/conv1/messages '{"text":"again","attachments":["../x"]}'
check "an aid that is not a plain id is a 400" "$LAST_CODE" 400

echo "Case: GET on an attachment"
curl -s -D "$HDR_FILE" -o "$BODY_FILE" "http://127.0.0.1:$PORT/api/architect/conv1/attachments/$AID"
check "the bytes come back" "$(cmp -s "$PNG" "$BODY_FILE" && echo same || echo differ)" same
check "Content-Type is image/png" "$(grep -ci '^content-type: image/png' "$HDR_FILE")" 1
check "X-Content-Type-Options is nosniff" "$(grep -ci '^x-content-type-options: nosniff' "$HDR_FILE")" 1
check "Content-Disposition is inline" "$(grep -ci '^content-disposition: inline' "$HDR_FILE")" 1
LAST_CODE="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/api/architect/conv1/attachments/nope")"
check "an unknown aid is a 404" "$LAST_CODE" 404

echo "Case: a codex conversation"
start_server codex conv2
check "starting the conversation tells the page the provider" "$(jq -r .provider "$BODY_FILE")" codex
api GET /api/architect/conv2
check "the conversation status names the provider" "$(jq -r .provider "$BODY_FILE")" codex
: > "$ARGV_LOG"
api POST /api/architect/conv2/messages '{"text":"hi","attachments":["abc"]}'
check "the message route refuses attachments" "$LAST_CODE" 400
check "with the codex message" "$(jq -r .error "$BODY_FILE")" "Not available with the codex Architect"
check "codex was not run" "$(grep -c -- '--CALL--' "$ARGV_LOG")" 0

echo "Case: a conversation that moves under an epic keeps its attachments"
start_server claude conv1
upload "/api/architect/conv1/attachments?name=shot.png" image/png "$PNG" -H 'X-Fleet-Board: 1'
AID3="$(jq -r .aid "$BODY_FILE")"
api POST /api/architect/conv1/messages "$(jq -nc --arg a "$AID3" '{text:"please build the A and B endpoints", attachments:[$a]}')"
wait_idle conv1
api POST /api/architect/conv1/draft '{}'
for _ in $(seq 1 100); do
  api GET /api/import/imp1
  [ "$(jq -r .state "$BODY_FILE" 2>/dev/null)" = ready ] && break
  sleep 0.1
done
api POST /api/import/imp1/create '{}'
check "the epic was created" "$LAST_CODE" 200
check "the conversation moved under the epic" "$([ -d "$REPO/.fleet-board/epics/1/conversation/attachments" ] && echo yes || echo no)" yes
check "it left the state directory" "$([ -e "$ARCH/conv1" ] && echo yes || echo no)" no
curl -s -D "$HDR_FILE" -o "$BODY_FILE" "http://127.0.0.1:$PORT/api/architect/conv1/attachments/$AID3"
check "the earlier attachment is still served" "$(cmp -s "$PNG" "$BODY_FILE" && echo same || echo differ)" same
check "with its stored type" "$(grep -ci '^content-type: image/png' "$HDR_FILE")" 1

echo "Case: the chat's attach control and thumbnails"
if ! command -v node >/dev/null 2>&1; then
  echo "  skipped: node not on PATH"
else
DRIVER="$(mktemp)"
trap 'rm -f "$DRIVER"; cleanup' EXIT
cat > "$DRIVER" <<'JS'
"use strict";
const path = require("node:path");
const loadBoard = require(path.join(process.argv[2], "board-interaction-harness.js"));
const boardJs = path.join(process.argv[3], "board.js");
process.on("unhandledRejection", () => {});
const ok = (name, cond, info) => console.log((cond ? "ok   " : "FAIL ") + name + (cond ? "" : "\t" + info));
async function run(provider) {
  const calls = [];
  const states = [{key: "backlog", name: "Backlog"}];
  const h = loadBoard(boardJs, async (url, opts) => {
    calls.push({url, method: opts.method, body: opts.body, headers: opts.headers});
    let data;
    if (url === "/api/board") data = {repo: "acme/toy", states, cards: [], run: {state: "idle"}};
    else if (url === "/api/architect" && opts.method === "POST") data = {id: "c1", provider};
    else if (url === "/api/architect") data = [];
    else if (url.indexOf("/api/architect/c1/attachments") === 0) data = {aid: "a1", name: "shot.png", bytes: 5};
    else if (url === "/api/architect/c1/messages") data = {ok: true};
    else if (url === "/api/architect/c1") data = {running: false, provider, turns: [
      {role: "user", text: "look", attachments: [{aid: "a1", name: "shot.png", bytes: 5}, {aid: "a2", name: "two.png", bytes: 7}]},
      {role: "assistant", text: "seen"}]};
    else throw new Error("Unexpected request: " + opts.method + " " + url);
    return {ok: true, status: 200, json: async () => data};
  });
  await h.flush();
  await h.$("plan-btn").fire("click");
  return {h, calls};
}
(async () => {
  try {
    const c = await run("claude");
    ok("a Claude conversation shows the attach control", c.h.$("pl-attach").hidden === false, "hidden=" + c.h.$("pl-attach").hidden);
    const file = {name: "shot.png", type: "image/png", size: 5, arrayBuffer: async () => new ArrayBuffer(5)};
    c.h.$("pl-file").files = [file];
    await c.h.$("pl-file").fire("change");
    const up = c.calls.find(x => x.url.indexOf("/api/architect/c1/attachments") === 0);
    ok("choosing a picture posts it to the attachments route with its type and X-Fleet-Board",
      !!up && up.method === "POST" && up.headers["Content-Type"] === "image/png" && up.headers["X-Fleet-Board"] === "1"
      && up.url.indexOf("name=shot.png") > 0, JSON.stringify(up));
    c.h.$("pl-input").value = "look";
    await c.h.$("pl-send").fire("click");
    const msg = c.calls.find(x => x.url === "/api/architect/c1/messages");
    ok("sending names the attachment's aid", !!msg && JSON.parse(msg.body).attachments.join() === "a1", JSON.stringify(msg));
    const t = c.h.ctx.__test.S.pl;
    t.turns = [{role: "user", text: "look", attachments: [{aid: "a1", name: "shot.png", bytes: 5}, {aid: "a2", name: "two.png", bytes: 7}]}];
    const timers = c.h.timers.splice(0);
    for (const fn of timers) { try { await fn(); } catch (e) {} }
    await c.h.flush();
    const imgs = c.h.$("pl-transcript").all().filter(n => n.tagName === "IMG");
    ok("the chat renders a thumbnail for each attachment", imgs.length === 2, "imgs=" + imgs.length);
    ok("each thumbnail loads the attachment's GET url",
      imgs.map(i => i.src).join() === "/api/architect/c1/attachments/a1,/api/architect/c1/attachments/a2", imgs.map(i => i.src).join());
    const x = await run("codex");
    ok("a codex conversation shows no attach control", x.h.$("pl-attach").hidden === true, "hidden=" + x.h.$("pl-attach").hidden);
  } catch (e) {
    ok("the chat ran without an error", false, String(e && e.stack || e));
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
case "$OUT" in *"ok   "*) ;; *) fail "the node driver produced results" "$OUT" ;; esac
fi

echo
echo "passed: $PASS failed: $FAIL"
[ "$FAIL" -eq 0 ]
