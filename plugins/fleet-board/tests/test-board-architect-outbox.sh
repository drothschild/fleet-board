#!/usr/bin/env bash
#
# Plain-bash tests for the Architect outbox (card 578) on board-web.py: the Claude argv (Write in --tools
# and allow rules for the conversation's outbox only), no outbox for a codex turn, and what a turn's end
# does with the files in the outbox. A real server process on a toy repo; a fake claude writes the files
# a test asks for into the outbox its own argv names. Needs python3, curl, jq.
#
# Usage: bash plugins/fleet-board/tests/test-board-architect-outbox.sh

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
  rm -rf "$TMP" "${REPOS[@]}" 2>/dev/null
}
REPOS=()
trap cleanup EXIT
pass() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; printf '       %s\n' "$2"; }
check() { # <name> <got> <want>
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "want '$3' got '$2'"; fi
}

TMP="$(cd -P "$(mktemp -d)" && pwd)"
BODY_FILE="$TMP/body"
ARGV_LOG="$TMP/argv.log"
ACTION_FILE="$TMP/action.sh"
OUTSIDE="$TMP/outside.json"

NOGH_DIR="$TMP/nogh"
mkdir -p "$NOGH_DIR"
printf '#!/bin/sh\necho "gh must not be called: $*" >&2\nexit 99\n' > "$NOGH_DIR/gh"
chmod +x "$NOGH_DIR/gh"
PATH="$NOGH_DIR:$PATH"

# Fake claude: logs its argv (one argument per line, a blank-line-free "--" line between calls), finds the
# outbox its allow rules name, and runs $ACTION_FILE (when it exists) with OUTBOX set.
FAKE_CLAUDE="$TMP/fake-claude.sh"
cat > "$FAKE_CLAUDE" <<'EOF'
#!/bin/bash
{ printf -- '--CALL--\n'; for a in "$@"; do printf '%s\n' "$a"; done; } >> "$ARGV_LOG"
OUTBOX=""
for a in "$@"; do
  case "$a" in Edit\(//*/outbox/\*\*\)) OUTBOX="/${a#Edit(//}"; OUTBOX="${OUTBOX%/\*\*)}" ;; esac
done
[ -f "$ACTION_FILE" ] && [ -n "$OUTBOX" ] && . "$ACTION_FILE"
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
export FLEET_BOARD_CLAUDE="$FAKE_CLAUDE" FLEET_BOARD_CODEX="$FAKE_CODEX" ARGV_LOG ACTION_FILE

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
start_server() { # <provider> <conversation id>
  if [ -n "$SERVER_PID" ]; then kill "$SERVER_PID" 2>/dev/null; wait "$SERVER_PID" 2>/dev/null; SERVER_PID=""; fi
  local repo
  repo="$(cd -P "$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXX")" && pwd)"
  REPOS+=("$repo")
  git init -q "$repo"
  git -C "$repo" config user.email t@example.com
  git -C "$repo" config user.name T
  printf 'board:\n  repo: acme/toy\nworktrees:\n  dir: .fw\narchitect:\n  provider: %s\n' "$1" > "$repo/.fleet-board.yml"
  git -C "$repo" add .fleet-board.yml
  git -C "$repo" commit -q -m initial
  mkdir -p "$repo/.fleet-board/cards" "$repo/.fleet-board/active"
  echo 1 > "$repo/.fleet-board/next"
  export FLEET_BOARD_TEST_ARCHITECT_ID="$2"
  FLEET_BOARD_LOG_DIR="$TMP/logs" python3 "$SCRIPTS/board-web.py" --root "$repo" --port 0 --scripts "$SCRIPTS" \
    > "$TMP/server.out" 2> "$TMP/server.err" < /dev/null &
  SERVER_PID=$!
  PORT=""
  for _ in $(seq 1 50); do
    line="$(head -n 1 "$TMP/server.out" 2>/dev/null)"
    case "$line" in "listening on http://127.0.0.1:"*) PORT="${line##*:}"; break ;; esac
    sleep 0.1
  done
  [ -n "$PORT" ] || { echo "server did not start: $(cat "$TMP/server.err")"; exit 1; }
  api POST /api/architect '{}'
}
ARCH="$TMP/logs/web/acme-toy/architect"
last() { jq -c '[.turns[] | select(.role == "assistant")] | last' "$BODY_FILE"; }

echo "Case: a Claude turn's argv"
start_server claude conv1
: > "$ARGV_LOG"; rm -f "$ACTION_FILE"
api POST /api/architect/conv1/messages '{"text":"hello"}'
wait_idle conv1
OB="$ARCH/conv1/outbox"
tools="$(awk '/^--tools$/{getline; print; exit}' "$ARGV_LOG")"
case ",$tools," in *,Write,*) pass "--tools holds Write" ;; *) fail "--tools holds Write" "tools '$tools'" ;; esac
check "exactly two Write/Edit allow rules" "$(grep -cE "^(Write|Edit)[(]" "$ARGV_LOG")" 2
check "the Write rule names the conversation's outbox only" "$(grep -cxF "Write(//${OB#/}/**)" "$ARGV_LOG")" 1
check "the Edit rule names the conversation's outbox only" "$(grep -cxF "Edit(//${OB#/}/**)" "$ARGV_LOG")" 1
check "the outbox folder exists" "$([ -d "$OB" ] && echo yes || echo no)" yes

echo "Case: a codex turn gets no outbox"
start_server codex conv2
: > "$ARGV_LOG"
api POST /api/architect/conv2/messages '{"text":"hello"}'
wait_idle conv2
check "codex was run" "$(grep -c -- '--CALL--' "$ARGV_LOG")" 1
check "the codex argv holds no Write or Edit rule and no --tools" "$(grep -cE '^(Write|Edit)[(]|^--tools$|^--allowedTools$' "$ARGV_LOG")" 0
check "no outbox folder is made" "$([ -e "$ARCH/conv2/outbox" ] && echo yes || echo no)" no

echo "Case: a valid card file becomes a draft and the outbox is emptied"
start_server claude conv3
OB="$ARCH/conv3/outbox"
printf '{"title":"Outside","why":"w","scope":["src/o.py"],"acceptance":["a"]}' > "$OUTSIDE"
cat > "$ACTION_FILE" <<'EOF'
printf '{"title":"First","why":"because","scope":["plugins/x/run.sh"],"acceptance":["it runs"],"depends_on":[3],"labels":["l1"]}' > "$OUTBOX/card-a.json"
EOF
api POST /api/architect/conv3/messages '{"text":"make a card"}'
wait_idle conv3
check "the turn lists one draft" "$(last | jq '.drafts | length')" 1
check "the draft has a draft_id" "$(last | jq -r '.drafts[0].draft_id | type')" string
check "created is null" "$(last | jq '.drafts[0].created')" null
check "the draft holds the fields" "$(last | jq -r '.drafts[0] | [.title, .why, (.scope | join(",")), (.acceptance | join(",")), (.depends_on | join(",")), (.labels | join(","))] | join("|")')" "First|because|plugins/x/run.sh|it runs|3|l1"
check "the outbox is empty afterwards" "$(ls -A "$OB" | wc -l | tr -d ' ')" 0
check "nothing is dropped" "$(last | jq '(.dropped // []) | length')" 0

echo "Case: files the board refuses are dropped with a reason"
cat > "$ACTION_FILE" <<EOF
printf '{nope' > "\$OUTBOX/card-bad.json"
printf '{"title":"T","why":"w","scope":["no path here"],"acceptance":["a"]}' > "\$OUTBOX/card-noscope.json"
printf '{"title":"T","why":"w","scope":["src/a.py"],"acceptance":[]}' > "\$OUTBOX/card-noacc.json"
printf 'hello' > "\$OUTBOX/notes.txt"
ln -s "$OUTSIDE" "\$OUTBOX/card-link.json"
mkdir "\$OUTBOX/sub"
cp "$OUTSIDE" "\$OUTBOX/sub/card-x.json"
head -c 3145728 /dev/zero | tr '\0' 'a' > "\$OUTBOX/card-big.json"
EOF
api POST /api/architect/conv3/messages '{"text":"more"}'
wait_idle conv3
reason() { last | jq -r --arg n "$1" '(.dropped // []) | map(select(.name == $n)) | .[0].reason // "NOT DROPPED"'; }
check "no draft comes out of the refused files" "$(last | jq '(.drafts // []) | length')" 0
check "invalid JSON" "$(reason card-bad.json)" "not valid JSON"
check "Scope without a path" "$(reason card-noscope.json)" "Scope names no repository path"
check "empty acceptance" "$(reason card-noacc.json)" "acceptance is empty"
check "notes.txt" "$(reason notes.txt)" "not a kind the board accepts"
check "3 MiB file" "$(reason card-big.json)" "larger than 2 MiB"
check "the symlink is dropped" "$([ "$(reason card-link.json)" != "NOT DROPPED" ] && echo yes || echo no)" yes
check "the subfolder is dropped" "$([ "$(reason sub)" != "NOT DROPPED" ] && echo yes || echo no)" yes
check "the file the symlink pointed to is untouched and no draft holds it" \
  "$([ -f "$OUTSIDE" ] && api GET /api/architect/conv3 && jq '[.turns[].drafts // [] | .[] | select(.title == "Outside")] | length' "$BODY_FILE")" 0
check "the outbox is empty afterwards" "$(ls -A "$OB" | wc -l | tr -d ' ')" 0

echo
echo "passed: $PASS failed: $FAIL"
[ "$FAIL" -eq 0 ]
