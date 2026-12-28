#!/usr/bin/env bash
#
# Plain-bash tests for Codex Planner turns on board-web.py (architect.provider: codex), using a fake codex
# binary named by FLEET_BOARD_CODEX. Needs python3, curl, jq.
#
# Usage: bash plugins/fleet-board/tests/test-board-architect-codex.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
SCRIPTS="$(cd "$SCRIPT_DIR/../scripts" && pwd)"
unset FLEET_BOARD_CONFIG FLEET_BOARD_LOCK_WAIT || true
FLEET_BOARD_USER=tester
export FLEET_BOARD_USER

PASS=0
FAIL=0
SERVER_PID=""
for t in python3 curl jq; do command -v "$t" >/dev/null 2>&1 || { echo "skipped: $t not on PATH"; exit 0; }; done

cleanup() {
  [ -z "$SERVER_PID" ] || { kill "$SERVER_PID" 2>/dev/null; wait "$SERVER_PID" 2>/dev/null; }
  rm -rf "$TMP" "${REPOS[@]:-}" 2>/dev/null
}
REPOS=()
trap cleanup EXIT
pass() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; printf '       %s\n' "$2"; }

TMP="$(mktemp -d)"
BODY_FILE="$TMP/body"
ARGV_LOG="$TMP/argv.log"
MODE_FILE="$TMP/mode"
: > "$ARGV_LOG"

NOGH_DIR="$TMP/nogh"
mkdir -p "$NOGH_DIR"
printf '#!/bin/sh\necho "gh must not be called: $*" >&2\nexit 99\n' > "$NOGH_DIR/gh"
chmod +x "$NOGH_DIR/gh"
PATH="$NOGH_DIR:$PATH"

# Fake codex: one argv line per call (arguments joined by the unit separator). In mode "ok" it emits a
# thread.started event and writes "codex reply <n>" to the -o file. In mode "fail" it emits an error and a
# turn.failed event, writes other text to stderr last, and exits 1.
FAKE_CODEX="$TMP/fake-codex.sh"
cat > "$FAKE_CODEX" <<'EOF'
#!/bin/bash
n=$(( $(wc -l < "$ARGV_LOG") + 1 ))
printf '%s\037' "$@" | tr '\n' '\036' >> "$ARGV_LOG"; echo >> "$ARGV_LOG"
out=""
prev=""
for a in "$@"; do
  [ "$prev" = "-o" ] && out="$a"
  prev="$a"
done
if [ "$(cat "$MODE_FILE" 2>/dev/null)" = fail ]; then
  printf '{"type":"thread.started","thread_id":"thr-%d"}\n' "$n"
  printf '{"type":"error","message":"model not supported"}\n'
  printf '{"type":"turn.failed","error":{"message":"model not supported on this account"}}\n'
  echo "unrelated MCP auth error: token expired" >&2
  exit 1
fi
printf '{"type":"thread.started","thread_id":"thr-%d"}\n' "$n"
printf '{"type":"turn.started"}\n'
printf '{"type":"turn.completed","usage":{"input_tokens":1,"output_tokens":1}}\n'
[ -n "$out" ] && printf 'codex reply %d' "$n" > "$out"
echo "unrelated MCP auth error" >&2
exit 0
EOF
chmod +x "$FAKE_CODEX"
export FLEET_BOARD_CODEX="$FAKE_CODEX" ARGV_LOG MODE_FILE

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

start_server() { # $1 = planner yaml, $2 = conversation id
  if [ -n "$SERVER_PID" ]; then kill "$SERVER_PID" 2>/dev/null; wait "$SERVER_PID" 2>/dev/null; SERVER_PID=""; fi
  REPO="$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXX")"
  REPOS+=("$REPO")
  git init -q "$REPO"
  git -C "$REPO" config user.email t@example.com
  git -C "$REPO" config user.name T
  printf 'board:\n  repo: acme/toy\nworktrees:\n  dir: .fw\narchitect:\n%s\n' "$1" > "$REPO/.fleet-board.yml"
  git -C "$REPO" add .fleet-board.yml
  git -C "$REPO" commit -q -m initial
  mkdir -p "$REPO/.fleet-board/cards" "$REPO/.fleet-board/active"
  echo 1 > "$REPO/.fleet-board/next"
  export FLEET_BOARD_TEST_ARCHITECT_ID="$2"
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
  api POST /api/architect '{}'
}
restart_same_repo() { # $1 = conversation id; restarts the server on the current $REPO
  kill "$SERVER_PID" 2>/dev/null; wait "$SERVER_PID" 2>/dev/null; SERVER_PID=""
  export FLEET_BOARD_TEST_ARCHITECT_ID="$1"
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
}
argv_of() { sed -n "${1}p" "$ARGV_LOG" | tr '\037' '\n'; }
has_pair() { printf '%s\n' "$1" | grep -A1 -x -e "$2" | grep -cx -e "$3" >/dev/null; }
has_arg() { printf '%s\n' "$1" | grep -cx -e "$2" >/dev/null; }

PDIR="$TMP/logs/web/acme-toy/architect"

echo "Case: first turn runs codex exec --json -s read-only -m <model> -c developer_instructions=<persona> -o <file> <prompt>"
echo ok > "$MODE_FILE"
start_server '  provider: codex
  model: gpt-test' conv1
api POST /api/architect/conv1/messages '{"text":"first question"}'
wait_idle conv1
a1="$(argv_of 1)"
if [ "$(printf '%s\n' "$a1" | sed -n '1,4p' | tr '\n' ' ')" = "exec --json -s read-only " ]; then pass "first turn argv starts exec --json -s read-only"; else fail "first turn argv starts exec --json -s read-only" "$a1"; fi
if has_pair "$a1" -m gpt-test; then pass "first turn passes -m <model>"; else fail "first turn passes -m <model>" "$a1"; fi
persona_line="$(grep -m1 '^You are the Architect' "$SCRIPTS/../skills/architect/references/persona.md")"
case "$a1" in *"developer_instructions="*"$persona_line"*) pass "first turn passes -c developer_instructions=<persona>" ;; *) fail "first turn passes -c developer_instructions=<persona>" "$a1" ;; esac
if printf '%s\n' "$a1" | grep -A1 -x -e '-o' | tail -1 | grep -c 'reply-' >/dev/null; then pass "first turn passes -o <file>"; else fail "first turn passes -o <file>" "$a1"; fi
case "$(printf '%s\n' "$a1" | tail -2)" in *"first question"*) pass "prompt is the last argument" ;; *) fail "prompt is the last argument" "$a1" ;; esac

echo "Case: the thread_id from thread.started is saved in meta.json"
tid="$(jq -r .thread_id "$PDIR/conv1/meta.json" 2>/dev/null)"
if [ "$tid" = "thr-1" ]; then pass "meta.json holds thread_id thr-1"; else fail "meta.json holds thread_id thr-1" "got '$tid'"; fi

echo "Case: the reply recorded in the transcript is the contents of the -o file"
api GET /api/architect/conv1
reply="$(jq -r '.turns[1].text' "$BODY_FILE")"
if [ "$reply" = "codex reply 1" ]; then pass "transcript reply is the -o file contents"; else fail "transcript reply is the -o file contents" "got '$reply'"; fi

echo "Case: later turns run codex exec resume --json -c sandbox_mode=\"read-only\" -m <model> -o <file> <thread_id> <prompt>"
api POST /api/architect/conv1/messages '{"text":"second question"}'
wait_idle conv1
a2="$(argv_of 2)"
if [ "$(printf '%s\n' "$a2" | sed -n '1,3p' | tr '\n' ' ')" = "exec resume --json " ]; then pass "later turn starts exec resume --json"; else fail "later turn starts exec resume --json" "$a2"; fi
if has_pair "$a2" -c 'sandbox_mode="read-only"'; then pass "later turn passes -c sandbox_mode=\"read-only\""; else fail "later turn passes -c sandbox_mode=\"read-only\"" "$a2"; fi
if has_pair "$a2" -m gpt-test; then pass "later turn passes -m <model>"; else fail "later turn passes -m <model>" "$a2"; fi
if printf '%s\n' "$a2" | grep -A1 -x -e '-o' | tail -1 | grep -c 'reply-' >/dev/null; then pass "later turn passes -o <file>"; else fail "later turn passes -o <file>" "$a2"; fi
if [ "$(printf '%s\n' "$a2" | grep -A2 -x -e '-o' | sed -n 3p)" = "thr-1" ]; then pass "later turn passes the thread_id before the prompt"; else fail "later turn passes the thread_id before the prompt" "$a2"; fi
if has_arg "$a2" '-s'; then fail "resume has no -s flag" "$a2"; else pass "resume has no -s flag"; fi

echo "Case: on a failed turn the reply is [error] plus the turn.failed message, even when stderr ends with other text"
echo fail > "$MODE_FILE"
api POST /api/architect/conv1/messages '{"text":"third question"}'
wait_idle conv1
api GET /api/architect/conv1
reply="$(jq -r '.turns[5].text' "$BODY_FILE")"
if [ "$reply" = "[error] model not supported on this account" ]; then pass "failed turn reply is [error] + turn.failed message"; else fail "failed turn reply is [error] + turn.failed message" "got '$reply'"; fi

echo "Case: when architect.model is null no -m flag is passed"
echo ok > "$MODE_FILE"
: > "$ARGV_LOG"
start_server '  provider: codex' conv2
api POST /api/architect/conv2/messages '{"text":"hello"}'
wait_idle conv2
a3="$(argv_of 1)"
if [ -z "$a3" ]; then fail "codex was run" "no argv logged"; elif has_arg "$a3" '-m'; then fail "no -m flag when architect.model is null" "$a3"; else pass "no -m flag when architect.model is null"; fi
if has_arg "$a3" 'exec'; then pass "codex exec was run for the null-model chat"; else fail "codex exec was run for the null-model chat" "$a3"; fi

echo "Case: start_planner records the current architect.provider in meta.json"
echo ok > "$MODE_FILE"
start_server '  provider: claude' conv3
prov="$(jq -r .provider "$PDIR/conv3/meta.json" 2>/dev/null)"
if [ "$prov" = "claude" ]; then pass "start_planner records architect.provider claude in meta.json"; else fail "start_planner records architect.provider claude in meta.json" "got '$prov'"; fi

echo "Case: a chat started under claude still runs claude after the config changes to codex"
FAKE_CLAUDE="$TMP/fake-claude.sh"
CLAUDE_LOG="$TMP/claude.log"
printf '#!/bin/sh\necho called >> "%s"\nexit 0\n' "$CLAUDE_LOG" > "$FAKE_CLAUDE"
chmod +x "$FAKE_CLAUDE"
: > "$CLAUDE_LOG"
: > "$ARGV_LOG"
printf 'board:\n  repo: acme/toy\nworktrees:\n  dir: .fw\narchitect:\n  provider: codex\n' > "$REPO/.fleet-board.yml"
restart_with_claude() { :; }
FLEET_BOARD_CLAUDE="$FAKE_CLAUDE" restart_same_repo conv3x
# restart_same_repo keeps the repo, so conv3 (started under claude) is still on disk
api POST /api/architect/conv3/messages '{"text":"hello"}'
wait_idle conv3
if [ "$(wc -l < "$CLAUDE_LOG" | tr -d ' ')" = 1 ]; then pass "claude chat runs claude after config changes to codex"; else fail "claude chat runs claude after config changes to codex" "claude calls: $(wc -l < "$CLAUDE_LOG")"; fi
if [ "$(wc -l < "$ARGV_LOG" | tr -d ' ')" = 0 ]; then pass "claude chat does not run codex after config changes to codex"; else fail "claude chat does not run codex after config changes to codex" "codex was called"; fi

echo "Case: a chat started after that config change runs codex"
api POST /api/architect '{}'
api POST /api/architect/conv3x/messages '{"text":"hello"}'
wait_idle conv3x
if [ "$(wc -l < "$ARGV_LOG" | tr -d ' ')" = 1 ]; then pass "chat started after the config change runs codex"; else fail "chat started after the config change runs codex" "codex calls: $(wc -l < "$ARGV_LOG")"; fi
prov="$(jq -r .provider "$PDIR/conv3x/meta.json" 2>/dev/null)"
if [ "$prov" = "codex" ]; then pass "new chat records provider codex in meta.json"; else fail "new chat records provider codex in meta.json" "got '$prov'"; fi

assert_body() { # $1 = name, $2 = jq filter, $3 = expected value, checked on the last response body
  local got
  got="$(jq -r "$2" "$BODY_FILE" 2>/dev/null)"
  if [ "$got" = "$3" ]; then pass "$1"; else fail "$1" "got '$got', want '$3' (code $LAST_CODE)"; fi
}

echo "Case: FLEET_BOARD_TEST_ARCHITECT_ID names the conversation and FLEET_BOARD_TEST_PLANNER_ID is read when it is unset"
start_server '  provider: claude' abc
assert_body "ARCHITECT_ID=abc gives the conversation id abc" '.id' 'abc'
unset FLEET_BOARD_TEST_ARCHITECT_ID
kill "$SERVER_PID" 2>/dev/null; wait "$SERVER_PID" 2>/dev/null; SERVER_PID=""
FLEET_BOARD_TEST_PLANNER_ID=abc FLEET_BOARD_LOG_DIR="$TMP/logs2" python3 "$SCRIPTS/board-web.py" --root "$REPO" --port 0 --scripts "$SCRIPTS" \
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
assert_body "only PLANNER_ID=abc also gives the conversation id abc" '.id' 'abc'

echo
echo "Passed: $PASS  Failed: $FAIL"
[ "$FAIL" -eq 0 ]
