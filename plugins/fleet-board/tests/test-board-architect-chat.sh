#!/usr/bin/env bash
#
# Plain-bash tests for the planner chat API on board-web.py:
# POST /api/architect, POST /api/architect/<id>/messages, GET /api/architect/<id>.
# Needs python3, curl, jq.
#
# Usage: bash plugins/fleet-board/tests/test-board-architect-chat.sh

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
  rm -rf "$TMP" "$REPO" 2>/dev/null
}
trap cleanup EXIT
pass() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; printf '       %s\n' "$2"; }

TMP="$(mktemp -d)"
REPO=""
BODY_FILE="$TMP/body"
ARGV_LOG="$TMP/argv.log"
HOLD="$TMP/hold"
: > "$ARGV_LOG"

NOGH_DIR="$TMP/nogh"
mkdir -p "$NOGH_DIR"
printf '#!/bin/sh\necho "gh must not be called: $*" >&2\nexit 99\n' > "$NOGH_DIR/gh"
chmod +x "$NOGH_DIR/gh"
PATH="$NOGH_DIR:$PATH"

# Fake claude: one argv line per call (arguments joined by the unit separator), waits while
# $HOLD exists, then replies with a stream-json session whose id is sess-<call number>.
FAKE_CLAUDE="$TMP/fake-claude.sh"
cat > "$FAKE_CLAUDE" <<'EOF'
#!/bin/bash
n=$(( $(wc -l < "$ARGV_LOG") + 1 ))
printf '%s\037' "$@" | tr '\n' '\036' >> "$ARGV_LOG"; echo >> "$ARGV_LOG"
printf '%s|%s\n' "$(pwd -P)" "$(ls -A | wc -l | tr -d ' ')" >> "$CWD_LOG"
while [ -e "$HOLD" ]; do sleep 0.1; done
last="${@: -1}"
text="reply $n"
case "$*" in
  *WebFetch*)
    case "$last" in *hang*) sleep 30 ;; *break*) echo "research boom" >&2; exit 1 ;; esac
    text="research answer: Lima" ;;
  *)
    u="${last##*User:$'\n'}"
    case "$u" in research\ *) text="RESEARCH: ${u#research }" ;; esac ;;
esac
printf '{"type":"system","session_id":"sess-%d"}\n' "$n"
printf '{"type":"assistant","session_id":"sess-%d","message":{"content":[{"type":"text","text":"%s"}]}}\n' "$n" "$text"
printf '{"type":"result","session_id":"sess-%d","result":"%s","usage":{"input_tokens":11,"output_tokens":5,"cache_creation_input_tokens":3,"cache_read_input_tokens":2}}\n' "$n" "$text"
EOF
chmod +x "$FAKE_CLAUDE"
CWD_LOG="$TMP/cwd.log"
: > "$CWD_LOG"
export FLEET_BOARD_CLAUDE="$FAKE_CLAUDE" ARGV_LOG HOLD CWD_LOG FLEET_BOARD_RESEARCH_TIMEOUT=2
export FLEET_BOARD_TEST_ARCHITECT_ID=conv1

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

PDIR="$TMP/logs/web/acme-toy/architect/conv1"

echo "Case: POST /api/architect returns 200 with a conversation id and a 0700 state directory"
api POST /api/architect '{}'
assert_code 200 "conversation started"
assert_body "response carries the conversation id" '.id' 'conv1'
mode="$(stat -c %a "$PDIR" 2>/dev/null || stat -f %Lp "$PDIR" 2>/dev/null)"
if [ "$mode" = 700 ]; then pass "state directory has mode 0700"; else fail "state directory has mode 0700" "mode '$mode' for $PDIR"; fi

echo "Case: POST /api/planner returns 404 and the planner routes are gone"
api POST /api/planner '{}'
assert_code 404 "old planner start route removed"
api GET /api/planner/conv1
assert_code 404 "old planner status route removed"
api POST /api/planner/conv1/messages '{"text":"x"}'
assert_code 404 "old planner messages route removed"

echo "Case: a folder left under the old planner directory is not read"
mkdir -p "$TMP/logs/web/acme-toy/planner/old1"
printf '[]' > "$TMP/logs/web/acme-toy/planner/old1/transcript.json"
api GET /api/architect/old1
assert_code 404 "conversation under planner/ is not found through the architect route"

echo "Case: a message passes the persona text and the board context JSON to claude"
printf '## Why\nctx\n' > "$TMP/ctx-body.md"
(cd "$REPO" && bash "$SCRIPTS/board-create.sh" "Context card" "$TMP/ctx-body.md" >/dev/null 2>&1)
api POST /api/architect/conv1/messages '{"text":"first question"}'
assert_code 200 "first message accepted"
wait_idle conv1
echo "Case: GET /api/architect/<id> returns id, turns and running for a conversation with one finished turn"
api GET /api/architect/conv1
assert_body "GET carries the conversation id" '.id' 'conv1'
assert_body "GET carries running false" '.running' 'false'
assert_body "GET carries two turns" '.turns | length' '2'
assert_body "GET carries exactly id, turns and running" 'keys | join(",")' 'id,running,turns'
argv="$(sed -n 1p "$ARGV_LOG" | tr '\037' '\n')"
persona_line="$(sed -n '1,/./p' "$SCRIPTS/../skills/architect/references/persona.md" | grep -m1 '^You are the Architect')"
case "$argv" in *"$persona_line"*) pass "argv includes the persona text" ;; *) fail "argv includes the persona text" "$argv" ;; esac
case "$argv" in *'"depends_on"'*) pass "argv includes the board context JSON" ;; *) fail "argv includes the board context JSON" "$argv" ;; esac
case "$argv" in *"first question"*) pass "argv includes the user turn" ;; *) fail "argv includes the user turn" "$argv" ;; esac
case "$argv" in *--resume*) fail "first turn does not pass --resume" "$argv" ;; *) pass "first turn does not pass --resume" ;; esac

echo "Case: the second message resumes the session captured from the first reply"
api POST /api/architect/conv1/messages '{"text":"second question"}'
assert_code 200 "second message accepted"
wait_idle conv1
argv2="$(sed -n 2p "$ARGV_LOG" | tr '\037' '\n')"
if printf '%s\n' "$argv2" | grep -A1 -x -e '--resume' | grep -cx 'sess-1' >/dev/null; then pass "second turn passes --resume sess-1"; else fail "second turn passes --resume sess-1" "$argv2"; fi

echo "Case: GET returns user and assistant turns in order, running true while a reply is in progress"
api GET /api/architect/conv1
assert_body "four turns so far" '.turns | length' '4'
assert_body "turn roles alternate in order" '[.turns[].role] | join(",")' 'user,assistant,user,assistant'
assert_body "assistant turn holds the reply" '.turns[1].text' 'reply 1'
touch "$HOLD"
api POST /api/architect/conv1/messages '{"text":"third question"}'
assert_code 200 "third message accepted"
api GET /api/architect/conv1
assert_body "running is true during the reply" '.running' 'true'

echo "Case: a message posted while a reply is running returns 409"
api POST /api/architect/conv1/messages '{"text":"too soon"}'
assert_code 409 "concurrent message refused"
rm -f "$HOLD"
wait_idle conv1
assert_body "running false once the reply lands" '.running' 'false'

echo "Case: an unknown conversation id returns 404"
api GET /api/architect/nope
assert_code 404 "GET unknown id"
api POST /api/architect/nope/messages '{"text":"hi"}'
assert_code 404 "POST unknown id"

echo "Case: the first turn's board context carries the real card data"
first_argv="$(sed -n 1p "$ARGV_LOG" | tr '\037' '\n')"
case "$first_argv" in *'"title": "Context card"'*) pass "argv board context holds the created card's title" ;; *) fail "argv board context holds the created card's title" "$first_argv" ;; esac

echo "Case: each planner turn adds one planner line to the token ledger, never a card total"
LEDGER="$REPO/.fleet-board/usage.jsonl"
if [ "$(wc -l < "$LEDGER" 2>/dev/null | tr -d ' ')" = 3 ]; then pass "three turns, three ledger lines"; else fail "three turns, three ledger lines" "ledger: $(cat "$LEDGER" 2>/dev/null)"; fi
first="$(sed -n 1p "$LEDGER" 2>/dev/null)"
for f in '.kind=="architect"' '.started_at!=null and .started_at<=.ended_at' '.card==null' '.column==null' '.action=="architect"' '.role==null' '.provider=="claude"' \
         '.input==11' '.output==5' '.cache_write==3' '.cache_read==2'; do
  if printf '%s' "$first" | jq -e "$f" >/dev/null 2>&1; then pass "planner line: $f"; else fail "planner line: $f" "$first"; fi
done
USAGE_JSON="$(FLEET_BOARD_DOMAIN="$REPO" FLEET_BOARD_SUPERVISOR_SOCKET="$TMP/no-such.sock" bash "$SCRIPTS/supervisor.sh" usage --json 2>&1)"
if printf '%s' "$USAGE_JSON" | jq -e '.architect.input==33 and .architect.output==15 and .all_time.total==0' >/dev/null 2>&1; then pass "supervisor usage shows planner tokens apart from card totals"; else fail "supervisor usage shows planner tokens apart from card totals" "$USAGE_JSON"; fi

echo "Case: a stuck ledger lock never leaves the conversation still replying"
python3 - "$LEDGER.lock" "$TMP/unlock" <<'PY' &
import fcntl, os, sys, time
fd = os.open(sys.argv[1], os.O_WRONLY | os.O_CREAT, 0o600)
fcntl.flock(fd, fcntl.LOCK_EX)
open(sys.argv[1] + ".held", "w").close()
while not os.path.exists(sys.argv[2]):
    time.sleep(0.05)
PY
HOLDER=$!
for _ in $(seq 1 50); do [ -e "$LEDGER.lock.held" ] && break; sleep 0.1; done
api POST /api/architect/conv1/messages '{"text":"fourth question"}'
assert_code 200 "message accepted while the ledger lock is held"
wait_idle conv1
assert_body "conversation is not still replying" '.running' 'false'
assert_body "the reply is posted" '.turns[-1].text' 'reply 4'
touch "$TMP/unlock"
wait "$HOLDER" 2>/dev/null
for _ in $(seq 1 50); do [ "$(wc -l < "$LEDGER" | tr -d ' ')" = 4 ] && break; sleep 0.1; done
if [ "$(wc -l < "$LEDGER" | tr -d ' ')" = 4 ]; then pass "the usage line lands once the lock is released"; else fail "the usage line lands once the lock is released" "ledger: $(cat "$LEDGER")"; fi

model_of() {
  # prints the value following --model in argv line $1, or NONE when the flag is absent
  local a
  a="$(sed -n "${1}p" "$ARGV_LOG" | tr '\037' '\n')"
  if printf '%s\n' "$a" | grep -cx -e '--model' >/dev/null; then printf '%s\n' "$a" | grep -A1 -x -e '--model' | sed -n 2p; else echo NONE; fi
}
LINES_BEFORE="$(wc -l < "$ARGV_LOG" | tr -d ' ')"

echo "Case: when architect.model is null, the claude argv has no --model flag"
api POST /api/architect/conv1/messages '{"text":"model null"}'
wait_idle conv1
got="$(model_of $((LINES_BEFORE + 1)))"
if [ "$got" = NONE ]; then pass "architect.model null -> no --model flag"; else fail "architect.model null -> no --model flag" "got --model $got"; fi

echo "Case: when architect.model is set, the claude argv contains --model <model>"
printf 'board:\n  repo: acme/toy\nworktrees:\n  dir: .fw\narchitect:\n  model: opus\n' > "$REPO/.fleet-board.yml"
api POST /api/architect/conv1/messages '{"text":"model set"}'
wait_idle conv1
got="$(model_of $((LINES_BEFORE + 2)))"
if [ "$got" = opus ]; then pass "architect.model opus -> --model opus"; else fail "architect.model opus -> --model opus" "got '$got'"; fi

echo "Case: after architect.model changes, the next turn of an open chat uses the new model"
printf 'board:\n  repo: acme/toy\nworktrees:\n  dir: .fw\narchitect:\n  model: haiku\n' > "$REPO/.fleet-board.yml"
api POST /api/architect/conv1/messages '{"text":"model changed"}'
wait_idle conv1
got="$(model_of $((LINES_BEFORE + 3)))"
if [ "$got" = haiku ]; then pass "changed architect.model haiku -> --model haiku on the next turn"; else fail "changed architect.model haiku -> --model haiku on the next turn" "got '$got'"; fi

# prints the value following --tools in argv line $1, or NONE when the flag is absent
tools_of() {
  local a
  a="$(sed -n "${1}p" "$ARGV_LOG" | tr '\037' '\n')"
  if printf '%s\n' "$a" | grep -cx -e '--tools' >/dev/null; then printf '%s\n' "$a" | grep -A1 -x -e '--tools' | sed -n 2p; else echo NONE; fi
}

echo "Case: a planner turn's argv limits the built-in tools to Read, Grep, Glob and WebSearch"
got="$(tools_of 1)"
if [ "$got" = "Read,Grep,Glob,WebSearch,Write" ]; then pass "first planner turn passes --tools Read,Grep,Glob,WebSearch,Write (Write is for the outbox only)"; else fail "first planner turn passes --tools Read,Grep,Glob,WebSearch,Write (Write is for the outbox only)" "got '$got'"; fi

echo "Case: a planner turn's argv does not include Bash, Edit or NotebookEdit (Write only for the outbox) among its allowed tools"
got="$(tools_of 1)"
if [ "$got" != NONE ] && ! printf '%s\n' "$got" | tr ', ' '\n\n' | grep -cxE 'Bash|Edit|NotebookEdit' >/dev/null; then
  pass "planner turn tool list holds none of Bash, Edit, NotebookEdit"
else
  fail "planner turn tool list holds none of Bash, Edit, NotebookEdit" "tools: '$got'"
fi

echo "Case: a resumed planner turn carries the same tool limit as the first turn"
got="$(tools_of 2)"
if sed -n 2p "$ARGV_LOG" | tr '\037' '\n' | grep -cx -e '--resume' >/dev/null && [ "$got" = "Read,Grep,Glob,WebSearch,Write" ]; then
  pass "resumed planner turn passes --tools Read,Grep,Glob,WebSearch,Write (Write is for the outbox only)"
else
  fail "resumed planner turn passes --tools Read,Grep,Glob,WebSearch,Write (Write is for the outbox only)" "got '$got'"
fi

echo "Case: the argument after the --tools list is an option or --, never the prompt"
for ln in 1 2; do
  nxt="$(sed -n "${ln}p" "$ARGV_LOG" | tr '\037' '\n' | grep -A2 -x -e '--tools' | sed -n 3p)"
  case "$nxt" in -*) pass "turn $ln: argument after --tools list is '$nxt'" ;; *) fail "turn $ln: argument after --tools list is an option or --" "got '$nxt'" ;; esac
done

# prints the value following flag $2 in argv line $1, or NONE when the flag is absent
flag_of() {
  local a
  a="$(sed -n "${1}p" "$ARGV_LOG" | tr '\037' '\n')"
  if printf '%s\n' "$a" | grep -cx -e "$2" >/dev/null; then printf '%s\n' "$a" | grep -A1 -x -e "$2" | sed -n 2p; else echo NONE; fi
}

echo "Case: the first and the resumed planner turn pass --permission-mode dontAsk"
for ln in 1 2; do
  got="$(flag_of $ln --permission-mode)"
  if [ "$got" = dontAsk ]; then pass "turn $ln passes --permission-mode dontAsk"; else fail "turn $ln passes --permission-mode dontAsk" "got '$got'"; fi
done

echo "Case: --permission-mode stays dontAsk when headless.permission_mode is acceptEdits"
printf 'board:\n  repo: acme/toy\nworktrees:\n  dir: .fw\nheadless:\n  permission_mode: acceptEdits\n' > "$REPO/.fleet-board.yml"
LB="$(wc -l < "$ARGV_LOG" | tr -d ' ')"
api POST /api/architect/conv1/messages '{"text":"accept edits"}'
wait_idle conv1
got="$(flag_of $((LB + 1)) --permission-mode)"
if [ "$got" = dontAsk ]; then pass "acceptEdits config -> resumed turn still --permission-mode dontAsk"; else fail "acceptEdits config -> resumed turn still --permission-mode dontAsk" "got '$got'"; fi

echo "Case: both turns carry --allowedTools WebSearch"
for ln in 1 2; do
  got="$(flag_of $ln --allowedTools)"
  if [ "$got" = WebSearch ]; then pass "turn $ln passes --allowedTools WebSearch"; else fail "turn $ln passes --allowedTools WebSearch" "got '$got'"; fi
done

echo "Case: both turns carry --disallowedTools naming the secret-file Read rules"
for ln in 1 2; do
  got="$(flag_of $ln --disallowedTools)"
  for rule in 'Read(**/.env)' 'Read(**/.env.*)' 'Read(**/*.pem)' 'Read(**/*.key)' 'Read(~/.ssh/**)' 'Read(~/.aws/**)'; do
    if printf '%s\n' "$got" | tr ',' '\n' | grep -cxF -e "$rule" >/dev/null; then pass "turn $ln --disallowedTools names $rule"; else fail "turn $ln --disallowedTools names $rule" "got '$got'"; fi
  done
done

echo "Case: the argument after each variadic list is an option, never the prompt"
for ln in 1 2; do
  for fl in --tools --allowedTools --disallowedTools; do
    nxt="$(sed -n "${ln}p" "$ARGV_LOG" | tr '\037' '\n' | grep -A2 -x -e "$fl" | sed -n 3p)"
    case "$nxt" in -*) pass "turn $ln: argument after $fl list is '$nxt'" ;; *) fail "turn $ln: argument after $fl list is an option" "got '$nxt'" ;; esac
  done
done

echo "Case: the import-preview session started by Draft cards runs with the import session's tool limit (card 446)"
LINES_BEFORE_DRAFT="$(wc -l < "$ARGV_LOG" | tr -d ' ')"
api POST /api/architect/conv1/draft '{}'
assert_code 200 "draft accepted"
for _ in $(seq 1 50); do
  [ "$(wc -l < "$ARGV_LOG" | tr -d ' ')" -gt "$LINES_BEFORE_DRAFT" ] && break
  sleep 0.1
done
dargv="$(sed -n "$((LINES_BEFORE_DRAFT + 1))p" "$ARGV_LOG" | tr '\037' '\n')"
case "$dargv" in *"/fleet-board:import-plan"*) pass "draft session runs the import-plan preview" ;; *) fail "draft session runs the import-plan preview" "$dargv" ;; esac
# Draft cards hands the planner's replies (which may quote web search results) to the import preview,
# so it runs capped: dontAsk, only the preview's tools, and no web tool
dtools="$(printf '%s\n' "$dargv" | grep -A1 -x -e '--tools' | sed -n 2p)"
dmode="$(printf '%s\n' "$dargv" | grep -A1 -x -e '--permission-mode' | sed -n 2p)"
if [ "$dtools" = "Read,Grep,Glob,Write,Bash" ] && [ "$dmode" = dontAsk ]; then
  pass "draft session argv passes --tools Read,Grep,Glob,Write,Bash in dontAsk"
else
  fail "draft session argv passes --tools Read,Grep,Glob,Write,Bash in dontAsk" "tools '$dtools', mode '$dmode'"
fi
if printf '%s\n' "$dargv" | grep -cE 'WebSearch|WebFetch' >/dev/null; then
  fail "draft session argv names no web tool" "$dargv"
else
  pass "draft session argv names no web tool"
fi

echo "Case: a planner reply that asks for research starts a separate research session (card 447)"
LB="$(wc -l < "$ARGV_LOG" | tr -d ' ')"
LL="$(wc -l < "$LEDGER" | tr -d ' ')"
api POST /api/architect/conv1/messages '{"text":"research capital of Peru"}'
assert_code 200 "research-asking message accepted"
for _ in $(seq 1 100); do [ "$(wc -l < "$ARGV_LOG" | tr -d ' ')" -ge $((LB + 3)) ] && break; sleep 0.1; done
wait_idle conv1
RARGV="$(sed -n "$((LB + 2))p" "$ARGV_LOG" | tr '\037' '\n')"
rtools="$(printf '%s\n' "$RARGV" | grep -A1 -x -e '--tools' | sed -n 2p)"
rmode="$(printf '%s\n' "$RARGV" | grep -A1 -x -e '--permission-mode' | sed -n 2p)"
rallow="$(printf '%s\n' "$RARGV" | grep -A1 -x -e '--allowedTools' | sed -n 2p)"
if [ "$rtools" = "WebSearch,WebFetch" ]; then pass "research argv passes --tools WebSearch,WebFetch"; else fail "research argv passes --tools WebSearch,WebFetch" "got '$rtools': $RARGV"; fi
if [ "$rmode" = dontAsk ]; then pass "research argv passes --permission-mode dontAsk"; else fail "research argv passes --permission-mode dontAsk" "got '$rmode'"; fi
if [ "$rallow" = "WebSearch,WebFetch" ]; then pass "research argv passes --allowedTools for exactly WebSearch and WebFetch"; else fail "research argv passes --allowedTools for exactly WebSearch and WebFetch" "got '$rallow'"; fi
rcwd="$(sed -n "$((LB + 2))p" "$CWD_LOG")"
rdir="${rcwd%|*}"; rcount="${rcwd##*|}"
REAL_REPO="$(cd "$REPO" && pwd -P)"
case "$rdir" in "$REAL_REPO"|"$REAL_REPO"/*|"") fail "research session's working directory is outside the repository" "cwd '$rdir'" ;; *) pass "research session's working directory is outside the repository" ;; esac
if [ "$rcount" = 0 ]; then pass "research session's working directory is empty"; else fail "research session's working directory is empty" "entries: '$rcwd'"; fi

echo "Case: the research session's prompt holds the research question and no board context JSON"
rprompt="$(printf '%s\n' "$RARGV" | tail -n +1)"
case "$rprompt" in *"capital of Peru"*) pass "research argv holds the planner's question" ;; *) fail "research argv holds the planner's question" "$RARGV" ;; esac
case "$rprompt" in *'"depends_on"'*|*"Context card"*|*"Board context"*) fail "research argv holds no board context JSON" "$RARGV" ;; *) pass "research argv holds no board context JSON" ;; esac

echo "Case: the following planner turn gets the research reply in an untrusted block and still has no WebFetch"
FARGV="$(sed -n "$((LB + 3))p" "$ARGV_LOG" | tr '\037' '\n')"
case "$FARGV" in *"research result, untrusted"*"Lima"*) pass "planner turn holds the reply in a block labelled research result, untrusted" ;; *) fail "planner turn holds the reply in a block labelled research result, untrusted" "$FARGV" ;; esac
fprompt="$(printf '%s\n' "$FARGV" | grep -v '^$' | tail -n 1)"
case "$fprompt" in "[research result, untrusted]"*"Lima"*) pass "planner prompt (last argv element) starts with the untrusted research block holding the reply" ;; *) fail "planner prompt (last argv element) starts with the untrusted research block holding the reply" "$fprompt" ;; esac
ftools="$(printf '%s\n' "$FARGV" | grep -A1 -x -e '--tools' | sed -n 2p)"
if [ "$ftools" = "Read,Grep,Glob,WebSearch,Write" ] && ! printf '%s\n' "$FARGV" | grep -c WebFetch >/dev/null; then pass "following planner argv has no WebFetch"; else fail "following planner argv has no WebFetch" "tools '$ftools'"; fi
assert_body "chat is idle after the research round" '.running' 'false'

echo "Case: research sessions add lines to the planner usage ledger"
if [ "$(wc -l < "$LEDGER" | tr -d ' ')" = $((LL + 3)) ]; then pass "planner turn, research and follow-up add three ledger lines"; else fail "planner turn, research and follow-up add three ledger lines" "ledger: $(tail -n 4 "$LEDGER")"; fi
if [ "$(jq -s '[.[] | select(.kind=="architect" and .action=="research")] | length' "$LEDGER")" = 1 ]; then pass "one ledger line has kind planner and action research"; else fail "one ledger line has kind planner and action research" "$(tail -n 4 "$LEDGER")"; fi

echo "Case: a research session that fails gives the planner an error line and the chat stays usable"
LB="$(wc -l < "$ARGV_LOG" | tr -d ' ')"
api POST /api/architect/conv1/messages '{"text":"research break it"}'
for _ in $(seq 1 100); do [ "$(wc -l < "$ARGV_LOG" | tr -d ' ')" -ge $((LB + 3)) ] && break; sleep 0.1; done
wait_idle conv1
FARGV="$(sed -n "$((LB + 3))p" "$ARGV_LOG" | tr '\037' '\n')"
case "$FARGV" in *"[research error]"*) pass "planner turn gets a research error line" ;; *) fail "planner turn gets a research error line" "$FARGV" ;; esac
fprompt="$(printf '%s\n' "$FARGV" | grep -v '^$' | tail -n 1)"
case "$fprompt" in "[research error]"*) pass "planner prompt (last argv element) is a research error line" ;; *) fail "planner prompt (last argv element) is a research error line" "$fprompt" ;; esac
case "$fprompt" in *"[research result"*) fail "failed research prompt holds no result block" "$fprompt" ;; *) pass "failed research prompt holds no result block" ;; esac
assert_body "chat is idle after a failed research" '.running' 'false'
api POST /api/architect/conv1/messages '{"text":"still there?"}'
assert_code 200 "chat accepts a message after a failed research"
wait_idle conv1

echo "Case: a research session that times out gives the planner an error line"
LB="$(wc -l < "$ARGV_LOG" | tr -d ' ')"
api POST /api/architect/conv1/messages '{"text":"research hang forever"}'
for _ in $(seq 1 150); do [ "$(wc -l < "$ARGV_LOG" | tr -d ' ')" -ge $((LB + 3)) ] && break; sleep 0.1; done
wait_idle conv1
FARGV="$(sed -n "$((LB + 3))p" "$ARGV_LOG" | tr '\037' '\n')"
case "$FARGV" in *"[research error]"*) pass "timed-out research gives the planner an error line" ;; *) fail "timed-out research gives the planner an error line" "$FARGV" ;; esac
fprompt="$(printf '%s\n' "$FARGV" | grep -v '^$' | tail -n 1)"
case "$fprompt" in "[research error]"*) pass "timed-out research prompt (last argv element) is an error line" ;; *) fail "timed-out research prompt (last argv element) is an error line" "$fprompt" ;; esac
assert_body "chat is idle after a timed-out research" '.running' 'false'

echo ""
echo "Results:$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
