#!/usr/bin/env bash
#
# Plain-bash tests for hooks/gate.sh, the PreToolUse(Bash) gate (offline, fake gh).
# No framework, no dependencies beyond POSIX tools, jq and git.
#
# Usage: bash plugins/fleet-board/tests/test-gate.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
HOOK="${SCRIPT_DIR}/../hooks/gate.sh"
HOOK_FIXTURES="$SCRIPT_DIR/../fixtures/hooks"
CONFIG_FIXTURES="$SCRIPT_DIR/../fixtures/config"
FIXTURES="$SCRIPT_DIR/../fixtures/gh"

unset FLEET_BOARD_CONFIG FAKE_GH_DELAY FLEET_BOARD_LOCK_WAIT FLEET_BOARD_GATE_TIMEOUT CDPATH RUN_CWD GH_REPO GH_HOST || true

PASS=0
FAIL=0
LAST_OUT=""
LAST_ERR=""
LAST_EXIT=0
LAST_PAYLOAD=""
CLEANUP_DIRS=()
ORIG_PATH="$PATH"
REAL_JQ="$(command -v jq)"
# the local login (fb_login) is the author the fixtures write the manager note as
export FLEET_BOARD_USER=fleet-bot

# Choose a bash executable for consistent invocation.
# Prefer /bin/bash if available (standard on macOS/BSD), else use bash from PATH.
if [ -x /bin/bash ]; then
  BASH_EXE="/bin/bash"
else
  BASH_EXE="bash"
fi

cleanup() {
  for dir in ${CLEANUP_DIRS[@]+"${CLEANUP_DIRS[@]}"}; do
    rm -rf "$dir" 2>/dev/null || true
  done
}
trap cleanup EXIT

pass() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; printf '       %s\n' "$2"; }

assert_exit() {
  if [ "$LAST_EXIT" = "$2" ]; then pass "$1"; else fail "$1" "expected exit $2, got $LAST_EXIT (stderr: $LAST_ERR)"; fi
}

assert_stdout_exact() {
  if [ "$LAST_OUT" = "$2" ]; then pass "$1"; else fail "$1" "expected stdout: '$2', got: '$LAST_OUT'"; fi
}

assert_stderr_contains() {
  case "$LAST_ERR" in
    *"$2"*) pass "$1" ;;
    *) fail "$1" "expected to find '$2' in stderr, got: '$LAST_ERR'" ;;
  esac
}

assert_stderr_exact() {
  if [ "$LAST_ERR" = "$2" ]; then pass "$1"; else fail "$1" "expected exact stderr: '$2', got: '$LAST_ERR'"; fi
}

assert_equal() {
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected '$3', got '$2'"; fi
}

# Exit 0, empty stdout, empty stderr
assert_silent_allow() {
  assert_exit "$1: exit 0" 0
  assert_stdout_exact "$1: no stdout" ""
  assert_stderr_exact "$1: no stderr" ""
}

# Exit 2 with the reason on stderr and nothing on stdout
assert_blocked() {
  assert_exit "$1: exit 2" 2
  assert_stderr_contains "$1: reason" "$2"
  assert_stdout_exact "$1: no stdout" ""
}

assert_no_calls() {
  if [ ! -e "$FAKE_GH_DIR/calls.log" ]; then
    pass "$1"
  else
    fail "$1" "expected no gh calls, got: $(tr '\n' ';' < "$FAKE_GH_DIR/calls.log")"
  fi
}

assert_log_has() {
  if grep -Fq -- "$2" "$FAKE_GH_DIR/calls.log" 2>/dev/null; then
    pass "$1"
  else
    fail "$1" "expected '$2' in calls.log, got: $(tr '\n' ';' 2>/dev/null < "$FAKE_GH_DIR/calls.log")"
  fi
}

assert_log_lacks() {
  if grep -Fq -- "$2" "$FAKE_GH_DIR/calls.log" 2>/dev/null; then
    fail "$1" "did not expect '$2' in calls.log, got: $(tr '\n' ';' < "$FAKE_GH_DIR/calls.log")"
  else
    pass "$1"
  fi
}

# run_hook FIXTURE CMD: build the PreToolUse payload with jq (so quotes in CMD
# stay valid JSON), feed it to the hook on stdin, capture stdout/stderr/exit.
# The payload's cwd is $RUN_CWD when set, else $REPO; PAYLOAD_EDIT is a jq
# filter applied last (del(.cwd)). The hook is killed after
# $HOOK_LIMIT seconds (default 30) so a hang fails the case instead of the
# suite; LAST_SECS is the wall time in whole seconds.
run_hook() {
  local fixture="$HOOK_FIXTURES/$1" cmd="$2" tmpout tmperr pid w start
  LAST_PAYLOAD="$(jq -c --arg c "$cmd" --arg d "${RUN_CWD:-$REPO}" ".cwd=\$d | .tool_input.command=\$c${PAYLOAD_EDIT:+ | $PAYLOAD_EDIT}" "$fixture")"
  tmpout="$(mktemp)"
  tmperr="$(mktemp)"
  start=$SECONDS
  PATH="${HOOK_PATH:-$PATH}" "$BASH_EXE" "$HOOK" > "$tmpout" 2> "$tmperr" <<<"$LAST_PAYLOAD" &
  pid=$!
  ( sleep "${HOOK_LIMIT:-30}" & s=$!; trap 'kill $s 2>/dev/null; exit 0' TERM; wait $s; kill -KILL $pid ) >/dev/null 2>&1 &
  w=$!
  wait $pid 2>/dev/null
  LAST_EXIT=$?
  kill -TERM $w 2>/dev/null; wait $w 2>/dev/null
  LAST_SECS=$((SECONDS - start))
  LAST_OUT="$(cat "$tmpout")"
  LAST_ERR="$(cat "$tmperr")"
  rm -f "$tmpout" "$tmperr"
}

assert_fast() {
  if [ "$LAST_SECS" -lt "$2" ]; then pass "$1"; else fail "$1" "took ${LAST_SECS}s, limit ${2}s (exit $LAST_EXIT)"; fi
}

# local_card N STATE BODY: seeds a card file in the local store of $REPO
local_card() {
  jq -n --argjson n "$1" --arg s "$2" --arg b "$3" \
    '{number: $n, title: ("card " + ($n | tostring)), body: $b, state: $s, labels: [], next_comment_id: 1, comments: []}' \
    > "$REPO/.fleet-board/cards/$1.json"
}

# setup_case CONFIG: a fresh repo (the payload's cwd) and a fresh fake gh.
# CONFIG is one of: none, human, auto, local-auto, hmb, invalid (a config config.sh refuses).
# human, auto, stages and hmb: a local store whose cards 12 (ready, with
# acceptance), 13 (ready, none) and 14 (human_qa) come from the issue fixtures
# card_routes names (tests/routes-store.sh); human and auto set merge.policy.
setup_case() {
  REPO="$(mktemp -d)"
  git init -q "$REPO"
  case "$1" in
    none) ;;
    human|auto)
      cat > "$REPO/.fleet-board.yml" << YML
board:
  repo: acme/toy
merge:
  policy: $1
worktrees:
  dir: .fw
YML
      ;;
    local-auto)
      cat > "$REPO/.fleet-board.yml" << YML
board:
  repo: acme/toy
merge:
  policy: auto
worktrees:
  dir: .fw
YML
      mkdir -p "$REPO/.fleet-board/cards"
      echo 1 > "$REPO/.fleet-board/next"
      local_card 12 backlog "## Scope
- src/a.sh

## Acceptance
- works"
      local_card 13 backlog "just a body"
      local_card 14 human_qa "## Acceptance
- works"
      # a card read on local carries the fields: #12 and #14 store their bullet as acceptance
      for c in 12 14; do
        jq '.acceptance = ["works"] | .blocked_by = []' "$REPO/.fleet-board/cards/$c.json" > "$REPO/c.tmp" && mv "$REPO/c.tmp" "$REPO/.fleet-board/cards/$c.json"
      done
      # card fields: acceptance [] with a body that still has the heading; items with no heading
      jq -n '{number: 15, title: "card 15", body: "## Acceptance\n- works\n", acceptance: [], blocked_by: [], state: "backlog", labels: [], next_comment_id: 1, comments: []}' \
        > "$REPO/.fleet-board/cards/15.json"
      jq -n '{number: 16, title: "card 16", body: "## Scope\n- src/a.sh\n", acceptance: ["works"], blocked_by: [], state: "backlog", labels: [], next_comment_id: 1, comments: []}' \
        > "$REPO/.fleet-board/cards/16.json"
      # acceptance items but a Scope that names no path (17); a bare path in Scope (18)
      jq -n '{number: 17, title: "card 17", body: "## Scope\nEverything in the card.\n", acceptance: ["works"], blocked_by: [], state: "backlog", labels: [], next_comment_id: 1, comments: []}' \
        > "$REPO/.fleet-board/cards/17.json"
      jq -n '{number: 18, title: "card 18", body: "## Scope\n- plugins/a/b.sh\n- c.json (notes)\n", acceptance: ["works"], blocked_by: [], state: "backlog", labels: [], next_comment_id: 1, comments: []}' \
        > "$REPO/.fleet-board/cards/18.json"
      ;;
    stages) cp "$CONFIG_FIXTURES/stages.yml" "$REPO/.fleet-board.yml" ;;
    hmb) cp "$CONFIG_FIXTURES/hmb.yml" "$REPO/.fleet-board.yml" ;;
    invalid) cp "$CONFIG_FIXTURES/removed-backend-key.yml" "$REPO/.fleet-board.yml" ;;
    *) echo "setup_case: unknown config $1" >&2; exit 1 ;;
  esac
  case "$1" in
    human|auto|stages|hmb)
      card_routes > "$REPO/.store-routes"
      bash "$SCRIPT_DIR/routes-store.sh" "$REPO/.store-routes" "$REPO" >/dev/null \
        || { echo "setup_case: cannot seed the store" >&2; exit 1; }
      rm -f "$REPO/.store-routes" ;;
  esac

  FAKE_GH_DIR="$(mktemp -d)"
  ROUTES="$FAKE_GH_DIR/routes.txt"
  BIN="$FAKE_GH_DIR/bin"
  mkdir -p "$BIN"
  ln -s "$SCRIPT_DIR/fake-gh.sh" "$BIN/gh"
  : > "$ROUTES"
  ln -s "$SCRIPT_DIR/fake-date.sh" "$BIN/date"
  REAL_DATE="$(PATH="$ORIG_PATH" command -v date)"
  export REAL_DATE

  # Reset environment between cases
  unset FB_TEST_TODAY FLEET_BOARD_TODAY FAKE_GH_DELAY FLEET_BOARD_LOCK_WAIT FLEET_BOARD_CONFIG FLEET_BOARD_GATE_TIMEOUT CDPATH RUN_CWD HOOK_PATH HOOK_LIMIT PAYLOAD_EDIT || true
  PATH="$BIN:$ORIG_PATH"
  export FAKE_GH_DIR FAKE_GH_ROUTES="$ROUTES" PATH

  # Run from a neutral directory: the hook must use the payload's cwd
  cd "$FAKE_GH_DIR"

  CLEANUP_DIRS+=("$REPO")
  CLEANUP_DIRS+=("$FAKE_GH_DIR")
}

# Routes every card read needs (G1a, G1b, G3)
card_routes() {
  cat << ROUTESEOF
api user	0	$FIXTURES/labels/user.json
api repos/acme/toy/issues/12	0	$FIXTURES/labels/issue-12.json
api repos/acme/toy/issues/13	0	$FIXTURES/labels/issue-13-no-acceptance.json
api repos/acme/toy/issues/14	0	$FIXTURES/labels/issue-14-human-qa.json
api --paginate repos/acme/toy/issues/*/comments	0	$FIXTURES/labels/comments-none.json
ROUTESEOF
}

# Routes every PR lookup under merge.policy auto needs
pr_routes() {
  cat << ROUTESEOF
pr view 3 --json*	0	$FIXTURES/pr/pr-3-draft.json
pr view 4 -R other/repo --json*	0	$FIXTURES/pr/pr-4-green.json
pr view 4 --json*	0	$FIXTURES/pr/pr-4-green.json
pr view 5 --json*	0	$FIXTURES/pr/pr-5-red.json
pr view 6 --json*	0	$FIXTURES/pr/pr-6-nochecks.json
ROUTESEOF
}

# stall_gh GLOB SECS: gh calls whose arguments match GLOB answer SECS seconds
# late (logged at once, answered after the sleep); other calls are unchanged
stall_gh() {
  rm -f "$BIN/gh"
  cat > "$BIN/gh" << STALLEOF
#!/usr/bin/env bash
out="\$("$SCRIPT_DIR/fake-gh.sh" "\$@")"; rc=\$?
pat='$1'
case "\$*" in \$pat) sleep $2 ;; esac
printf '%s' "\$out"
exit \$rc
STALLEOF
  chmod +x "$BIN/gh"
}

# stall_read SECS: the local card read (board-read.sh, the jq call that finds
# the note) answers SECS seconds late; every other jq call is real jq
stall_read() {
  cat > "$BIN/jq" << JQEOF
#!/usr/bin/env bash
case "\$*" in *find_note*) sleep $1 ;; esac
exec "$REAL_JQ" "\$@"
JQEOF
  chmod +x "$BIN/jq"
}

# jq_fault MODE: the config read of merge.policy (fb_cfg merge.policy) fails
# (MODE fail) or prints nothing (MODE empty); every other jq call is real jq
jq_fault() {
  cat > "$BIN/jq" << JQEOF
#!/usr/bin/env bash
case "\$*" in *"--arg p merge.policy"*) [ "$1" = fail ] && exit 5; exit 0 ;; esac
exec "$REAL_JQ" "\$@"
JQEOF
  chmod +x "$BIN/jq"
}

echo "Test: hooks/gate.sh"
echo ""

# ---------------------------------------------------------------------------
# AC4.5 inert-no-config
setup_case none
card_routes > "$ROUTES"
pr_routes >> "$ROUTES"
for c in "gh pr merge 3" "bash scripts/board-move.sh 14 done" "ls -la"; do
  run_hook bash.json "$c"
  assert_silent_allow "inert-no-config: $c"
done
assert_no_calls "inert-no-config: calls.log does not exist"

# ---------------------------------------------------------------------------
# AC4.5 non-bash-tool (config present, merge.policy human, and a command that
# would be blocked if the tool were Bash)
setup_case human
card_routes > "$ROUTES"
run_hook edit.json "gh pr merge 4"
assert_equal "non-bash-tool: payload tool_name is Edit" "$(jq -r .tool_name <<<"$LAST_PAYLOAD")" "Edit"
assert_silent_allow "non-bash-tool"
assert_no_calls "non-bash-tool: no gh calls"

# ---------------------------------------------------------------------------
# ordinary-command-fast-path
# FLEET_BOARD_CONFIG points at an invalid config: a hook that read the config
# for an ordinary command would block it. The gated command shows the
# sentinel is live.
setup_case human
card_routes > "$ROUTES"
export FLEET_BOARD_CONFIG="$CONFIG_FIXTURES/removed-backend-key.yml"
run_hook bash.json "npm test -- --runTestsByPath a.test.ts"
assert_silent_allow "ordinary-command-fast-path"
assert_no_calls "ordinary-command-fast-path: no gh calls"
run_hook bash.json "gh pr merge 4"
assert_blocked "ordinary-command-fast-path: the invalid-config sentinel is read for a gated command" "invalid"
unset FLEET_BOARD_CONFIG

# ---------------------------------------------------------------------------
# AC4.1 move-out-of-human-qa
# (Plan deviation, review cycle 1: the plan's "cd /tmp && board-move.sh 14 done"
# became "cd sub && ...". The hook now evaluates a command in the directory a
# literal cd moves it to, and /tmp has no .fleet-board.yml, so board-move.sh
# could not move anything there. sub is inside the configured repo.)
setup_case human
card_routes > "$ROUTES"
mkdir -p "$REPO/sub"
for c in "bash /x/scripts/board-move.sh 14 ready" \
         "cd sub && board-move.sh 14 done" \
         'FOO=1 bash -c "board-move 14 in_review"'; do
  run_hook bash.json "$c"
  assert_blocked "move-out-of-human-qa: $c" "Human QA"
  assert_stderr_contains "move-out-of-human-qa: $c: names #14" "#14"
  assert_stderr_contains "move-out-of-human-qa: $c: gate prefix" "fleet-board gate: "
done
run_hook bash.json "board-move.sh 14 human_qa"
assert_silent_allow "move-out-of-human-qa: board-move.sh 14 human_qa"

# ---------------------------------------------------------------------------
# G4: only a person approves, confirms or rejects a premise proposal
setup_case human
card_routes > "$ROUTES"
mkdir -p "$REPO/x"
G4MSG="only a person approves or confirms a premise proposal; run it in a terminal or use the board page"
for c in "bash plugins/fleet-board/scripts/premise-settle.sh approve 12" \
         "bash scripts/premise-settle.sh confirm 12" \
         "premise-settle.sh reject 12" \
         "cd x && bash ../scripts/premise-settle.sh approve 12" \
         "bash /opt/fleet/plugins/fleet-board/scripts/premise-settle.sh confirm 12"; do
  run_hook bash.json "$c"
  assert_blocked "G4: $c" "fleet-board gate: $G4MSG"
done
for c in "bash scripts/premise-settle.sh propose 12 f.json" \
         "bash scripts/premise.sh show 12" \
         "cd x && bash ../scripts/premise-settle.sh propose 12 f.json"; do
  run_hook bash.json "$c"
  assert_silent_allow "G4 allows: $c"
done
setup_case none
for c in "bash scripts/premise-settle.sh approve 12"; do
  run_hook bash.json "$c"
  assert_silent_allow "G4 is inert with no .fleet-board.yml: $c"
done


# ---------------------------------------------------------------------------
# G5: only a person or the supervisor changes an epic
setup_case human
card_routes > "$ROUTES"
G5MSG="fleet-board gate: only a person or the supervisor changes an epic; use the board page or a terminal"
for c in "epic.sh record 1 7 f.json" \
         "bash scripts/epic.sh set-intent 1 f" \
         "epic.sh approve-design 1 f" \
         "epic.sh create --title-file f" \
         "epic.sh set-state 1 closed" \
         "epic.sh clear-attention 1 0" \
         "epic.sh fail 1 7" \
         "epic.sh export 1" \
         "epic.sh choose-sample 1 a" \
         "bash /opt/fleet/plugins/fleet-board/scripts/EPIC.SH set-state 1 closed" \
         "scripts/epi?.sh set-intent 1 f" \
         "bash scripts/epic.sh" \
         "echo ok; scripts/epic.sh set-state 1 open"; do
  run_hook bash.json "$c"
  assert_blocked "G5 blocks: $c" "$G5MSG"
done
for c in "epic.sh read 1" "epic.sh list" "epic.sh list --all" "epic.sh pending" "epic.sh report 1" "epic.sh relations 1" \
         "bash plugins/fleet-board/scripts/epic.sh read 1"; do
  run_hook bash.json "$c"
  assert_silent_allow "G5 allows: $c"
done
run_hook bash.json 'epic.sh "$V" 1'
assert_blocked "G5 unknown: a verb in a variable" "$G5MSG"
run_hook bash.json 'echo list | xargs epic.sh'
assert_blocked "G5 unknown: words from xargs" "$G5MSG"
for c in "cat scripts/epic.sh" \
         "sed -n 1,5p scripts/epic.sh" \
         "grep -n create scripts/epic.sh" \
         "git diff origin/main -- scripts/epic.sh" \
         "git log --oneline -- scripts/epic.sh" \
         "sed -i.bak 's/a/b/' scripts/epic.sh" \
         "grep -rn epic plugins/" \
         "rg epic scripts/epic.sh" \
         "head -5 scripts/epic.sh" \
         "tail -5 scripts/epic.sh" \
         "wc -l scripts/epic.sh" \
         "diff scripts/epic.sh /tmp/epic.sh" \
         "ls scripts/epic.sh" \
         "bash -n scripts/epic.sh" \
         "ls scripts/*.sh" \
         "if cat scripts/epic.sh; then :; fi" \
         "cat scripts/epic.sh | head -3"; do
  run_hook bash.json "$c"
  assert_silent_allow "G5 reads: $c"
done
for c in "timeout 60 epic.sh approve-design 1 f" \
         "env X=1 epic.sh set-intent 1 f" \
         "nohup epic.sh create --title-file f" \
         "command epic.sh set-state 1 closed" \
         "exec epic.sh fail 1 7" \
         "xargs epic.sh set-intent 1" \
         "find . -exec scripts/epic.sh set-intent 1 f ';'" \
         ". scripts/epic.sh" \
         "source scripts/epic.sh" \
         "bash -x scripts/epic.sh record 1 7 f.json" \
         "git bisect run scripts/epic.sh approve-design 1 f" \
         "git -c alias.x='!scripts/epic.sh set-intent 1 f' x" \
         "sudo -u x epic.sh set-intent 1 f" \
         "bash -c 'scripts/epic.sh set-intent 1 f'" \
         "cat scripts/epic.sh | bash -s set-intent 1 f" \
         "bash < scripts/epic.sh" \
         "X=scripts/epic.sh git log" \
         "git -c core.pager=cat log -- scripts/epic.sh" \
         "git grep -Oscripts/epic.sh x" \
         "git rebase --exec scripts/epic.sh main" \
         "rg --pre scripts/epic.sh x" \
         "sed -n 's/x/y/e' scripts/epic.sh" \
         "sed '1e scripts/epic.sh fail 1 7' x" \
         "sed -f prog.sed scripts/epic.sh" \
         "sed --expression=1e scripts/epic.sh"; do
  run_hook bash.json "$c"
  assert_blocked "G5 wrapped: $c" "$G5MSG"
done
for c in "timeout 60 epic.sh read 1" "env X=1 epic.sh list"; do
  run_hook bash.json "$c"
  assert_silent_allow "G5 wrapped reader: $c"
done
for c in "grep -rn epic plugins/" "git commit -m 'the epic record'" "echo epic"; do
  run_hook bash.json "$c"
  assert_silent_allow "G5 never matches the bare word epic: $c"
done
setup_case none
for c in "epic.sh record 1 7 f.json" "bash scripts/epic.sh set-intent 1 f" "epic.sh approve-design 1 f"; do
  run_hook bash.json "$c"
  assert_silent_allow "G5 is inert with no .fleet-board.yml: $c"
done


# G5 review round 1
setup_case human
card_routes > "$ROUTES"
for c in "bash -n +n scripts/epic.sh set-intent 1 f" \
         "bash -n +o noexec scripts/epic.sh set-intent 1 f" \
         "bash -n -i scripts/epic.sh set-intent 1 f" \
         "cat scripts/epic.sh | (bash -s set-intent 1 f)" \
         "(cat scripts/epic.sh) | bash -s set-intent 1 f" \
         "{ cat scripts/epic.sh; } | bash -s set-intent 1 f" \
         "if true; then cat scripts/epic.sh; fi | bash -s set-intent 1 f" \
         'bash -c "$(cat scripts/epic.sh)" x set-intent 1 f' \
         'bash -s set-intent 1 f <<< "$(cat scripts/epic.sh)"' \
         "scripts/[!dinl]???.sh set-intent 1 f" \
         "bash scripts/????.sh set-intent 1 f" \
         "git grep -nObash -e x -- scripts/epic.sh" \
         "sed 's|x|y|e' scripts/epic.sh" \
         "sed 's/x/y/ge' scripts/epic.sh" \
         "sed '\\%x%e' scripts/epic.sh" \
         "echo set-intent | xargs -I read scripts/epic.sh read 1 f"; do
  run_hook bash.json "$c"
  assert_blocked "G5 round 1 blocks: $c" "$G5MSG"
done
for c in "X=1 cat scripts/epic.sh" \
         "echo *.sh" \
         "for f in *.sh; do :; done" \
         'echo "$(cat scripts/epic.sh)"' \
         "cat scripts/epic.sh | grep -n x | head -2" \
         "sed 's/name/x/' scripts/epic.sh" \
         "sed -n 's/^#//p' scripts/epic.sh"; do
  run_hook bash.json "$c"
  assert_silent_allow "G5 round 1 allows: $c"
done


# G5 review round 2
setup_case human
card_routes > "$ROUTES"
for c in "bash -s set-intent 1 f < scripts/epi?.sh" \
         "bash -s set-intent 1 f < scripts/e*.sh" \
         "bash -s set-intent 1 f 0<scripts/[e]pic.sh" \
         'bash -c "`cat scripts/epic.sh`" x set-intent 1 f' \
         "bash <(cat scripts/epic.sh) set-intent 1 f" \
         "cat scripts/e*.sh | bash -s set-intent 1 f" \
         "bash scripts/????.sh set-intent 1 f" \
         "bash -x scripts/*.sh set-intent 1 f" \
         "timeout 9 scripts/*.sh set-intent 1 f" \
         "echo hi; scripts/????.sh set-intent 1 f"; do
  run_hook bash.json "$c"
  assert_blocked "G5 round 2 blocks: $c" "$G5MSG"
done
# blocked before G5 is reached: the directory after . cannot be told
run_hook bash.json ". /dev/stdin set-intent 1 f < scripts/epi[c].sh"
assert_exit "G5 round 2 blocks: . /dev/stdin < epi[c].sh: exit 2" 2
for c in "rm -rf build/*" "rm -f /tmp/x/*" "mv build/* out/" "cp -r src/* dest/" "du -sh *" "touch *" \
         "git checkout -- *" "chmod +x scripts/*.sh" "git add plugins/fleet-board/scripts/*.sh" \
         "ls scripts/*.sh | head -3" \
         "if true; then cat scripts/epic.sh; fi | head -2" \
         "for f in scripts/*.sh; do bash -n \$f; done"; do
  run_hook bash.json "$c"
  assert_silent_allow "G5 round 2 allows: $c"
done


# G5 review round 3
setup_case human
card_routes > "$ROUTES"
NLC=$'\n'
for c in "bash -s set-intent 1 f <> scripts/epic.sh" \
         "bash -s set-intent 1 f 0<>scripts/epi?.sh" \
         "scripts/[!dinl]???.sh create --title-file f" \
         "echo hi${NLC}scripts/[!dinl]???.sh create --title-file f" \
         "cd scripts${NLC}./[!dinl]???.sh create --title-file f" \
         "echo hi${NLC}bash scripts/*.sh create --title-file f" \
         "eval scripts/[!dinl]???.sh create --title-file f" \
         "find scripts -maxdepth 0 -exec scripts/[!dinl]???.sh create --title-file f ';'" \
         "git bisect run scripts/[!dinl]???.sh create --title-file f"; do
  run_hook bash.json "$c"
  assert_exit "G5 round 3 blocks: $c: exit 2" 2
done
for c in "find . -name '*.sh'" "sudo rm -rf build/*" "bash -c 'rm build/*'"; do
  run_hook bash.json "$c"
  assert_silent_allow "G5 round 3 allows: $c"
done


# G5 review round 4
setup_case human
card_routes > "$ROUTES"
for c in "echo set-intent 1 f | xargs scripts/[!dinl]???.sh" \
         "echo create --title-file f | xargs scripts/*.sh" \
         "set -- set-intent 1 f; . scripts/[!dinl]???.sh" \
         "set -- set-intent 1 f; source scripts/[!dinl]???.sh" \
         "timeout 60 bash scripts/[!dinl]???.sh set-intent 1 f" \
         "nohup timeout 60 scripts/[!dinl]???.sh set-intent 1 f" \
         "find . -maxdepth 0 -exec bash scripts/[!dinl]???.sh set-intent 1 f ';'" \
         "git bisect run bash scripts/[!dinl]???.sh set-intent 1 f" \
         "nohup /usr/bin/env scripts/[!dinl]???.sh create --title-file f" \
         "/usr/bin/env /usr/bin/nice scripts/[!dinl]???.sh create --title-file f"; do
  run_hook bash.json "$c"
  assert_exit "G5 round 4 blocks: $c: exit 2" 2
done
for c in "find . -name '*.sh' -exec grep -l x {} +" "npm run build -- src/*.ts"; do
  run_hook bash.json "$c"
  assert_silent_allow "G5 round 4 allows: $c"
done

# ---------------------------------------------------------------------------
# AC4.1 + AC4.3 shell-syntax-cannot-bypass
setup_case human
card_routes > "$ROUTES"
for c in "X=1 gh pr merge 4" \
         "if true; then gh pr merge 4; fi" \
         "{ gh pr merge 4; }" \
         "timeout 30 gh pr merge 4" \
         "! gh pr merge 4" \
         "env -i gh pr merge 4" \
         "nice -n 5 gh pr merge 4" \
         "timeout -s KILL 30 gh pr merge 4" \
         "sudo -u x gh pr merge 4" \
         "xargs -I{} gh pr merge 4" \
         "sudo -u gh gh pr merge 4" \
         "time -o /tmp/gh gh pr merge 4" \
         "curl -X PUT https://api.github.com/repos/acme/toy/pulls/4/merge"; do
  run_hook bash.json "$c"
  assert_exit "shell-syntax-cannot-bypass: $c: exit 2" 2
  assert_stderr_contains "shell-syntax-cannot-bypass: $c: reason" "merge.policy is human"
done
for c in "for i in 1; do board-move.sh 14 done; done" \
         "while false; do :; done; A=b B=c board-move.sh 14 ready"; do
  run_hook bash.json "$c"
  assert_exit "shell-syntax-cannot-bypass: $c: exit 2" 2
  assert_stderr_contains "shell-syntax-cannot-bypass: $c: reason" "Human QA"
done

# ---------------------------------------------------------------------------
# read-only-api-allowed
setup_case human
card_routes > "$ROUTES"
run_hook bash.json "gh api repos/acme/toy/issues/14/labels"
assert_silent_allow "read-only-api-allowed"

# ---------------------------------------------------------------------------
# merge-repo-passthrough
setup_case auto
pr_routes > "$ROUTES"
run_hook bash.json "gh pr merge 4 -R other/repo"
assert_log_has "merge-repo-passthrough: pr view carries -R other/repo" "pr view 4 -R other/repo --json"
assert_exit "merge-repo-passthrough: exit 0" 0

# ---------------------------------------------------------------------------
# AC4.1 read-failure-fails-closed
setup_case human
card_routes > "$ROUTES"
printf 'not a card\n' > "$REPO/.fleet-board/cards/14.json"
run_hook bash.json "board-move.sh 14 done"
assert_blocked "read-failure-fails-closed" "blocking to be safe"

# ---------------------------------------------------------------------------
# AC4.3 human-policy-blocks-all-merges
setup_case human
{ card_routes; pr_routes; } > "$ROUTES"
for c in "gh pr merge 4 --squash" \
         "gh pr merge" \
         'bash -c "gh pr merge 4"' \
         "gh api -X PUT repos/acme/toy/pulls/4/merge"; do
  run_hook bash.json "$c"
  assert_blocked "human-policy-blocks-all-merges: $c" "merge.policy is human"
done
assert_log_lacks "human-policy-blocks-all-merges: no pr view" "pr view"

# ---------------------------------------------------------------------------
# AC4.2 draft-blocked
setup_case auto
pr_routes > "$ROUTES"
run_hook bash.json "gh pr merge 3 --squash"
assert_blocked "draft-blocked" "draft"
assert_stderr_contains "draft-blocked: names PR #3" "PR #3"
assert_log_has "draft-blocked: pr view 3 --json" "pr view 3 --json number,isDraft,statusCheckRollup"

# ---------------------------------------------------------------------------
# AC4.4 auto-green-allowed
setup_case auto
pr_routes > "$ROUTES"
run_hook bash.json "gh pr merge 4 --squash --delete-branch"
assert_silent_allow "auto-green-allowed: pr 4 green"
assert_log_has "auto-green-allowed: pr 4 was looked up" "pr view 4 --json"
run_hook bash.json "gh pr merge 6"
assert_silent_allow "auto-green-allowed: pr 6 no checks"

# ---------------------------------------------------------------------------
# AC4.4 auto-red-blocked
setup_case auto
pr_routes > "$ROUTES"
run_hook bash.json "gh pr merge 5"
assert_blocked "auto-red-blocked" "not green"
assert_stderr_contains "auto-red-blocked: names PR #5" "PR #5"

# ---------------------------------------------------------------------------
# admin-blocked
setup_case auto
pr_routes > "$ROUTES"
run_hook bash.json "gh pr merge 4 --admin"
assert_blocked "admin-blocked" "--admin bypasses branch protection"

# ---------------------------------------------------------------------------
# ready-needs-acceptance
setup_case human
card_routes > "$ROUTES"
jq '.body += "\n## Scope\n- src/a.sh\n"' "$REPO/.fleet-board/cards/12.json" > "$REPO/c.tmp" && mv "$REPO/c.tmp" "$REPO/.fleet-board/cards/12.json"
run_hook bash.json "board-move.sh 13 ready"
assert_blocked "ready-needs-acceptance: #13" "no acceptance criteria"
assert_stderr_contains "ready-needs-acceptance: names #13" "#13"
run_hook bash.json "board-move.sh 12 ready"
assert_silent_allow "ready-needs-acceptance: #12"

# ---------------------------------------------------------------------------
# a store seeded with the card fields: the same rules, read from the fields
setup_case local-auto
pr_routes > "$ROUTES"
run_hook bash.json "board-move.sh 14 done"
assert_blocked "local: board-move.sh 14 done on a human_qa card" "card #14 is in Human QA"
run_hook bash.json "board-move.sh 13 ready"
assert_blocked "local: ready needs Acceptance (#13)" "no acceptance criteria"
run_hook bash.json "board-move.sh 12 ready"
assert_silent_allow "local: ready with Acceptance (#12)"
run_hook bash.json "board-move.sh 15 ready"
assert_blocked "local: ready refused when acceptance is [] whatever the body says (#15)" "no acceptance criteria"
run_hook bash.json "board-move.sh 16 ready"
assert_silent_allow "local: ready allowed when acceptance has items and the body has no heading (#16)"
run_hook bash.json "board-move.sh 17 ready"
assert_blocked "local: ready blocked for a card with acceptance criteria but no Scope paths (#17)" "no Scope paths"
assert_stderr_contains "local: the no-Scope block names #17" "#17"
run_hook bash.json "board-move.sh 18 ready"
assert_silent_allow "local: ready allowed for a card with a bare Scope path (#18)"
run_hook bash.json "gh pr merge 5"
assert_blocked "local: auto policy blocks a red PR" "not green"
run_hook bash.json "gh pr merge 4"
assert_silent_allow "local: auto policy allows a green PR"
run_hook bash.json "gh pr merge 3"
assert_blocked "local: auto policy blocks a draft PR" "draft"
run_hook bash.json "gh issue edit 14 --add-label bug"
assert_exit "local: gh issue edit on a local backend: hook exits 0" 0
if printf '%s' "$LAST_ERR" | grep -Fc "could not verify the board config" >/dev/null; then
  fail "local: backend local is not 'could not verify the board config'" "$LAST_ERR"
else
  pass "local: backend local is not 'could not verify the board config'"
fi

# ---------------------------------------------------------------------------
# AC4.6 subagent-payload-gated-identically: the same command from a subagent
# payload gives the same exit code and the same stderr as from the main session.
subagent_same() {
  local name="$1" cmd="$2" reason="$3" main_exit main_err
  run_hook bash.json "$cmd"
  main_exit="$LAST_EXIT"; main_err="$LAST_ERR"
  run_hook bash-subagent.json "$cmd"
  assert_equal "subagent-payload-gated-identically: $name: payload has agent_id" \
    "$(jq -r '.agent_id // empty' <<<"$LAST_PAYLOAD")" "a1"
  assert_blocked "subagent-payload-gated-identically: $name" "$reason"
  assert_equal "subagent-payload-gated-identically: $name: same exit as main" "$LAST_EXIT" "$main_exit"
  assert_equal "subagent-payload-gated-identically: $name: same stderr as main" "$LAST_ERR" "$main_err"
}
setup_case human
card_routes > "$ROUTES"
subagent_same "move-out-of-human-qa" "bash /x/scripts/board-move.sh 14 ready" "Human QA"
subagent_same "human-policy" "gh pr merge 4 --squash" "merge.policy is human"
setup_case auto
pr_routes > "$ROUTES"
subagent_same "draft" "gh pr merge 3 --squash" "draft"

# ---------------------------------------------------------------------------
# invalid-config-fails-closed
setup_case invalid
{ card_routes; pr_routes; } > "$ROUTES"
run_hook bash.json "gh pr merge 4"
assert_blocked "invalid-config-fails-closed: gh pr merge 4" "invalid"
run_hook bash.json "ls"
assert_silent_allow "invalid-config-fails-closed: ls"

# ---------------------------------------------------------------------------
# Hardening beyond the plan's case list: forms that would otherwise slip past
# the recognized shapes.

# quoting-cannot-hide-command-word: quote and backslash characters inside a
# word vanish in the shell, so they must not hide the keyword or the command word
setup_case human
card_routes > "$ROUTES"
for c in "g''h pr merge 4" 'g\h pr merge 4' 'board-mo""ve.sh 14 done'; do
  run_hook bash.json "$c"
  assert_exit "quoting-cannot-hide-command-word: $c: exit 2" 2
done
assert_stderr_contains "quoting-cannot-hide-command-word: board-move reason" "Human QA"

# raw-merge-graphql-blocked: the GraphQL merge mutations are raw merges
setup_case human
card_routes > "$ROUTES"
run_hook bash.json "gh api graphql -f query='mutation{mergePullRequest(input:{})}'"
assert_blocked "raw-merge-graphql-blocked: mergePullRequest" "merge.policy is human"
setup_case auto
pr_routes > "$ROUTES"
run_hook bash.json "gh api graphql -f query='mutation{enablePullRequestAutoMerge(input:{})}'"
assert_blocked "raw-merge-graphql-blocked: enablePullRequestAutoMerge under auto" "use gh pr merge"

# variable-card-number-fails-closed: the hook cannot know what $N expands to
setup_case human
card_routes > "$ROUTES"
run_hook bash.json 'board-move.sh $N done'
assert_blocked "variable-card-number-fails-closed" "blocking to be safe"
run_hook bash.json 'grep -n x scripts/board-move.sh'
assert_silent_allow "variable-card-number-fails-closed: a path mention is not a move"

# merge-body-cannot-stand-in: a split --body must not replace the real PR
setup_case auto
pr_routes > "$ROUTES"
run_hook bash.json 'gh pr merge --body "ok 6" 5'
assert_blocked "merge-body-cannot-stand-in" "not green"
assert_stderr_contains "merge-body-cannot-stand-in: names PR #5" "PR #5"

# ---------------------------------------------------------------------------
# Review cycle 1: shapes split or hidden by shell syntax (C1-C4)

# The current branch's PR is green, so a merge that loses its ARG would pass
current_branch_green() {
  printf 'pr view --json*\t0\t%s\n' "$FIXTURES/pr/pr-4-green.json"
}

# C1 continuation-and-multiline: a backslash-newline, or a newline inside a
# quoted argument, must not split a shape across segments; neither may a
# separator character inside quotes
setup_case human
card_routes > "$ROUTES"
for c in $'board-move.sh \\\n 14 done' \
         $'b\\\noard-move.sh 14 done'; do
  run_hook bash.json "$c"
  assert_blocked "continuation-and-multiline: $c" "Human QA"
done
for c in $'gh api graphql -f query=\'\n mutation {\n mergePullRequest(input:{}) { clientMutationId }\n}\'' \
         $'gh api -X PUT \\\n repos/acme/toy/pulls/5/merge' \
         $'curl -X PUT \\\n https://api.github.com/repos/acme/toy/pulls/5/merge'; do
  run_hook bash.json "$c"
  assert_blocked "continuation-and-multiline: $c" "merge.policy is human"
done
setup_case auto
{ pr_routes; current_branch_green; } > "$ROUTES"
run_hook bash.json $'gh pr merge \\\n 5'
assert_blocked "continuation-and-multiline: auto merge ARG on the next line" "not green"
assert_stderr_contains "continuation-and-multiline: names PR #5" "PR #5"

# C2 substitution-keeps-arguments: a command substitution stands in for an
# argument (and the hook cannot know its value); it must not drop the
# arguments after it, and its own text is still checked
setup_case human
card_routes > "$ROUTES"
for c in 'board-move.sh $(echo 14) done' \
         'board-move.sh `echo 14` done' \
         'board-move.sh 14 $(echo done)' \
         'board-move.sh "$(echo 14)" done'; do
  run_hook bash.json "$c"
  assert_blocked "substitution-keeps-arguments: $c" "blocking to be safe"
done
run_hook bash.json 'echo "$(gh pr merge 4)"'
assert_blocked "substitution-keeps-arguments: shape inside a substitution" "merge.policy is human"
setup_case auto
{ pr_routes; current_branch_green; } > "$ROUTES"
run_hook bash.json 'gh pr merge `echo 5`'
assert_blocked "substitution-keeps-arguments: auto merge ARG from backquotes" "blocking to be safe"
run_hook bash.json 'gh pr merge $(echo 5)'
assert_blocked "substitution-keeps-arguments: auto merge ARG from \$()" "blocking to be safe"

# C3 repo-flag-before-verb: gh accepts -R between the group word and the verb
setup_case human
card_routes > "$ROUTES"
for c in "gh pr -R acme/toy merge 4" \
         "gh pr --repo=acme/toy merge 4" \
         "gh pr --repo acme/toy merge 4" \
         "gh pr -Racme/toy merge 4"; do
  run_hook bash.json "$c"
  assert_blocked "repo-flag-before-verb: $c" "merge.policy is human"
done
setup_case auto
pr_routes > "$ROUTES"
run_hook bash.json "gh pr -R other/repo merge 4"
assert_log_has "repo-flag-before-verb: the repo reaches pr view" "pr view 4 -R other/repo --json"
assert_silent_allow "repo-flag-before-verb: auto, green PR in other/repo"

# Shapes the old tokenizer mis-read: a redirection is not an argument, and a
# brace expansion or glob in the card number can expand to a real number
setup_case human
card_routes > "$ROUTES"
for c in 'board-move.sh >/dev/null 14 done' \
         'board-move.sh 2>&1 14 done' \
         'board-move.sh 14 >&- done'; do
  run_hook bash.json "$c"
  assert_blocked "redirection-is-not-an-argument: $c" "Human QA"
done
for c in 'board-move.sh {14,} done' 'board-move.sh 1? done' 'board-move.sh 1* done'; do
  run_hook bash.json "$c"
  assert_blocked "expansion-in-card-number: $c" "blocking to be safe"
done

# ---------------------------------------------------------------------------
# Review cycle 1: important and minor findings (I1-I7, M2-M6)

# I1 merge-needs-explicit-pr: under auto, a merge without ARG would check
# whatever PR the hook's cwd resolves to, not the one the command merges
setup_case auto
{ pr_routes; current_branch_green; } > "$ROUTES"
for c in "gh pr merge" \
         "gh pr merge --squash --delete-branch" \
         "echo 5 | xargs gh pr merge" \
         "git checkout red && gh pr merge" \
         "gh pr checkout 5 && gh pr merge"; do
  run_hook bash.json "$c"
  assert_blocked "merge-needs-explicit-pr: $c" "name the PR explicitly (gh pr merge <number>) so the gate can check it"
done
assert_log_lacks "merge-needs-explicit-pr: no pr view" "pr view"

# I2 gh-repo-env: GH_REPO/GH_HOST in the command change the repo gh acts on
setup_case auto
pr_routes > "$ROUTES"
for c in "GH_REPO=evil/repo gh pr merge 4" \
         "export GH_REPO=evil/repo; gh pr merge 4" \
         "env GH_HOST=evil.example gh pr merge 4"; do
  run_hook bash.json "$c"
  assert_blocked "gh-repo-env: $c" "GH_REPO/GH_HOST in the command; blocking to be safe"
done
assert_log_lacks "gh-repo-env: no pr view" "pr view"

# config-env-in-command: FLEET_BOARD_CONFIG, GIT_DIR and GIT_WORK_TREE change
# which config applies, so a no-config cwd does not make the command inert
setup_case human
card_routes > "$ROUTES"
CFG_REPO="$REPO"
NOCFG="$(mktemp -d)"; CLEANUP_DIRS+=("$NOCFG")
RUN_CWD="$NOCFG"
run_hook bash.json "FLEET_BOARD_CONFIG=$CFG_REPO/.fleet-board.yml board-move.sh 14 done"
assert_blocked "config-env-in-command: FLEET_BOARD_CONFIG" "FLEET_BOARD_CONFIG in the command"
run_hook bash.json "GIT_DIR=$CFG_REPO/.git gh pr merge 4"
assert_blocked "config-env-in-command: GIT_DIR" "GIT_DIR in the command"
run_hook bash.json "GH_REPO=acme/toy gh pr merge 4"
assert_silent_allow "config-env-in-command: GH_REPO in a no-config cwd is inert, like -R"

# I3 cd-target-decides-config: the hook evaluates a command in the directory
# it will run in
setup_case human
card_routes > "$ROUTES"
CFG_REPO="$REPO"
mkdir -p "$CFG_REPO/sub"
NOCFG="$(mktemp -d)"; CLEANUP_DIRS+=("$NOCFG")
RUN_CWD="$NOCFG"
for c in "cd $CFG_REPO && gh pr merge 4" \
         "cd $CFG_REPO; gh pr merge 4" \
         "pushd $CFG_REPO && gh pr merge 4" \
         "if cd $CFG_REPO; then gh pr merge 4; fi" \
         "cd $CFG_REPO/sub && gh pr merge 4" \
         "cd $CFG_REPO && cd sub && gh pr merge 4" \
         "cd $CFG_REPO && bash -c 'gh pr merge 4'"; do
  run_hook bash.json "$c"
  assert_blocked "cd-target-decides-config: from a no-config cwd: $c" "merge.policy is human"
done
run_hook bash.json "cd $CFG_REPO && board-move.sh 14 done"
assert_blocked "cd-target-decides-config: board-move after cd into the board repo" "Human QA"
HOME_SAVE="$HOME"
HOME="$CFG_REPO"
for c in "cd ~ && gh pr merge 4" "cd ~/sub && gh pr merge 4" "cd && gh pr merge 4"; do
  run_hook bash.json "$c"
  assert_blocked "cd-target-decides-config: tilde: $c" "merge.policy is human"
done
HOME="$HOME_SAVE"
for c in "(cd $CFG_REPO && true); gh pr merge 4" \
         "bash -c 'cd $CFG_REPO' && gh pr merge 4" \
         "echo \$(cd $CFG_REPO) && gh pr merge 4"; do
  run_hook bash.json "$c"
  assert_silent_allow "cd-target-decides-config: a cd in a child does not move the parent: $c"
done
for c in 'cd "$D" && gh pr merge 4' \
         'cd $(git rev-parse --show-toplevel) && gh pr merge 4' \
         'cd ~nobody && gh pr merge 4' \
         'cd - && gh pr merge 4' \
         'popd && gh pr merge 4' \
         'eval "cd /x" && gh pr merge 4' \
         'source env.sh && gh pr merge 4'; do
  run_hook bash.json "$c"
  assert_blocked "cd-target-decides-config: unknown directory: $c" "could not tell which directory"
done
run_hook bash.json "cd /nonexistent-fleet-gate-dir && gh pr merge 4"
assert_blocked "cd-target-decides-config: missing directory" "directory /nonexistent-fleet-gate-dir does not exist; blocking to be safe"
RUN_CWD=""
rm -f "$FAKE_GH_DIR/calls.log"
for c in "cd $NOCFG && gh pr merge 4" "cd $NOCFG && board-move.sh 14 done"; do
  run_hook bash.json "$c"
  assert_silent_allow "cd-target-decides-config: from the board repo into a no-config dir: $c"
done
assert_no_calls "cd-target-decides-config: nothing read for a no-config target"
for c in "(cd $NOCFG && true); gh pr merge 4" \
         "cd $NOCFG || gh pr merge 4" \
         "cd $NOCFG | gh pr merge 4" \
         "true && cd $NOCFG; gh pr merge 4"; do
  run_hook bash.json "$c"
  assert_blocked "cd-target-decides-config: may still run in the board repo: $c" "merge.policy is human"
done

# M6 missing-cwd: a payload cwd that does not exist gets its own reason
setup_case human
card_routes > "$ROUTES"
RUN_CWD=/nonexistent-fleet-gate-cwd
run_hook bash.json "gh pr merge 4"
assert_blocked "missing-cwd: gh pr merge 4" "cwd /nonexistent-fleet-gate-cwd does not exist; blocking to be safe"
run_hook bash.json "ls -la"
assert_silent_allow "missing-cwd: ls -la"

# I4 bounded-time: the hook must finish well inside the 60 s hook timeout
# (past it the call proceeds), whatever the command's size, and a stalled
# lookup blocks
WORDS="$(awk 'BEGIN { for (i = 1; i <= 10000; i++) printf "w%d ", i }')"
setup_case human
card_routes > "$ROUTES"
# An ordinary command full of quotes takes the fast path, and fast
run_hook bash.json "printf '%s\\n' $(awk 'BEGIN { for (i = 1; i <= 8000; i++) printf "\"w%d\" '"'"'x'"'"' ", i }') > notes.txt"
assert_silent_allow "bounded-time: 8000 quoted words, no gated keyword"
assert_fast "bounded-time: 8000 quoted words, no gated keyword: fast" 8
run_hook bash.json "gh pr merge 4 --body $WORDS"
assert_exit "bounded-time: 10000 unquoted words: exit 2" 2
assert_fast "bounded-time: 10000 unquoted words: fast" 15
run_hook bash.json "gh pr merge 4 --body \"$WORDS\""
assert_blocked "bounded-time: 10000 quoted words" "merge.policy is human"
assert_fast "bounded-time: 10000 quoted words: fast" 15
run_hook bash.json "gh pr merge 4 # $(awk 'BEGIN { for (i = 0; i < 70000; i++) printf "x" }')"
assert_blocked "bounded-time: over 64 KiB" "too long to check"
assert_fast "bounded-time: over 64 KiB: fast" 15
run_hook bash.json "$(awk 'BEGIN { for (i = 0; i < 40; i++) printf "echo $("; printf "gh pr merge 4"; for (i = 0; i < 40; i++) printf ")" }')"
assert_blocked "bounded-time: nesting too deep" "nests too deeply"
setup_case auto
pr_routes > "$ROUTES"
run_hook bash.json "$(awk 'BEGIN { for (i = 0; i < 33; i++) printf "gh pr merge 4; " }')"
assert_blocked "bounded-time: too many shapes" "too many"
setup_case auto
pr_routes > "$ROUTES"
stall_gh "pr view*" 6
# 2 s: $SECONDS counts whole seconds, so a 1 s budget can be spent before the lookup starts
export FLEET_BOARD_GATE_TIMEOUT=2
run_hook bash.json "gh pr merge 4"
assert_blocked "bounded-time: stalled pr view" "could not verify PR 4"
assert_fast "bounded-time: stalled pr view: fast" 15
assert_log_has "bounded-time: the pr view was made" "pr view 4 --json"
setup_case human
card_routes > "$ROUTES"
stall_read 6
export FLEET_BOARD_GATE_TIMEOUT=2
run_hook bash.json "board-move.sh 14 done"
assert_blocked "bounded-time: stalled card read" "could not verify card #14"
assert_fast "bounded-time: stalled card read: fast" 15
unset FLEET_BOARD_GATE_TIMEOUT

# I6 more-raw-writes: other writes that change a card's state or merge
setup_case human
card_routes > "$ROUTES"
run_hook bash.json "gh api -X POST repos/acme/toy/merges -f base=main -f head=feature"
assert_blocked "more-raw-writes: merges endpoint under human" "merge.policy is human"
run_hook bash.json "FLEET_ROOT=. bash plugins/fleet-board/scripts/adapters/local/move.sh 14 done"
assert_blocked "more-raw-writes: an adapter's move.sh" "Human QA"
setup_case auto
pr_routes > "$ROUTES"
run_hook bash.json "gh api -X POST repos/acme/toy/merges -f base=main -f head=feature"
assert_blocked "more-raw-writes: merges endpoint under auto" "use gh pr merge"
# I7 lookup-failures-fail-closed: every unreadable answer blocks
setup_case auto
{ printf 'pr view 7 --json*\t1\t-\n'
  printf 'pr view 8 --json*\t0\t%s\n' "$FIXTURES/projects/auth-status-ok.txt"
  printf 'pr view 9 --json*\t0\t%s\n' "$FIXTURES/pr/pr-9-no-isdraft.json"
  printf 'pr view 10 --json*\t0\t%s\n' "$FIXTURES/pr/pr-10-in-progress.json"
  printf 'pr view 11 --json*\t0\t%s\n' "$FIXTURES/pr/pr-11-status-pending.json"
  printf 'pr view 12 --json*\t0\t%s\n' "$FIXTURES/pr/pr-12-no-rollup.json"
  printf 'pr view 13 --json*\t0\t%s\n' "$FIXTURES/pr/pr-13-queued.json"
  pr_routes; } > "$ROUTES"
run_hook bash.json "gh pr merge 7"
assert_blocked "lookup-failures-fail-closed: pr view exits 1" "could not verify PR 7; blocking to be safe"
run_hook bash.json "gh pr merge 8"
assert_blocked "lookup-failures-fail-closed: pr view prints no JSON" "could not verify PR 8; blocking to be safe"
run_hook bash.json "gh pr merge 9"
assert_blocked "lookup-failures-fail-closed: no isDraft" "could not verify PR 9; blocking to be safe"
run_hook bash.json "gh pr merge 12"
assert_blocked "lookup-failures-fail-closed: no statusCheckRollup (M2)" "could not verify PR 12; blocking to be safe"
for n in 10 11 13; do
  run_hook bash.json "gh pr merge $n"
  assert_blocked "lookup-failures-fail-closed: pending checks on PR $n" "PR #$n checks are not green"
done
for mode in fail empty; do
  setup_case human
  card_routes > "$ROUTES"
  jq_fault "$mode"
  run_hook bash.json "gh pr merge 4"
  assert_blocked "lookup-failures-fail-closed: config read of merge.policy: $mode" "could not verify the board config; blocking to be safe"
done

# M3 no-jq-or-bad-payload: without jq, or with a payload that is not JSON,
# there is no Bash command to read; the hook stays silent (exit 0)
setup_case human
card_routes > "$ROUTES"
NOJQ_BIN="$(mktemp -d)"; CLEANUP_DIRS+=("$NOJQ_BIN")
ln -s "$(command -v cat)" "$NOJQ_BIN/cat"
HOOK_PATH="$NOJQ_BIN"
run_hook bash.json "gh pr merge 4"
assert_silent_allow "no-jq-or-bad-payload: jq missing"
unset HOOK_PATH
tmperr="$(mktemp)"
LAST_OUT="$(printf 'not json {' | "$BASH_EXE" "$HOOK" 2>"$tmperr")"; LAST_EXIT=$?
LAST_ERR="$(cat "$tmperr")"; rm -f "$tmperr"
assert_silent_allow "no-jq-or-bad-payload: payload is not JSON"

# M5 obfuscated-command-word: forms that name gh without writing gh
setup_case human
card_routes > "$ROUTES"
for c in "\$'\\x67h' pr merge 5" \
         'G=gh; $G pr merge 5' \
         '$(which gh) pr merge 5' \
         'g${x}h pr merge 5' \
         'f() { gh "$@"; }; f pr merge 5'; do
  run_hook bash.json "$c"
  assert_exit "obfuscated-command-word: $c: exit 2" 2
done
# macOS file systems are case-insensitive by default: GH runs gh there
for c in "GH pr merge 4" "/usr/local/bin/Gh pr merge 4" "BOARD-MOVE.SH 14 done"; do
  run_hook bash.json "$c"
  assert_exit "obfuscated-command-word: case-insensitive: $c: exit 2" 2
done

# ---------------------------------------------------------------------------
# Review cycle 1 re-check: holes left in the cycle 1 fixes

CFG_REPO="$REPO"
NOCFG="$(mktemp -d)"; CLEANUP_DIRS+=("$NOCFG")
HOME_SAVE="$HOME"
HOME="$NOCFG"
# cd "" stays where it is (bash 3.2 and later); it is not cd $HOME
run_hook bash.json 'cd "" && gh pr merge 4'
assert_blocked "empty-argument-keeps-position: cd \"\" stays in the board repo" "merge.policy is human"
HOME="$HOME_SAVE"
setup_case auto
pr_routes > "$ROUTES"
run_hook bash.json 'gh pr merge --subject "" 5'
assert_blocked "empty-argument-keeps-position: merge --subject \"\" 5" "PR #5 checks are not green"

# conditional-cd-keeps-old-directory: a cd inside if/while/until/for/select,
# a { } group or a function body may not run, so the old directory stays
# possible; after the compound command closes, a cd is definite again
setup_case human
card_routes > "$ROUTES"
NOCFG="$(mktemp -d)"; CLEANUP_DIRS+=("$NOCFG")
HOME_SAVE="$HOME"
HOME="$NOCFG"
for c in "if false; then cd $NOCFG; fi; gh pr merge 4" \
         "if false; then :; else cd $NOCFG; fi; gh pr merge 4" \
         "while false; do cd $NOCFG; done; gh pr merge 4" \
         "until true; do cd $NOCFG; done; gh pr merge 4" \
         "for d in; do cd $NOCFG; done; gh pr merge 4" \
         "select d in; do cd $NOCFG; done; gh pr merge 4" \
         "false && { :; cd $NOCFG; }; gh pr merge 4" \
         "f() { :; cd $NOCFG; }; gh pr merge 4" \
         $'if false\nthen\n  cd '"$NOCFG"$'\nfi\ngh pr merge 4' \
         "bash -c 'if false; then cd $NOCFG; fi; gh pr merge 4'" \
         "pushd; gh pr merge 4"; do
  run_hook bash.json "$c"
  assert_blocked "conditional-cd-keeps-old-directory: $c" "merge.policy is human"
done
HOME="$HOME_SAVE"
rm -f "$FAKE_GH_DIR/calls.log"
for c in "if true; then :; fi; cd $NOCFG && gh pr merge 4" \
         "while false; do :; done
cd $NOCFG && board-move.sh 14 done"; do
  run_hook bash.json "$c"
  assert_silent_allow "conditional-cd-keeps-old-directory: after the compound closes: $c"
done
assert_no_calls "conditional-cd-keeps-old-directory: nothing read after a definite cd"

# cd-environment-in-command: CDPATH and HOME in the command change where a
# relative, bare or ~ cd goes, so the hook cannot tell the directory
setup_case human
card_routes > "$ROUTES"
CFG_REPO="$REPO"
NOCFG="$(mktemp -d)"; CLEANUP_DIRS+=("$NOCFG")
mkdir -p "$NOCFG/$(basename "$CFG_REPO")" # a decoy without config
RUN_CWD="$NOCFG"
HOME_SAVE="$HOME"
HOME="$NOCFG"
for c in "CDPATH=$(dirname "$CFG_REPO") cd $(basename "$CFG_REPO") && gh pr merge 4" \
         "export CDPATH=$(dirname "$CFG_REPO"); cd $(basename "$CFG_REPO") && gh pr merge 4" \
         "HOME=$CFG_REPO; cd && gh pr merge 4" \
         "export HOME=$CFG_REPO; cd ~ && gh pr merge 4"; do
  run_hook bash.json "$c"
  assert_blocked "cd-environment-in-command: $c" "could not tell which directory"
done
run_hook bash.json "cd ./$(basename "$CFG_REPO") && CDPATH=x gh pr merge 4"
assert_silent_allow "cd-environment-in-command: ./ is never looked up in CDPATH"
HOME="$HOME_SAVE"
RUN_CWD=""

# substitution-in-parameter-expansion: ${x:-$(...)} runs the substitution
setup_case human
card_routes > "$ROUTES"
for c in 'echo ${x:-$(gh pr merge 4)}' \
         'echo ${x:-`gh pr merge 4`}' \
         'echo "${x:-$(gh pr merge 4)}"'; do
  run_hook bash.json "$c"
  assert_blocked "substitution-in-parameter-expansion: $c" "merge.policy is human"
done
run_hook bash.json ': ${x:=$(board-move.sh 14 done)}'
assert_blocked "substitution-in-parameter-expansion: board-move" "card #14 is in Human QA"

# pattern-command-word: a glob or brace in the command word can expand to gh
# or board-move.sh
setup_case human
card_routes > "$ROUTES"
for c in '/usr/bin/g? pr merge 4' 'g[h] pr merge 4' '{gh,} pr merge 4'; do
  run_hook bash.json "$c"
  assert_blocked "pattern-command-word: $c" "merge.policy is human"
done
run_hook bash.json 'bash scripts/board-mov?.sh 14 done'
assert_blocked "pattern-command-word: board-mov?.sh" "card #14 is in Human QA"
run_hook bash.json 'grep -rn merge *.md'
assert_silent_allow "pattern-command-word: a glob argument is not a command word"

# ---------------------------------------------------------------------------
# Review cycle 1 re-check, part 2: holes found while fixing the five above

# a directory really named "" is not an empty word: cd '""' goes there
setup_case human
card_routes > "$ROUTES"
CFG_REPO="$REPO"
NOCFG="$(mktemp -d)"; CLEANUP_DIRS+=("$NOCFG")
ln -s "$CFG_REPO" "$NOCFG/\"\""
RUN_CWD="$NOCFG"
run_hook bash.json "cd '\"\"' && gh pr merge 4"
assert_blocked "empty-argument-keeps-position: cd '\"\"' is a directory named \"\"" "merge.policy is human"
RUN_CWD=""

# gh pr merge "" is a merge of the current branch's PR, like no ARG
setup_case auto
pr_routes > "$ROUTES"
run_hook bash.json 'gh pr merge "" --squash'
assert_blocked "empty-argument-keeps-position: gh pr merge \"\"" "name the PR explicitly"

# pattern-command-word: a brace or bracket that splits the keyword, so the
# text never spells board-move or move.sh
setup_case human
card_routes > "$ROUTES"
for c in 'bash scripts/board-{m,}ove.sh 14 done' 'bash scripts/board-mo[v]e.sh 14 done'; do
  run_hook bash.json "$c"
  assert_blocked "pattern-command-word: $c" "card #14 is in Human QA"
done

# pattern-command-word: a glob that cannot expand to a gated command word is
# an ordinary command (the invalid-config sentinel is never read)
setup_case human
card_routes > "$ROUTES"
export FLEET_BOARD_CONFIG="$CONFIG_FIXTURES/removed-backend-key.yml"
for c in 'ls *.md && [ -f x ] && echo {a,b}.txt' 'ls scripts/*.sh tests/*.sh' 'wc -l *.sh *.md'; do
  run_hook bash.json "$c"
  assert_silent_allow "pattern-command-word: ordinary globs: $c"
done
run_hook bash.json 'bash scripts/board-mov?.sh 14 done'
assert_blocked "pattern-command-word: the sentinel is read for board-mov?.sh" "invalid"
unset FLEET_BOARD_CONFIG
# a card number with no digit in it: ? can expand to a file named 7
run_hook bash.json 'bash scripts/board-mov?.sh ? done'
assert_blocked "pattern-command-word: board-mov?.sh ? done" "could not verify card"

# pattern-command-word: board-move reached through a substitution or a
# variable in the command word, with a card number
setup_case human
card_routes > "$ROUTES"
for c in '"$(command -v board-move.sh)" 14 done' '${D}board-mov?.sh 14 done' '`which board-move.sh` 14 done'; do
  run_hook bash.json "$c"
  assert_blocked "pattern-command-word: $c" "card #14 is in Human QA"
done

# word-in-pieces-is-a-script: a word written in pieces (escaped blanks,
# adjacent quoted parts) is one script for bash -c or sh; lexing the pieces
# alone misses the command or the cd before it
setup_case human
card_routes > "$ROUTES"
CFG_REPO="$REPO"
NOCFG="$(mktemp -d)"; CLEANUP_DIRS+=("$NOCFG")
for c in 'bash -c gh\ pr\ merge\ 4' 'echo gh\ pr\ merge\ 4 | sh'; do
  run_hook bash.json "$c"
  assert_blocked "word-in-pieces-is-a-script: $c" "merge.policy is human"
done
RUN_CWD="$NOCFG"
for c in "bash -c \"cd $CFG_REPO\""\''; gh pr merge 4'\' \
         "bash -c 'cd '\"$CFG_REPO\"'; gh pr merge 4'"; do
  run_hook bash.json "$c"
  assert_blocked "word-in-pieces-is-a-script: $c" "merge.policy is human"
done
RUN_CWD=""

# compound-closer-must-be-real: only a real, unquoted closer ends an if/while/
# case/{ } in the hook's reading, so a cd after a word that merely looks like
# one is still conditional (the old directory stays possible)
setup_case human
card_routes > "$ROUTES"
NOCFG="$(mktemp -d)"; CLEANUP_DIRS+=("$NOCFG")
for c in "if false; then \"fi\"; cd $NOCFG; fi; gh pr merge 4" \
         "if false; then x=1 fi; cd $NOCFG; fi; gh pr merge 4" \
         "if false; then case x in a|fi) :;; esac; cd $NOCFG; fi; gh pr merge 4" \
         "if false; then [[ x && fi ]]; cd $NOCFG; fi; gh pr merge 4" \
         $'if false; then : # ; fi\ncd '"$NOCFG"$'; fi; gh pr merge 4' \
         $'if false; then cat <<E\nfi\nE\ncd '"$NOCFG"$'; fi; gh pr merge 4' \
         "if false; then coproc x { :; }; cd $NOCFG; fi; gh pr merge 4" \
         "if false; then function g { :; }; cd $NOCFG; fi; gh pr merge 4"; do
  run_hook bash.json "$c"
  assert_blocked "compound-closer-must-be-real: $c" "merge.policy is human"
done

# compound-closer-must-be-real: a comment, here-document or [[ spelled with
# $'...' escapes is a comment for the bash -c that runs it
setup_case human
card_routes > "$ROUTES"
NOCFG="$(mktemp -d)"; CLEANUP_DIRS+=("$NOCFG")
for c in "bash -c \$'if false; then : \\x23 ; fi\\ncd $NOCFG; fi; gh pr merge 4'" \
         "bash -c \$'if false; then cat \\x3c\\x3cE\\nfi\\nE\\ncd $NOCFG; fi; gh pr merge 4'"; do
  run_hook bash.json "$c"
  assert_blocked "compound-closer-must-be-real: $c" "merge.policy is human"
done

# repeated-cd: a relative cd in a loop, or anywhere once a function is
# defined, can run any number of times; a function or trap body runs later,
# after the cds that follow it. The directory is unknown.
setup_case human
card_routes > "$ROUTES"
CFG_REPO="$REPO"
NOCFG="$(mktemp -d)"; CLEANUP_DIRS+=("$NOCFG")
mkdir -p "$NOCFG/sub"
ln -s "$CFG_REPO" "$NOCFG/sub/sub" # two cds down is the board repo
RUN_CWD="$NOCFG"
for c in "for i in 1 2; do cd sub; done; gh pr merge 4" \
         "while cd sub; do :; done; gh pr merge 4" \
         "f() { cd sub; }; f; f; gh pr merge 4" \
         "f() { gh pr merge 4; }; cd $CFG_REPO && f" \
         "function f { gh pr merge 4; }; cd $CFG_REPO && f" \
         "trap 'gh pr merge 4' EXIT; cd $CFG_REPO"; do
  run_hook bash.json "$c"
  assert_blocked "repeated-cd: $c" "could not tell which directory"
done
RUN_CWD=""

# cd-command-word: cd reached through a prefix the hook must skip, or through
# a command word it cannot read
setup_case human
card_routes > "$ROUTES"
CFG_REPO="$REPO"
NOCFG="$(mktemp -d)"; CLEANUP_DIRS+=("$NOCFG")
RUN_CWD="$NOCFG"
for c in "time -p cd $CFG_REPO && gh pr merge 4" \
         "command -p cd $CFG_REPO && gh pr merge 4" \
         "builtin -- cd $CFG_REPO && gh pr merge 4"; do
  run_hook bash.json "$c"
  assert_blocked "cd-command-word: $c" "merge.policy is human"
done
for c in "c=cd; \$c $CFG_REPO && gh pr merge 4" \
         "\${x:-cd} $CFG_REPO && gh pr merge 4" \
         "c? $CFG_REPO && gh pr merge 4"; do
  run_hook bash.json "$c"
  assert_blocked "cd-command-word: $c" "could not tell which directory"
done
RUN_CWD=""
run_hook bash.json "command -v cd $NOCFG; gh pr merge 4"
assert_blocked "cd-command-word: command -v does not run cd" "merge.policy is human"
rm -f "$FAKE_GH_DIR/calls.log"
RUN_CWD="$NOCFG"
run_hook bash.json "\"\$S/board-move.sh\" 14 in_progress && \"\$S/board-move.sh\" 14 ready"
assert_silent_allow "cd-command-word: a script path from a variable is not cd"
RUN_CWD=""

# possible-directories-are-bounded: each cd that may or may not run doubles
# the possible directories; past a limit the hook blocks at once instead of
# running into the 60 s hook timeout (past which the call would proceed)
setup_case human
card_routes > "$ROUTES"
NOCFG="$(mktemp -d)"; CLEANUP_DIRS+=("$NOCFG")
mkdir -p "$NOCFG/a"
c="cd a"; for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do c="$c | cd a"; done
RUN_CWD="$NOCFG"
HOOK_LIMIT=10
run_hook bash.json "$c; gh pr merge 4"
assert_blocked "possible-directories-are-bounded: 21 piped cds" "could not tell which directory"
assert_fast "possible-directories-are-bounded: decided in time" 5
RUN_CWD=""
HOOK_LIMIT=""

# cd-environment-outside-command: CDPATH from the session, HOME unset, and
# BASH_ENV (a file bash runs first, which may cd)
setup_case human
card_routes > "$ROUTES"
CFG_REPO="$REPO"
NOCFG="$(mktemp -d)"; CLEANUP_DIRS+=("$NOCFG")
mkdir -p "$NOCFG/$(basename "$CFG_REPO")"
RUN_CWD="$NOCFG"
export CDPATH="$(dirname "$CFG_REPO")"
run_hook bash.json "cd $(basename "$CFG_REPO") && gh pr merge 4"
assert_blocked "cd-environment-outside-command: CDPATH in the session" "could not tell which directory"
unset CDPATH
HOME_SAVE="$HOME"
unset HOME
run_hook bash.json "cd && gh pr merge 4"
assert_blocked "cd-environment-outside-command: HOME unset" "could not tell which directory"
export HOME="$HOME_SAVE" # unset dropped the export
printf 'cd %s\n' "$CFG_REPO" > "$NOCFG/env.sh"
run_hook bash.json "BASH_ENV=$NOCFG/env.sh bash -c 'gh pr merge 4'"
assert_blocked "cd-environment-outside-command: BASH_ENV" "BASH_ENV in the command"
RUN_CWD=""

# cd-environment-in-command: HOME set under a name the hook cannot read, or
# spelled with $'...'
setup_case human
card_routes > "$ROUTES"
CFG_REPO="$REPO"
NOCFG="$(mktemp -d)"; CLEANUP_DIRS+=("$NOCFG")
RUN_CWD="$NOCFG"
HOME_SAVE="$HOME"
HOME="$NOCFG"
for c in 'v=HO; export "${v}ME='"$CFG_REPO"'"; cd && gh pr merge 4' \
         "export \$'\\x48OME'=$CFG_REPO; cd ~ && gh pr merge 4"; do
  run_hook bash.json "$c"
  assert_blocked "cd-environment-in-command: $c" "could not tell which directory"
done
HOME="$HOME_SAVE"
RUN_CWD=""

# cd-environment-in-command: a value the hook cannot read is not a name, so
# export PATH="$PATH:..." and printf "$x" do not make a relative cd unknown
setup_case human
card_routes > "$ROUTES"
NOCFG="$(mktemp -d)"; CLEANUP_DIRS+=("$NOCFG")
mkdir -p "$NOCFG/sub"
RUN_CWD="$NOCFG"
run_hook bash.json 'export PATH="$PATH:/x"; local y="$1"; cd sub && printf "%s\n" "$x" && gh pr merge 4'
assert_silent_allow "cd-environment-in-command: values the hook cannot read"
run_hook bash.json 'printf -v "$v" %s x; cd sub && gh pr merge 4'
assert_blocked "cd-environment-in-command: printf -v with a name the hook cannot read" "could not tell which directory"
RUN_CWD=""

# default-value-as-command: the text of ${x:-...} is a command when the
# expansion is a command word or a bash -c script
setup_case human
card_routes > "$ROUTES"
for c in 'echo; ${x:-gh pr merge 4}' 'bash -c "${x:-gh pr merge 4}"' 'eval ${x:+board-move.sh 14 done}'; do
  run_hook bash.json "$c"
  assert_exit "default-value-as-command: $c: exit 2" 2
done

# ---------------------------------------------------------------------------
# Review cycle 2
# xargs-supplies-move-and-label-words: xargs may supply the card or the state,
# so the hook cannot read them
setup_case human
card_routes > "$ROUTES"
for c in 'echo 14 | xargs -I% board-move.sh % done' \
         'xargs -I CARD board-move.sh CARD done' \
         'echo ready | xargs -I% board-move.sh 13 %' \
         'echo 13 | xargs -I% board-move.sh % ready' \
         'echo 14 | xargs -I 13 board-move.sh 13 done'; do
  run_hook bash.json "$c"
  assert_blocked "xargs-supplies-move-and-label-words: $c" "could not verify"
done
run_hook bash.json 'echo x | xargs -I% board-move.sh 14 human_qa'
assert_blocked "xargs-supplies-move-and-label-words: even a literal card and state" "could not verify"

# xargs-supplies-merge-words: under auto, xargs may name or append the PR,
# so the PR the hook would check is not the PR that gets merged
setup_case auto
pr_routes > "$ROUTES"
for c in 'echo 14 | xargs -I 4 gh pr merge 4' \
         'echo --admin | xargs gh pr merge 4' \
         'printf "4\n5\n" | xargs -n1 -I% gh pr merge %'; do
  run_hook bash.json "$c"
  assert_blocked "xargs-supplies-merge-words: $c" "under xargs"
done
setup_case human
card_routes > "$ROUTES"
run_hook bash.json 'echo 14 | xargs -I 4 gh pr merge 4'
assert_blocked "xargs-supplies-merge-words: human policy keeps its reason" "merge.policy is human"

# missing-cwd: a payload without an absolute cwd cannot place a gated command
setup_case human
card_routes > "$ROUTES"
for e in 'del(.cwd)' '.cwd=null' '.cwd="."' '.cwd="sub"'; do
  PAYLOAD_EDIT="$e"
  run_hook bash.json "gh pr merge 4"
  case "$e" in
    del*|*null) assert_blocked "missing-cwd: $e" "cwd (none)" ;;
    *) assert_blocked "missing-cwd: $e" "is not absolute" ;;
  esac
  run_hook bash.json "ls -la"
  assert_silent_allow "missing-cwd: $e: ordinary command"
done
unset PAYLOAD_EDIT

# lookup-budget-capped: FLEET_BOARD_GATE_TIMEOUT cannot push the lookup
# budget past 50 s, inside Claude Code's 60 s hook timeout. bash takes
# SECONDS from the environment, so a hook started at SECONDS=48 has 2 s left
# of a 50 s budget: a lookup stalled for 6 s times out at once, where a 999 s
# budget would wait for it and let the merge through.
SECS_BASH="$(mktemp -d)"; CLEANUP_DIRS+=("$SECS_BASH")
setup_case auto
pr_routes > "$ROUTES"
stall_gh "pr view*" 6
for v in "999 48" "59 48" "99999999999999999999 48" "abc 43" "0 43"; do
  export FLEET_BOARD_GATE_TIMEOUT="${v% *}"
  printf '#!/bin/sh\nSECONDS=%s exec %s "$@"\n' "${v#* }" "$BASH_EXE" > "$SECS_BASH/bash"
  chmod +x "$SECS_BASH/bash"
  SAVED_BASH="$BASH_EXE"; BASH_EXE="$SECS_BASH/bash"
  run_hook bash.json "gh pr merge 4"
  BASH_EXE="$SAVED_BASH"
  assert_blocked "lookup-budget-capped: FLEET_BOARD_GATE_TIMEOUT=${v% *} at SECONDS=${v#* }" "timed out"
  assert_fast "lookup-budget-capped: FLEET_BOARD_GATE_TIMEOUT=${v% *}: fast" 5
done
# a leading zero is not octal: 08 once made the budget arithmetic fail and
# the hook exit 0 before any check
setup_case auto
pr_routes > "$ROUTES"
export FLEET_BOARD_GATE_TIMEOUT=08
run_hook bash.json "gh pr merge 5"
assert_blocked "lookup-budget-capped: FLEET_BOARD_GATE_TIMEOUT=08" "checks are not green"
unset FLEET_BOARD_GATE_TIMEOUT

# heredoc-body-opaque: the body of a quoted-delimiter here-document is text, not
# commands. Words in it (HOME=, cd .., a stray backtick) once set the cwd-unknown
# flags and failed the command closed; an absolute cd after it sets the cwd.
setup_case human
card_routes > "$ROUTES"
run_hook bash.json "$(sed "s|__REPO__|$REPO|" "$HOOK_FIXTURES/heredoc-cards-then-cd.sh")"
assert_silent_allow "heredoc-body-opaque: heredocs, then an absolute cd and a ready move"
run_hook bash.json "$(cat "$HOOK_FIXTURES/heredoc-docs-only.sh")"
assert_silent_allow "heredoc-body-opaque: heredocs and ls only"
# the body is skipped only to its delimiter: a command after it is still read
run_hook bash.json "$(sed "s|__REPO__|$REPO|" "$HOOK_FIXTURES/heredoc-cards-then-cd.sh" | sed 's|ready$|ready; gh pr merge 4|')"
assert_blocked "heredoc-body-opaque: gh pr merge after the heredocs is still blocked" "merge.policy"
# an unquoted delimiter expands $( ), so its body is still read
run_hook bash.json "$(printf 'cat <<EOF2\n$(gh pr merge 4)\nEOF2\n')"
assert_blocked "heredoc-body-opaque: unquoted body with \$( ) is still read" "merge.policy"

# a heredoc queued inside $( ) or backquotes dies with the scope: the shell
# runs the lines after the closing ) as commands, so the lexer must too
for c in "$(printf 'echo $(cat <<'"'"'E'"'"'\nhi\n)\ngh pr merge 4\nE\n')" \
         "$(printf 'echo `cat <<'"'"'E'"'"'\nhi\n`\ngh pr merge 4\nE\n')" \
         "$(printf 'echo $((1<<"2"))\ngh pr merge 4\n2\n')" \
         "$(printf '(( x = 1 <<"2" ))\ngh pr merge 4\n2\n')"; do
  run_hook bash.json "$c"
  assert_blocked "heredoc-scope-bypass: ${c%%$'\n'*}" "merge.policy"
done

# a << in a comment or an assignment subscript is no heredoc: bash runs the
# lines after it
for c in "$(printf 'echo hi # cat <<'"'"'E'"'"'\ngh pr merge 4\nE\n')" \
         "$(printf '# cat <<'"'"'E'"'"'\ngh pr merge 4\nE\n')" \
         "$(printf 'echo hi #<<\\E\ngh pr merge 4\nE\n')" \
         "$(printf 'a[1<<'"'"'2'"'"']=3\ngh pr merge 4\n')"; do
  run_hook bash.json "$c"
  case "$c" in
    a\[*) assert_blocked "heredoc-comment-subscript: ${c%%$'\n'*}" "could not tell which directory" ;;
    *) assert_blocked "heredoc-comment-subscript: ${c%%$'\n'*}" "merge.policy" ;;
  esac
done

# an unquoted heredoc expands $( ), so once one is seen no quoted heredoc is
# skipped after it; a subscript may hold a space before the <<
for c in "$(printf 'cat <<A\n<<'"'"'E'"'"'\n$(gh pr merge 4)\nA\nE\n')" \
         "$(printf 'cat <<A\nx <<'"'"'E'"'"'\n`gh pr merge 4`\nA\nE\n')" \
         "$(printf 'cat <<A <<'"'"'B'"'"'\n$(gh pr merge 4)\nA\nb\nB\n')" \
         "$(printf 'cat <<A | cat <<'"'"'B'"'"'\n$(gh pr merge 4)\nA\nb\nB\n')" \
         "$(printf 'a[1 <<'"'"'2'"'"']=3\ngh pr merge 4\n2\n')" \
         "$(printf 'a[ 1 <<'"'"'2'"'"' ]=3\ngh pr merge 4\n2\n')"; do
  run_hook bash.json "$c"
  case "$c" in
    a\[*) assert_blocked "heredoc-unquoted-first: ${c%%$'\n'*}" "could not tell which directory" ;;
    *) assert_blocked "heredoc-unquoted-first: ${c%%$'\n'*}" "merge.policy" ;;
  esac
done

# any [ earlier in the segment makes a following << suspect, even once a ] has
# closed an inner subscript or sits in a quoted string
for c in "$(printf 'a[b[1] <<'"'"'2'"'"']=3\ngh pr merge 4\n')" \
         "$(printf 'a[b[1]<<'"'"'2'"'"']=3\ngh pr merge 4\n')" \
         "$(printf 'a[1 + b[1] <<'"'"'2'"'"']=3\ngh pr merge 4\n')" \
         "$(printf 'a["]" <<'"'"'2'"'"']=3\ngh pr merge 4\n')" \
         "$(printf 'x[0]=1 a[b[1]<<'"'"'2'"'"']=3\ngh pr merge 4\n')"; do
  run_hook bash.json "$c"
  assert_stderr_contains "heredoc-nested-subscript: ${c%%$'\n'*}" "fleet-board gate:"
  assert_exit "heredoc-nested-subscript: ${c%%$'\n'*}: blocked" 2
done

# a quoted heredoc with no delimiter line is not skipped: the body is lexed,
# so a gated command inside it fails closed
run_hook bash.json "$(printf 'cat <<'"'"'E'"'"'\ngh pr merge 4\n')"
assert_blocked "heredoc-unterminated: body is lexed" "merge.policy"
# only a plain command word may precede the operator: x=1 and [ words do not
for c in "$(printf 'x=1 cat <<'"'"'E'"'"'\ngh pr merge 4\nE\n')" \
         "$(printf '[ -f x ] cat <<'"'"'E'"'"'\ngh pr merge 4\nE\n')"; do
  run_hook bash.json "$c"
  assert_exit "heredoc-allowlist: ${c%%$'\n'*}: blocked" 2
done

# a body fed to an interpreter is a script that runs: only cat, tee and the like
# may have theirs skipped, and not when their output goes on (a pipe, a redirect)
for op in "bash <<'E'" "sh <<'E'" "env bash <<'E'" "sudo bash <<'E'" "source /dev/stdin <<'E'" \
          ". /dev/stdin <<'E'" "xargs sh -c <<'E'" "ssh host <<'E'" "python3 <<'E'" \
          "true; bash <<'E'" "bash <<-'E'" "cat <<'E' | bash" "cat <<'E' | sh -s" \
          "cat <<'E' >x.sh" "cat <<'E' ; true"; do
  run_hook bash.json "$(printf '%s\ngh pr merge 4\nE\n' "$op")"
  case "$op" in
    *source*|". "*) assert_exit "heredoc-interpreter: $op: blocked" 2 ;;
    *) assert_blocked "heredoc-interpreter: $op" "merge.policy" ;;
  esac
done

# a function or alias defined earlier in the call may shadow cat, tee, ...:
# once the command defines one, no heredoc body is skipped
for pre in "cat() { bash; }" "cat() { bash; }; " "function cat { sh; }" "tee() { bash; }" \
           "shopt -s expand_aliases; alias cat=bash"; do
  case "$pre" in *"; ") sep="" ;; *) sep=$'\n' ;; esac
  case "$pre" in tee*) cmd="tee" ;; *) cmd="cat" ;; esac
  run_hook bash.json "$(printf '%s%s%s <<'"'"'E'"'"'\ngh pr merge 4\nE\n' "$pre" "$sep" "$cmd")"
  assert_blocked "heredoc-shadowed: $pre" "merge.policy"
done

# anything else that can rebind cat or tee also turns the skip off: hash,
# enable, a PATH change, read/printf -v/eval into a name, and the like
for pre in "hash -p /bin/bash cat" "hash -p /bin/bash cat;" "PATH=/tmp/zz:\$PATH" "export PATH=/tmp/zz:\$PATH;" \
           "enable -n cat" "unset -f cat" "eval 'cat() { bash; }'" "read -r PATH <<<x" ": \${PATH:=/tmp/zz};" \
           "builtin hash -p /bin/bash cat" "declare -x PATH=/tmp/zz" "BASH_ENV=/tmp/e"; do
  case "$pre" in *\;) sep=" " ;; *) sep=$'\n' ;; esac
  run_hook bash.json "$(printf '%s%scat <<'"'"'E'"'"'\ngh pr merge 4\nE\n' "$pre" "$sep")"
  case "$pre" in
    eval*|BASH_ENV*) assert_exit "heredoc-rebound: $pre: blocked" 2 ;;
    *) assert_blocked "heredoc-rebound: $pre" "merge.policy" ;;
  esac
done

# an option can name a program that runs the body (sort --compress-program),
# so only cat and tee without any - option have their body skipped
for op in "sort --compress-program python3 -S 1 <<'E'" "sort <<'E'" "grep -f /dev/stdin x <<'E'" \
          "wc --files0-from=- <<'E'" "tee -a x <<'E'" "head -n 1 <<'E'"; do
  run_hook bash.json "$(printf '%s\ngh pr merge 4\nE\n' "$op")"
  assert_blocked "heredoc-options: $op" "merge.policy"
done

# inside a quoted string the outer shell expands $( ) and backquotes before the
# text is a script, so a heredoc there never has its body skipped
for body in '$(gh pr merge 4)' '`gh pr merge 4`' '${x:-$(gh pr merge 4)}'; do
  run_hook bash.json "$(printf 'echo "cat <<'"'"'E'"'"'\n%s\nE"\n' "$body")"
  assert_blocked "heredoc-in-string: $body" "merge.policy"
done

# the delimiter must be a plain 'WORD' or "WORD": in a double-quoted delimiter
# bash unescapes \$ \` \\ so its terminator line differs from the lexer's
for dl in '"E\$F"' '"E\\"' "\"E\\\$F\"''" "'E'x" '\E'; do
  run_hook bash.json "$(printf 'cat <<%s\n%s\ngh pr merge 4\n%s\n' "$dl" "E\$F" "E\\\$F")"
  assert_exit "heredoc-delimiter: $dl: blocked" 2
done

# a process substitution earlier in the segment may run a shell that reads the
# body (cat > >(bash) <<'E'), so nothing is skipped after one
for op in "cat > >(bash)" "tee > >(bash)" "cat > >(sh)" "cat 2> >(bash)"; do
  run_hook bash.json "$(printf '%s <<'"'"'E'"'"'\ngh pr merge 4\nE\n' "$op")"
  assert_exit "heredoc-procsub: $op: blocked" 2
done

# bash 4+ BASH_CMDS[cat]=... acts like hash -p, BASH_ALIASES[cat]=... like alias
for pre in "BASH_CMDS[cat]=/bin/bash" "BASH_ALIASES[cat]=bash" "BASH_CMDS[cat]=/bin/bash;"; do
  case "$pre" in *\;) sep=" " ;; *) sep=$'\n' ;; esac
  run_hook bash.json "$(printf '%s%scat <<'"'"'E'"'"'\ngh pr merge 4\nE\n' "$pre" "$sep")"
  assert_exit "heredoc-bashvars: $pre: blocked" 2
done

# a loop runs the heredoc line again after a later line rebound cat, so no body
# is skipped once a loop keyword has been seen
for lp in "for i in 1 2; do" "while :; do" "until false; do"; do
  for rb in "cat() { bash; }" "function cat { bash; }" "hash -p /bin/bash cat"; do
    run_hook bash.json "$(printf '%s\ncat <<'"'"'E'"'"'\ngh pr merge 4\nE\n%s\ndone\n' "$lp" "$rb")"
    assert_blocked "heredoc-loop: $lp ... $rb" "merge.policy"
  done
done

# a redirect or pipe on a closing } or fi applies to the cat inside the group,
# so no body is skipped once a group or branch keyword has been seen
for grp in "$(printf '{ true; cat <<'"'"'E'"'"'\ngh pr merge 4\nE\n} | bash\n')" \
           "$(printf '{ true; cat <<'"'"'E'"'"'\ngh pr merge 4\nE\n} > >(bash)\n')" \
           "$(printf 'if true; then true; cat <<'"'"'E'"'"'\ngh pr merge 4\nE\nfi | bash\n')" \
           "$(printf 'case x in x) true; cat <<'"'"'E'"'"'\ngh pr merge 4\nE\n;; esac | bash\n')"; do
  run_hook bash.json "$grp"
  assert_blocked "heredoc-group: ${grp%%$'\n'*}" "merge.policy"
done

# a command word held in a variable can be alias, shopt or set; POSIX mode
# turns alias expansion on: neither is visible as a listed word
for pre in "S=shopt
\$S -s expand_aliases
A=alias
\$A cat=bash" "POSIXLY_CORRECT=1
A=alias
\$A cat=bash" "A=alias
X=1 \$A cat=bash" "\`echo alias\` cat=bash"; do
  run_hook bash.json "$(printf '%s\ncat <<'"'"'E'"'"'\ngh pr merge 4\nE\n' "$pre")"
  assert_exit "heredoc-varword: ${pre%%$'\n'*}: blocked" 2
done

# every earlier command word must be inert (mkdir, ls, echo, cat, ...): a brace
# expansion, a wrapper or a variable-held word can all make cat mean bash
for pre in "{hash,-p,/bin/bash,cat}" "A=hash
command \$A -p /bin/bash cat" "A=hash
time \$A -p /bin/bash cat" "A=hash
>/dev/null \$A -p /bin/bash cat" "A=hash
env \$A -p /bin/bash cat" "nohup hash -p /bin/bash cat" "IFS=x" "LD_PRELOAD=/x/y.so" \
          "gh issue view 4"; do
  run_hook bash.json "$(printf '%s\ncat <<'"'"'E'"'"'\ngh pr merge 4\nE\n' "$pre")"
  assert_exit "heredoc-earlier-word: ${pre//$'\n'/ ; }: blocked" 2
done

# a ${name:=value} or ${name=value} in an argument assigns in the shell itself
# (bash 4+: ${BASH_CMDS[cat]:=/bin/bash} rebinds cat), even under an inert command
for pre in 'echo ${BASH_CMDS[cat]:=/bin/bash}' 'echo "${BASH_CMDS[cat]:=/bin/bash}"' \
           'echo "${BASH_CMDS[cat]=/bin/bash}"' 'true ${x:=y}' 'ls ${PATH:=/tmp/zz}'; do
  run_hook bash.json "$(printf '%s\ncat <<'"'"'E'"'"'\ngh pr merge 4\nE\n' "$pre")"
  assert_blocked "heredoc-param-assign: $pre" "merge.policy"
done

# The compound command from the card: cd, a heredoc, git commit and gh pr
# create. None of its commands is gated, so the gate allows it, silently,
# without reading the directory the cd goes to.
setup_case auto
card_routes > "$ROUTES"
pr_routes >> "$ROUTES"
mkdir -p "$REPO/sub"
for c in "$(printf 'cd sub && git commit -F- <<'"'"'EOF'"'"'\nfix thing\nEOF\ngh pr create --draft --title x --body-file b.md')" \
         "$(printf 'cd sub && cat > msg.txt <<'"'"'EOF'"'"'\nfix thing\nEOF\ngit commit -F msg.txt && gh pr create --draft --title x')" \
         "$(printf 'cd sub && git commit -m "$(cat <<'"'"'EOF'"'"'\nfix thing\nEOF\n)" && gh pr create --draft --title x')"; do
  run_hook bash.json "$c"
  assert_silent_allow "compound-commit-pr: allowed: ${c%%$'\n'*}"
done
assert_no_calls "compound-commit-pr: no gh lookups"
# add a gated command to the compound and the gate judges it as before
run_hook bash.json "$(printf 'cd sub && git commit -F- <<'"'"'EOF'"'"'\nfix thing\nEOF\ngh pr create --draft --title x && gh pr merge 3')"
assert_blocked "compound-commit-pr: a gated merge in the same call is still gated" "draft"

# hooks.json wiring: the harness runs the command string through a shell, so an
# unquoted ${CLAUDE_PLUGIN_ROOT} word-splits on a space in the install path,
# the hook exits 127, and a non-2 PreToolUse exit does not block: every gate
# fails open. Run the literal command string from a plugin root with a space.
HOOKS_JSON="$SCRIPT_DIR/../hooks/hooks.json"
HOOK_CMD="$(jq -r '.hooks.PreToolUse[] | select(.matcher == "Bash") | .hooks[0].command' "$HOOKS_JSON")"
case "$HOOK_CMD" in
  *'"${CLAUDE_PLUGIN_ROOT}/hooks/gate.sh"'*) pass "hooks.json: the gate path is double-quoted" ;;
  *) fail "hooks.json: the gate path is double-quoted" "command is: $HOOK_CMD" ;;
esac
setup_case human
SPACE_ROOT="$(mktemp -d)"
CLEANUP_DIRS+=("$SPACE_ROOT")
mkdir -p "$SPACE_ROOT/plugin cache"
cp -R "$SCRIPT_DIR/.." "$SPACE_ROOT/plugin cache/fleet-board"
LAST_PAYLOAD="$(jq -c --arg c "gh pr merge 4" --arg d "$REPO" '.cwd=$d | .tool_input.command=$c' "$HOOK_FIXTURES/bash.json")"
LAST_OUT="$(CLAUDE_PLUGIN_ROOT="$SPACE_ROOT/plugin cache/fleet-board" sh -c "$HOOK_CMD" 2>"$FAKE_GH_DIR/space.err" <<<"$LAST_PAYLOAD")"
LAST_EXIT=$?
LAST_ERR="$(cat "$FAKE_GH_DIR/space.err")"
assert_blocked "hooks.json: command blocks from a plugin root containing a space" "merge.policy"

# accept.sh now moves the card itself; the gate must still refuse an agent
# moving a card out of Human QA (the accept move is a person's action).
setup_case human
card_routes > "$ROUTES"
for c in "bash /x/scripts/board-move.sh 14 in_review" \
         "bash /x/scripts/board-move.sh 14 in_progress"; do
  run_hook bash.json "$c"
  assert_blocked "accept-move-still-gated: main agent: $c" "Human QA"
  run_hook bash-subagent.json "$c"
  assert_blocked "accept-move-still-gated: subagent: $c" "Human QA"
done

# ---------------------------------------------------------------------------
# merge-only-reviewed-heads: under auto, a head that moved past last_review is
# merged only when every commit since is a clean merge of main.
# reviewed_head_case <kind>: real commits in $REPO (conflict | clean), a note
# on card 12 whose last_review.sha is the pre-merge commit, PR 4 on that head.
reviewed_head_case() {
  local kind="$1" b0 r m h dir
  setup_case auto
  dir="$FAKE_GH_DIR/rh"; mkdir -p "$dir"
  git -C "$REPO" config user.email t@example.com; git -C "$REPO" config user.name T
  printf 'base\n' > "$REPO/f.txt"; git -C "$REPO" add f.txt; git -C "$REPO" commit -q -m base
  b0="$(git -C "$REPO" rev-parse HEAD)"
  git -C "$REPO" checkout -q -b fleet/12-add-subtract
  printf 'feature\n' > "$REPO/f.txt"; git -C "$REPO" commit -q -am feature
  r="$(git -C "$REPO" rev-parse HEAD)"
  git -C "$REPO" checkout -q -b mainline "$b0"
  if [ "$kind" = conflict ]; then printf 'mainline\n' > "$REPO/f.txt"; else printf 'o\n' > "$REPO/g.txt"; git -C "$REPO" add g.txt; fi
  git -C "$REPO" commit -q -am "change on main"
  m="$(git -C "$REPO" rev-parse HEAD)"
  # mainline is the base branch: publish it as origin/main, as GitHub would have it
  # parent kinds: the merged commit is the head of the parent branch, not of main
  case "$kind" in
    parent*) git -C "$REPO" update-ref refs/remotes/origin/main "$b0"; git -C "$REPO" update-ref refs/remotes/origin/fleet/11-parent "$m" ;;
    *) git -C "$REPO" update-ref refs/remotes/origin/main "$m" ;;
  esac
  git -C "$REPO" checkout -q fleet/12-add-subtract
  if [ "$kind" = parent ] || [ "$kind" = parent-unstacked ]; then
    git -C "$REPO" merge -q --no-edit -m "Merge origin/fleet/11-parent into fleet/12-add-subtract" mainline
  elif [ "$kind" = clean ]; then
    git -C "$REPO" merge -q --no-edit -m "Merge branch 'main' into fleet/12-add-subtract" mainline
  else
    git -C "$REPO" merge -q --no-edit mainline >/dev/null 2>&1
    printf 'resolved by hand\n' > "$REPO/f.txt"; git -C "$REPO" add f.txt
    git -C "$REPO" commit -q -m "Merge branch 'main' into fleet/12-add-subtract"
  fi
  h="$(git -C "$REPO" rev-parse HEAD)"
  jq -n --arg h "$h" --arg r "$r" --arg m "$m" --arg b "$b0" \
    '{commits: [{sha: $m, parents: [{sha: $b}], commit: {message: "change on main"}},
                {sha: $h, parents: [{sha: $r}, {sha: $m}], commit: {message: "Merge branch main into fleet/12-add-subtract"}}]}' > "$dir/compare.json"
  jq -n --arg h "$h" '{headRefName: "fleet/12-add-subtract", headRefOid: $h}' > "$dir/head.json"
  jq -n --arg r "$r" --arg kind "$kind" '[{id: 555, user: {login: "fleet-bot"},
    body: ("<!-- fleet-board:manager-note -->\n### fleet-board manager note\nState: in_review · Round: 1\n\n```json\n"
      + ({state: "in_review", branch: "fleet/12-add-subtract", pr: 4, round: 1,
          last_review: {round: 1, sha: $r, critical: 0, important: 0, findings: []}}
         + (if $kind == "parent" then {stack: {parent: 11, base: "fleet/11-parent", start: ("a" * 40), attention: null}} else {} end) | tojson)
      + "\n```\n"), created_at: "2026-09-28T00:01:00Z"}]' > "$dir/comments.json"
  # the note is a comment on the local card 12, by the local login
  jq --slurpfile cs "$dir/comments.json" '.comments = [$cs[0][] | {id, author: .user.login, body, created_at}] | .next_comment_id = 556' \
    "$REPO/.fleet-board/cards/12.json" > "$dir/c12.json" && mv "$dir/c12.json" "$REPO/.fleet-board/cards/12.json"
  {
    card_routes
    printf 'pr view 4 --json headRefName,headRefOid\t0\t%s/head.json\n' "$dir"
    printf 'api repos/acme/toy/compare/%s...%s\t0\t%s/compare.json\n' "$r" "$h" "$dir"
    pr_routes
  } > "$ROUTES"
}

reviewed_head_case conflict
run_hook bash.json "gh pr merge 4 --squash"
assert_blocked "merge-only-reviewed: gh pr merge blocked under auto for a conflict-resolving merge after last_review" "review"

reviewed_head_case clean
run_hook bash.json "gh pr merge 4 --squash"
assert_silent_allow "merge-only-reviewed: gh pr merge allowed for a clean merge of main after last_review"

reviewed_head_case parent
run_hook bash.json "gh pr merge 4 --squash"
assert_silent_allow "merge-only-reviewed: a stacked card's clean merge of its parent branch is allowed (drift lookup passes --also-base)"

reviewed_head_case parent-unstacked
run_hook bash.json "gh pr merge 4 --squash"
assert_blocked "merge-only-reviewed: the same merge on a card with no stack is blocked" "review"

# ---------------------------------------------------------------------------
# review stage columns under the existing rules: a move to a stage column is
# an ordinary move (G1 still holds for the human_qa card 14).
setup_case stages
card_routes > "$ROUTES"
# gate_move never checks the target name; card 12 is ready in the fixture
run_hook bash.json "board-move.sh 12 review_security"
assert_silent_allow "stage-move: board-move.sh 12 (ready) review_security"
run_hook bash.json "board-move.sh 14 review_security"
assert_blocked "stage-move: board-move.sh 14 review_security from human_qa" "Human QA"
# ---------------------------------------------------------------------------
# no-closing-keyword: under auto, a fleet PR (head fleet/<n>-*) whose title,
# body or a commit message holds a GitHub closing keyword before an issue
# reference is not merged (card numbers are not GitHub numbers); a PR on
# another branch is not checked; an unreadable PR blocks.
# closing_pr <pr> <branch> <title> <body> [<headline> <commit body>]: PR <pr>,
# green and not a draft, with that head branch, title, body and commits.
closing_pr() {
  local p="$1" b="$2" t="$3" body="$4" c='[]'
  [ $# -ge 6 ] && c="$(jq -cn --arg h "$5" --arg m "$6" '[{oid: "abc1234def", messageHeadline: $h, messageBody: $m}]')"
  jq -n --argjson n "$p" --arg b "$b" --arg t "$t" --arg body "$body" --argjson c "$c" \
    '{number: $n, isDraft: false, statusCheckRollup: [{conclusion: "SUCCESS"}], headRefName: $b, headRefOid: "abc1234def", baseRefName: "main",
      title: $t, body: $body, commits: $c}' > "$FAKE_GH_DIR/pr-$p.json"
  printf 'pr view %s --json*\t0\t%s/pr-%s.json\n' "$p" "$FAKE_GH_DIR" "$p" >> "$ROUTES"
  printf 'pr view %s -R acme/toy --json*\t0\t%s/pr-%s.json\n' "$p" "$FAKE_GH_DIR" "$p" >> "$ROUTES"
}
setup_case auto
card_routes > "$ROUTES"
closing_pr 40 fleet/12-add-subtract "Add subtract" "Local board card 12" "feat: subtract" "Local board card 12"
closing_pr 41 fleet/12-add-subtract "Add subtract" "Summary. Closes #253"
closing_pr 42 fleet/12-add-subtract "Closes #253" "Local board card 12"
closing_pr 43 fleet/12-add-subtract "Add subtract" "Local board card 12" "feat: subtract" "Fixes owner/repo#4"
closing_pr 44 feature/by-hand "Add subtract" "Fixes #3"
closing_pr 45 fleet/12-add-subtract "Add subtract" "Local board card 12"
jq 'del(.commits)' "$FAKE_GH_DIR/pr-45.json" > "$FAKE_GH_DIR/pr-45.tmp" && mv "$FAKE_GH_DIR/pr-45.tmp" "$FAKE_GH_DIR/pr-45.json"
run_hook bash.json "gh pr merge 40 --squash"
assert_silent_allow "no-closing-keyword: a clean fleet PR merges"
assert_log_has "no-closing-keyword: title, body and commits were read" "pr view 40 --json headRefName,title,body,commits"
run_hook bash.json "gh pr merge 41 --squash"
assert_blocked "no-closing-keyword: a closing keyword in the body blocks" "closing keyword"
assert_stderr_contains "no-closing-keyword: names PR #41" "PR #41"
assert_stderr_contains "no-closing-keyword: quotes the offending text" "Closes #253"
run_hook bash.json "gh pr merge 42 --squash"
assert_blocked "no-closing-keyword: a closing keyword in the title blocks" "closing keyword"
run_hook bash.json "gh pr merge 43 --repo acme/toy --squash"
assert_blocked "no-closing-keyword: a closing keyword in a commit message blocks" "closing keyword"
assert_log_has "no-closing-keyword: the lookup carries the repo" "pr view 43 -R acme/toy --json headRefName,title,body,commits"
run_hook bash.json "gh pr merge 44 --squash"
assert_silent_allow "no-closing-keyword: a PR on a non-fleet branch is not checked"
run_hook bash.json "gh pr merge 45 --squash"
assert_blocked "no-closing-keyword: a fleet PR whose commits cannot be read blocks" "could not verify"

# ---------------------------------------------------------------------------
# stacking-base: a merge whose PR base is not the default branch is blocked
# (a child PR must never land in its parent's branch); main passes
setup_case auto
card_routes > "$ROUTES"
closing_pr 50 fleet/12-add-subtract "Add subtract" "Local board card 12"
closing_pr 51 fleet/12-add-subtract "Add subtract" "Local board card 12"
jq '.baseRefName="fleet/11-parent"' "$FAKE_GH_DIR/pr-51.json" > "$FAKE_GH_DIR/pr-51.tmp" && mv "$FAKE_GH_DIR/pr-51.tmp" "$FAKE_GH_DIR/pr-51.json"
run_hook bash.json "gh pr merge 50 --squash"
assert_silent_allow "stacking-base: a PR based on main merges"
run_hook bash.json "gh pr merge 51 --squash"
assert_blocked "stacking-base: a PR based on a card branch is blocked" "fleet-board gate: PR #51 targets fleet/11-parent, not the default branch"

# ---------------------------------------------------------------------------
# merge.ignore_checks: the gate lets a merge through a red check an unexpired
# entry names; pending, expired and unnamed red checks still block
ignore_cfg() { # ignore_cfg <until-lint> <until-legacy>
  cat > "$REPO/.fleet-board.yml" << YML
board:
  repo: acme/toy
merge:
  policy: auto
  ignore_checks:
    - name: "lint-*"
      reason: "docs lint is flaky"
      until: $1
    - name: "ci/legacy-?int"
      reason: "legacy status"
      until: $2
worktrees:
  dir: .fw
YML
}
ignore_routes() {
  card_routes
  for n in 14:ignored-red 15:ignored-pending 16:ignored-other-red 17:ignored-startup 18:ignored-weird \
           19:ignored-noconclusion 20:ignored-nameless 21:ignored-red-named; do
    printf 'pr view %s --json*\t0\t%s\n' "${n%%:*}" "$FIXTURES/pr/pr-${n%%:*}-${n#*:}.json"
    printf 'pr view %s -R acme/toy --json*\t0\t%s\n' "${n%%:*}" "$FIXTURES/pr/pr-${n%%:*}-${n#*:}.json"
  done
}
setup_case auto
export FB_TEST_TODAY=2026-11-11
ignore_cfg 2026-12-31 2026-11-11
ignore_routes > "$ROUTES"
run_hook bash.json "gh pr merge 14 --repo acme/toy --squash"
assert_silent_allow "ignore_checks: merge past red checks named by unexpired entries"
run_hook bash.json "gh pr merge 14 --squash"
assert_silent_allow "ignore_checks: same without --repo"
run_hook bash.json "gh pr merge 15 --squash"
assert_blocked "ignore_checks: a pending ignored check still blocks" "PR #15 checks are not green"
run_hook bash.json "gh pr merge 16 --squash"
assert_blocked "ignore_checks: a red check no entry names still blocks" "PR #16 checks are not green"
ignore_cfg 2026-12-31 2026-11-10
run_hook bash.json "gh pr merge 14 --squash"
assert_blocked "ignore_checks: an expired entry no longer counts" "PR #14 checks are not green"
ignore_cfg 2026-12-31 2026-11-11
export FB_TEST_TODAY=2026-11-12
run_hook bash.json "gh pr merge 14 --squash"
assert_blocked "ignore_checks: today comes from date (stubbed on PATH), valid through the until day only" "PR #14 checks are not green"
export FB_TEST_TODAY=bogus
run_hook bash.json "gh pr merge 14 --squash"
assert_blocked "ignore_checks: an unreadable today fails closed" "PR #14 checks are not green"
export FB_TEST_TODAY=2026-11-12
export FLEET_BOARD_TODAY=2026-11-11
run_hook bash.json "gh pr merge 14 --squash"
assert_blocked "ignore_checks: the gate ignores FLEET_BOARD_TODAY" "PR #14 checks are not green"

# pending: true lets the gate merge while a check the entry names is still running
cat > "$REPO/.fleet-board.yml" << YML
board:
  repo: acme/toy
merge:
  policy: auto
  ignore_checks:
    - name: "lint-*"
      reason: "CI is asynchronous"
      until: 2026-12-31
      pending: true
worktrees:
  dir: .fw
YML
export FB_TEST_TODAY=2026-11-11
run_hook bash.json "gh pr merge 15 --squash"
assert_silent_allow "ignore_checks pending: true: merge while the named check is still running"
run_hook bash.json "gh pr merge 16 --squash"
assert_blocked "ignore_checks pending: true: a red check no entry names still blocks" "PR #16 checks are not green"
export FB_TEST_TODAY=2027-01-01
run_hook bash.json "gh pr merge 15 --squash"
assert_blocked "ignore_checks pending: true: an expired entry no longer counts" "PR #15 checks are not green"
export FB_TEST_TODAY=2026-11-11
run_hook bash.json "gh pr merge 21 --squash"
assert_silent_allow "ignore_checks pending: true: the entry also covers a red check of the same name"

# the check states are explicit sets: under a "*" entry with pending: true, STARTUP_FAILURE and
# STALE merge as red; an unknown conclusion, COMPLETED with no conclusion and a nameless check never do
star_cfg() { # star_cfg [pending]
  { printf 'board:\n  repo: acme/toy\nmerge:\n  policy: auto\n  ignore_checks:\n'
    printf '    - name: "*"\n      reason: "CI is asynchronous"\n      until: 2026-12-31\n'
    [ "${1:-}" = pending ] && printf '      pending: true\n'
    printf 'worktrees:\n  dir: .fw\n'; } > "$REPO/.fleet-board.yml"
}
star_cfg
run_hook bash.json "gh pr merge 17 --squash"
assert_silent_allow "check-states: a red-only * entry covers STARTUP_FAILURE and STALE"
star_cfg pending
run_hook bash.json "gh pr merge 17 --squash"
assert_silent_allow "check-states: under pending: true, STARTUP_FAILURE and STALE merge as red"
run_hook bash.json "gh pr merge 18 --squash"
assert_blocked "check-states: an unknown conclusion never merges" "PR #18 checks are not green"
run_hook bash.json "gh pr merge 19 --squash"
assert_blocked "check-states: COMPLETED with a null conclusion never merges" "PR #19 checks are not green"
run_hook bash.json "gh pr merge 20 --squash"
assert_blocked "check-states: a red check with no name is never ignored" "PR #20 checks are not green"
unset FLEET_BOARD_TODAY FB_TEST_TODAY

# ---------------------------------------------------------------------------
# FLEET_BOARD_HOME: a session in another repo's checkout reads the home board.
# home_board_case <policy>: the reviewed-head case (clean merge, note on card 12) with its board
# moved to a home root; the payload's cwd is a copy of the checkout with no board of its own,
# whose merge.policy is <policy>.
home_board_case() {
  reviewed_head_case clean
  HOME_ROOT="$FAKE_GH_DIR/home"; OTHER="$FAKE_GH_DIR/other"
  mkdir -p "$HOME_ROOT"
  cp -R "$REPO" "$OTHER"
  mv "$OTHER/.fleet-board" "$HOME_ROOT/.fleet-board"
  cp "$REPO/.fleet-board.yml" "$HOME_ROOT/.fleet-board.yml"
  sed -i.bak "s/policy: auto/policy: $1/" "$OTHER/.fleet-board.yml"
  rm -f "$OTHER/.fleet-board.yml.bak"
  RUN_CWD="$OTHER"
}

home_board_case auto
export FLEET_BOARD_HOME="$HOME_ROOT"
run_hook bash.json "gh pr merge 4 --squash"
assert_silent_allow "home-board: the note lookup for gh pr merge reads the home board"
unset FLEET_BOARD_HOME
run_hook bash.json "gh pr merge 4 --squash"
assert_blocked "home-board: without FLEET_BOARD_HOME the cwd has no card store" "manager note"

home_board_case human
export FLEET_BOARD_HOME="$HOME_ROOT"
run_hook bash.json "gh pr merge 4 --squash"
assert_blocked "home-board: the cwd repo's merge.policy still applies" "merge.policy is human"
unset FLEET_BOARD_HOME RUN_CWD

echo "-----------------------------------"
printf 'passed: %d   failed: %d\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
