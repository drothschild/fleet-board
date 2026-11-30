#!/usr/bin/env bash
#
# Plain-bash tests for parse-report.sh (the role report validator).
# No framework, no dependencies beyond POSIX tools and jq.
#
# Usage: bash plugins/fleet-board/tests/test-parse-report.sh

set -uo pipefail
unset CDPATH

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
SCRIPT="${SCRIPT_DIR}/../scripts/parse-report.sh"
REPORTS="${SCRIPT_DIR}/../fixtures/reports"

PASS=0
FAIL=0
LAST_OUT=""
LAST_ERR=""
LAST_EXIT=0

# Choose a bash executable for consistent invocation.
# Prefer /bin/bash if available (standard on macOS/BSD), else use bash from PATH.
if [ -x /bin/bash ]; then
  BASH_EXE="/bin/bash"
else
  BASH_EXE="bash"
fi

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

assert_stderr_not_contains() {
  case "$LAST_ERR" in
    *"$2"*) fail "$1" "did not expect '$2' in stderr" ;;
    *) pass "$1" ;;
  esac
}

# One whole line of stderr equals $2 exactly
assert_stderr_line() {
  if printf '%s\n' "$LAST_ERR" | grep -Fxc -- "$2" >/dev/null; then
    pass "$1"
  else
    fail "$1" "expected a stderr line exactly '$2', got: '$LAST_ERR'"
  fi
}

# jq filter $2 is true for stdout. Empty or non-JSON stdout fails.
assert_jq() {
  if [ -n "$LAST_OUT" ] && printf '%s' "$LAST_OUT" | jq -e "$2" > /dev/null 2>&1; then
    pass "$1"
  else
    fail "$1" "expected jq '$2' to hold for stdout: '$LAST_OUT'"
  fi
}

# jq -c filter $2 on stdout prints exactly $3
assert_jq_exact() {
  local got
  got="$(printf '%s' "$LAST_OUT" | jq -c "$2" 2>/dev/null)"
  if [ -n "$LAST_OUT" ] && [ "$got" = "$3" ]; then
    pass "$1"
  else
    fail "$1" "expected jq '$2' to print '$3', got: '$got'"
  fi
}

run_check() {
  local script="$1"
  shift
  local tmpout tmperr
  tmpout="$(mktemp)"
  tmperr="$(mktemp)"
  "$BASH_EXE" "$script" "$@" > "$tmpout" 2> "$tmperr"
  LAST_EXIT=$?
  LAST_OUT="$(cat "$tmpout")"
  LAST_ERR="$(cat "$tmperr")"
  rm -f "$tmpout" "$tmperr"
}

run_parse() { run_check "$SCRIPT" "$@"; }

echo "parse-report.sh"

# --- implementor-ok --------------------------------------------------------
echo "implementor-ok"
run_parse "$REPORTS/implementor-ok.md"
assert_exit "implementor-ok: exit 0" 0
assert_jq "implementor-ok: .verified.number is an integer" '(.verified.number | type) == "number" and .verified.number == (.verified.number | floor)'
assert_jq_exact "implementor-ok: .verified.number is 3" '.verified.number' '3'
assert_jq_exact "implementor-ok: .verified.command has its backticks stripped" '.verified.command' '"node --test test/calc.test.js"'
assert_jq_exact "implementor-ok: .verified.line is the whole line" '.verified.line' '"VERIFIED: `node --test test/calc.test.js` -> 3 passing tests"'
assert_jq "implementor-ok: .pr is a number" '(.pr | type) == "number"'
assert_jq_exact "implementor-ok: .pr is 12" '.pr' '12'
assert_jq "implementor-ok: .counts.critical == 0" '.counts.critical == 0'
assert_jq_exact "implementor-ok: .status is done" '.status' '"done"'
assert_jq_exact "implementor-ok: - none gives no findings" '.findings' '[]'
assert_jq "implementor-ok: .blocked_by == null" '.blocked_by == null'
assert_jq "implementor-ok: .for_the_card holds the card text" '.for_the_card | contains("Added subtract(a, b) to src/calc.js")'
assert_jq_exact "implementor-ok: reviewer and fixer fields are null" '[.acceptance_map, .mutation, .claim, .resolutions]' '[null,null,null,null]'
assert_jq_exact "implementor-ok: no out-of-scope items or bugs" '[.out_of_scope, .bugs]' '[[],[]]'

run_parse --role implementor "$REPORTS/implementor-ok.md"
assert_exit "implementor-ok --role implementor: exit 0" 0

# --- reviewer-ok -----------------------------------------------------------
echo "reviewer-ok"
run_parse --role reviewer "$REPORTS/reviewer-ok.md"
assert_exit "reviewer-ok --role reviewer: exit 0" 0
assert_jq "reviewer-ok: .mutation.killed, .survived and .invalid are numbers" '[.mutation.killed, .mutation.survived, .mutation.invalid] | map(type) == ["number","number","number"]'
assert_jq_exact "reviewer-ok: mutation counts are 2 0 1" '[.mutation.killed, .mutation.survived, .mutation.invalid]' '[2,0,1]'
assert_jq "reviewer-ok: .claim.command is non-empty" '(.claim.command | type) == "string" and (.claim.command | length) > 0'
assert_jq_exact "reviewer-ok: .claim.command has its backticks stripped" '.claim.command' '"node --test test/calc.test.js"'
assert_jq_exact "reviewer-ok: .claim.claim, .result and .matches" '[.claim.claim, .claim.result, .claim.matches]' '["node --test test/calc.test.js passes 3 tests","tests 3, pass 3, fail 0",true]'
assert_jq "reviewer-ok: .acceptance_map | length == 2" '.acceptance_map | length == 2'
assert_jq_exact "reviewer-ok: .acceptance_map[1] splits item and test" '.acceptance_map[1]' '{"item":"subtract(2, 5) returns -3","test":"test/calc.test.js::subtract(2, 5) returns -3"}'
assert_jq_exact "reviewer-ok: .status is clean" '.status' '"clean"'
assert_jq "reviewer-ok: .pr == null (no ## PR section)" '.pr == null'

# --- reviewer-skipped ------------------------------------------------------
echo "reviewer-skipped"
run_parse --role reviewer "$REPORTS/reviewer-skipped.md"
assert_exit "reviewer-skipped --role reviewer: exit 0" 0
assert_jq "reviewer-skipped: .mutation.skipped == true" '.mutation.skipped == true'
assert_jq "reviewer-skipped: .claim.skipped == true" '.claim.skipped == true'
assert_jq_exact "reviewer-skipped: an UNMAPPED item has test null" '.acceptance_map[1]' '{"item":"subtract(2, 5) returns -3","test":null}'
assert_jq_exact "reviewer-skipped: the Important finding is parsed" '.findings' '[{"severity":"Important","text":"subtract(2, 5) returns -3 has no test"}]'

# --- fixer-ok --------------------------------------------------------------
echo "fixer-ok"
run_parse --role fixer "$REPORTS/fixer-ok.md"
assert_exit "fixer-ok --role fixer: exit 0" 0
assert_jq "fixer-ok: .resolutions | length == 2" '.resolutions | length == 2'
assert_jq_exact "fixer-ok: a fixed resolution" '.resolutions[0]' '{"finding":"[Important] subtract(2, 5) returns -3 is unmapped","outcome":"fixed","why":null}'
assert_jq_exact "fixer-ok: a not-fixed resolution keeps its reason" '.resolutions[1]' '{"finding":"[Minor] calc.js has no header comment","outcome":"not fixed","why":"outside this card'"'"'s Acceptance"}'

# --- role requirements -----------------------------------------------------
echo "role requirements"
run_parse --role fixer "$REPORTS/implementor-ok.md"
assert_exit "implementor-ok --role fixer: exit 1" 1
assert_stderr_line "implementor-ok --role fixer: names ## Resolutions" "parse-report: role fixer requires ## Resolutions"

run_parse --role implementor "$REPORTS/reviewer-ok.md"
assert_exit "reviewer-ok --role implementor: exit 1" 1
assert_stderr_line "reviewer-ok --role implementor: names ## PR" "parse-report: role implementor requires ## PR"

# --- VERIFIED line ---------------------------------------------------------
echo "VERIFIED line"
run_parse "$REPORTS/no-verified.md"
assert_exit "no-verified: exit 1" 1
assert_stderr_contains "no-verified: stderr contains found 0" "found 0"
assert_stderr_line "no-verified: the whole message" "parse-report: expected exactly one VERIFIED: line, found 0"
assert_stdout_exact "no-verified: no JSON on stdout" ""

run_parse "$REPORTS/two-verified.md"
assert_exit "two-verified: exit 1" 1
assert_stderr_contains "two-verified: stderr contains found 2" "found 2"
assert_stdout_exact "two-verified: no JSON on stdout" ""

run_parse "$REPORTS/verified-no-number.md"
assert_exit "verified-no-number: exit 1" 1
assert_stderr_line "verified-no-number: names the VERIFIED shape" "parse-report: VERIFIED line needs a backticked command and an integer after ->"

run_parse "$REPORTS/verified-unicode-arrow.md"
assert_exit "verified-unicode-arrow: exit 0" 0
assert_jq_exact "verified-unicode-arrow: the number after the arrow" '.verified.number' '3'

# --- sections and status ---------------------------------------------------
echo "sections and status"
run_parse "$REPORTS/missing-for-the-card.md"
assert_exit "missing-for-the-card: exit 1" 1
assert_stderr_line "missing-for-the-card: names the section" "parse-report: missing section: ## For the card"

run_parse --role reviewer "$REPORTS/reviewer-missing-mutation.md"
assert_exit "reviewer-missing-mutation --role reviewer: exit 1" 1
assert_stderr_line "reviewer-missing-mutation --role reviewer: names ## Mutation" "parse-report: role reviewer requires ## Mutation"

run_parse "$REPORTS/reviewer-missing-mutation.md"
assert_exit "reviewer-missing-mutation without --role: exit 0" 0
assert_jq "reviewer-missing-mutation without --role: .mutation == null" '.mutation == null'

run_parse "$REPORTS/unknown-status.md"
assert_exit "unknown-status: exit 1" 1
assert_stderr_line "unknown-status: names the status" "parse-report: unknown status: finished"

# --- Out of scope and Bugs found (AC3.10) ----------------------------------
echo "Out of scope and Bugs found"
run_parse "$REPORTS/with-out-of-scope.md"
assert_exit "with-out-of-scope: exit 0" 0
assert_jq "with-out-of-scope: .out_of_scope | length == 2" '.out_of_scope | length == 2'
assert_jq "with-out-of-scope: .out_of_scope[0].title is non-empty" '(.out_of_scope[0].title | type) == "string" and (.out_of_scope[0].title | length) > 0'
assert_jq_exact "with-out-of-scope: .out_of_scope[0] splits title and detail" '.out_of_scope[0]' '{"title":"Add multiply","detail":"calc has no multiply; `grep -c multiply src/calc.js` should print 1"}'
assert_jq_exact "with-out-of-scope: .bugs == []" '.bugs' '[]'

run_parse "$REPORTS/with-bugs.md"
assert_exit "with-bugs: exit 0" 0
assert_jq "with-bugs: .bugs | length == 2" '.bugs | length == 2'
assert_jq "with-bugs: .bugs[0] has non-empty title, repro, expected and observed" '.bugs[0] | [.title, .repro, .expected, .observed] | all(type == "string" and length > 0)'
assert_jq_exact "with-bugs: .bugs[0].repro has its backticks stripped" '.bugs[0].repro' '"node -e \"console.log(require('"'"'./src/calc.js'"'"').add(1, 2, 3))\""'
assert_jq_exact "with-bugs: .bugs[0] title, expected and observed" '.bugs[0] | [.title, .expected, .observed]' '["add drops a third argument","6","3"]'
assert_jq_exact "with-bugs: .bugs[1].observed" '.bugs[1].observed' '"12"'
assert_jq_exact "with-bugs: .out_of_scope == []" '.out_of_scope' '[]'

run_parse "$REPORTS/bug-missing-repro.md"
assert_exit "bug-missing-repro: exit 1" 1
assert_stderr_contains "bug-missing-repro: stderr names the four parts" "bug entry needs title, repro, expected, observed"
assert_stderr_line "bug-missing-repro: the whole message" "parse-report: bug entry needs title, repro, expected, observed"

run_parse "$REPORTS/with-oos-and-bugs.md"
assert_exit "with-oos-and-bugs: exit 0" 0
assert_jq "with-oos-and-bugs: .out_of_scope | length == 1" '.out_of_scope | length == 1'
assert_jq "with-oos-and-bugs: .bugs | length == 1" '.bugs | length == 1'
assert_jq "with-oos-and-bugs: .out_of_scope[0].detail does not contain repro:" '(.out_of_scope[0].detail | type) == "string" and (.out_of_scope[0].detail | contains("repro:") | not)'
assert_jq_exact "with-oos-and-bugs: the bug is parsed" '.bugs[0].title' '"add drops a third argument"'

run_parse "$REPORTS/with-bugs-then-oos.md"
assert_exit "with-bugs-then-oos: exit 0 (Out of scope: ends the Bugs found list)" 0
assert_jq "with-bugs-then-oos: .bugs | length == 1" '.bugs | length == 1'
assert_jq_exact "with-bugs-then-oos: the Out of scope item is parsed" '.out_of_scope' '[{"title":"Add multiply","detail":"calc has no multiply; `grep -c multiply src/calc.js` should print 1"}]'

# --- findings counting -----------------------------------------------------
echo "findings counting"
run_parse "$REPORTS/findings-1-2-1.md"
assert_exit "findings-1-2-1: exit 0" 0
assert_jq_exact "findings-1-2-1: .counts" '.counts' '{"critical":1,"important":2,"minor":1}'
assert_jq_exact "findings-1-2-1: .findings[0]" '.findings[0]' '{"severity":"Critical","text":"subtract(2, 5) returns 3 instead of -3"}'
assert_jq "findings-1-2-1: four findings" '.findings | length == 4'

# --- Blocked by ------------------------------------------------------------
echo "Blocked by"
run_parse --role fixer "$REPORTS/fixer-blocked-by.md"
assert_exit "fixer-blocked-by --role fixer: exit 0" 0
assert_jq "fixer-blocked-by: .status == blocked" '.status == "blocked"'
assert_jq "fixer-blocked-by: .blocked_by == 41" '.blocked_by == 41'
assert_jq "fixer-blocked-by: .blocked_by is a number" '(.blocked_by | type) == "number"'
assert_jq_exact "fixer-blocked-by: .pr is 13" '.pr' '13'

# --- Findings shape (review cycle 1: C1) -----------------------------------
echo "Findings shape"
for v in double-space bold lowercase star no-text free-text; do
  run_parse "$REPORTS/findings-$v.md"
  assert_exit "findings-$v: exit 1" 1
  assert_stderr_contains "findings-$v: names the malformed finding line" "parse-report: malformed finding line: "
  assert_stdout_exact "findings-$v: no JSON on stdout" ""
done
run_parse "$REPORTS/findings-lowercase.md"
assert_stderr_line "findings-lowercase: quotes the line" "parse-report: malformed finding line: - [critical] subtract(2, 5) returns 3"

run_parse "$REPORTS/findings-empty.md"
assert_exit "findings-empty: exit 1" 1
assert_stderr_line "findings-empty: names the missing forms" 'parse-report: ## Findings needs "- none" or at least one "- [Critical|Important|Minor] <text>" line'

run_parse "$REPORTS/findings-none-plus-finding.md"
assert_exit "findings-none-plus-finding: exit 1" 1
assert_stderr_line "findings-none-plus-finding: names the mix" 'parse-report: ## Findings mixes "- none" with findings'

run_parse --role reviewer "$REPORTS/reviewer-clean-with-critical.md"
assert_exit "reviewer-clean-with-critical --role reviewer: exit 1" 1
assert_stderr_line "reviewer-clean-with-critical: names the contradiction" "parse-report: status clean needs zero Critical and Important findings, found 1"

run_parse --role reviewer "$REPORTS/reviewer-findings-with-zero.md"
assert_exit "reviewer-findings-with-zero --role reviewer: exit 1" 1
assert_stderr_line "reviewer-findings-with-zero: names the contradiction" "parse-report: status findings needs at least one Critical or Important finding"

run_parse --role reviewer "$REPORTS/reviewer-clean-minor-only.md"
assert_exit "reviewer-clean-minor-only --role reviewer: exit 0 (a Minor finding does not block clean)" 0
assert_jq_exact "reviewer-clean-minor-only: counts" '.counts' '{"critical":0,"important":0,"minor":1}'

# --- role section contents (review cycle 1: I1) ----------------------------
echo "role section contents"
run_parse --role implementor "$REPORTS/implementor-status-clean.md"
assert_exit "implementor-status-clean --role implementor: exit 1" 1
assert_stderr_line "implementor-status-clean: names the status" "parse-report: role implementor does not allow status: clean"
run_parse "$REPORTS/implementor-status-clean.md"
assert_exit "implementor-status-clean without --role: exit 0" 0

run_parse --role reviewer "$REPORTS/reviewer-status-done.md"
assert_exit "reviewer-status-done --role reviewer: exit 1" 1
assert_stderr_line "reviewer-status-done: names the status" "parse-report: role reviewer does not allow status: done"

run_parse --role fixer "$REPORTS/fixer-status-findings.md"
assert_exit "fixer-status-findings --role fixer: exit 1" 1
assert_stderr_line "fixer-status-findings: names the status" "parse-report: role fixer does not allow status: findings"

run_parse --role implementor "$REPORTS/implementor-pr-no-number.md"
assert_exit "implementor-pr-no-number --role implementor: exit 1" 1
assert_stderr_line "implementor-pr-no-number: names the PR number" "parse-report: role implementor requires a PR number (#<n>) in ## PR unless status is blocked"
run_parse "$REPORTS/implementor-pr-no-number.md"
assert_exit "implementor-pr-no-number without --role: exit 0" 0
assert_jq "implementor-pr-no-number without --role: .pr == null" '.pr == null'

run_parse --role implementor "$REPORTS/implementor-blocked-no-pr.md"
assert_exit "implementor-blocked-no-pr --role implementor: exit 0 (blocked may have no PR yet)" 0
assert_jq "implementor-blocked-no-pr: .pr == null and .blocked_by == 41" '.pr == null and .blocked_by == 41'

run_parse --role reviewer "$REPORTS/reviewer-mutation-commas.md"
assert_exit "reviewer-mutation-commas --role reviewer: exit 1" 1
assert_stderr_line "reviewer-mutation-commas: quotes the line" "parse-report: malformed ## Mutation line: killed: 2, survived: 0, invalid: 0"
assert_stderr_line "reviewer-mutation-commas: names the forms" 'parse-report: ## Mutation needs exactly one "killed: <n> survived: <n> invalid: <n>" or "skipped: review.mutation is off" line'
run_parse "$REPORTS/reviewer-mutation-commas.md"
assert_exit "reviewer-mutation-commas without --role: exit 1 (a present section is always checked)" 1

run_parse --role reviewer "$REPORTS/reviewer-mutation-skipped-other.md"
assert_exit "reviewer-mutation-skipped-other --role reviewer: exit 1" 1
assert_stderr_line "reviewer-mutation-skipped-other: quotes the line" "parse-report: malformed ## Mutation line: skipped: not configured"

run_parse --role reviewer "$REPORTS/reviewer-ok.md"
PREDATES_FILE="$(mktemp)"
sed -e '/^claim: /d' -e '/^command: /d' -e '/^result: /d' -e 's/^matches: yes$/skipped: the latest report predates the PR head/' "$REPORTS/reviewer-ok.md" > "$PREDATES_FILE"
run_parse --role reviewer "$PREDATES_FILE"
assert_exit "reviewer claim check 'skipped: the latest report predates the PR head' --role reviewer: exit 0" 0
assert_jq "reviewer claim check predates-head: .claim.skipped is true" '.claim.skipped == true'
sed -e 's/predates the PR head/predates something else/' "$PREDATES_FILE" > "$PREDATES_FILE.other"
run_parse --role reviewer "$PREDATES_FILE.other"
assert_exit "reviewer claim check with other skipped text: exit 1" 1
rm -f "$PREDATES_FILE" "$PREDATES_FILE.other"

run_parse --role reviewer "$REPORTS/reviewer-claim-free-text.md"
assert_exit "reviewer-claim-free-text --role reviewer: exit 1" 1
assert_stderr_line "reviewer-claim-free-text: quotes the line" "parse-report: malformed ## Claim check line: I re-ran node --test test/calc.test.js and it passed."
assert_stderr_line "reviewer-claim-free-text: names the forms" 'parse-report: ## Claim check needs one each of claim:, command:, result: and matches:, or only "skipped: review.verify_claim is off"'

run_parse --role reviewer "$REPORTS/reviewer-claim-matches-maybe.md"
assert_exit "reviewer-claim-matches-maybe --role reviewer: exit 1" 1
assert_stderr_line "reviewer-claim-matches-maybe: names matches" "parse-report: ## Claim check matches must be yes or no: probably"

run_parse --role reviewer "$REPORTS/reviewer-claim-command-unquoted.md"
assert_exit "reviewer-claim-command-unquoted --role reviewer: exit 1" 1
assert_stderr_line "reviewer-claim-command-unquoted: names command" "parse-report: ## Claim check command must be one backticked command: node --test test/calc.test.js"

run_parse --role reviewer "$REPORTS/reviewer-claim-missing-result.md"
assert_exit "reviewer-claim-missing-result --role reviewer: exit 1" 1
assert_stderr_line "reviewer-claim-missing-result: names the forms" 'parse-report: ## Claim check needs one each of claim:, command:, result: and matches:, or only "skipped: review.verify_claim is off"'

run_parse --role reviewer "$REPORTS/reviewer-amap-no-entries.md"
assert_exit "reviewer-amap-no-entries --role reviewer: exit 1" 1
assert_stderr_line "reviewer-amap-no-entries: quotes the line" "parse-report: malformed ## Acceptance map line: Both Acceptance items are mapped to tests."
assert_stderr_line "reviewer-amap-no-entries: needs an entry" "parse-report: role reviewer requires at least one ## Acceptance map entry"

run_parse --role reviewer "$REPORTS/reviewer-amap-no-arrow.md"
assert_exit "reviewer-amap-no-arrow --role reviewer: exit 1" 1
assert_stderr_line "reviewer-amap-no-arrow: quotes the line" "parse-report: malformed ## Acceptance map line: - subtract(5, 2) returns 3"

run_parse --role fixer "$REPORTS/fixer-resolution-bad-outcome.md"
assert_exit "fixer-resolution-bad-outcome --role fixer: exit 1" 1
assert_stderr_line "fixer-resolution-bad-outcome: quotes the line" "parse-report: malformed ## Resolutions line (want - <finding> :: fixed | not fixed: <why>): - [Important] subtract(2, 5) returns -3 is unmapped :: done"

run_parse --role fixer "$REPORTS/fixer-resolution-no-why.md"
assert_exit "fixer-resolution-no-why --role fixer: exit 1" 1
assert_stderr_contains "fixer-resolution-no-why: names the Resolutions line" "parse-report: malformed ## Resolutions line"

run_parse --role fixer "$REPORTS/fixer-resolutions-empty.md"
assert_exit "fixer-resolutions-empty --role fixer: exit 1" 1
assert_stderr_line "fixer-resolutions-empty: needs an entry" "parse-report: role fixer requires at least one ## Resolutions entry"

run_parse "$REPORTS/bug-repro-unquoted.md"
assert_exit "bug-repro-unquoted: exit 1" 1
assert_stderr_contains "bug-repro-unquoted: names the backticks" "parse-report: bug repro must be a backticked command: add drops a third argument"

# --- VERIFIED integer boundary (review cycle 1: M1) ------------------------
echo "VERIFIED integer boundary"
for v in trailing-letters decimal; do
  run_parse "$REPORTS/verified-$v.md"
  assert_exit "verified-$v: exit 1" 1
  assert_stderr_line "verified-$v: names the VERIFIED shape" "parse-report: VERIFIED line needs a backticked command and an integer after ->"
done
run_parse "$REPORTS/verified-number-at-end.md"
assert_exit "verified-number-at-end: exit 0" 0
assert_jq_exact "verified-number-at-end: .verified.number" '.verified.number' '3'

# --- Status lines and duplicate sections (review cycle 1: M2) --------------
echo "Status lines and duplicate sections"
run_parse "$REPORTS/status-extra-line.md"
assert_exit "status-extra-line: exit 1" 1
assert_stderr_line "status-extra-line: quotes the extra line" "parse-report: ## Status must be one line, extra line: Everything went fine."

run_parse "$REPORTS/duplicate-section.md"
assert_exit "duplicate-section: exit 1" 1
assert_stderr_line "duplicate-section: names the section" "parse-report: duplicate section: ## Findings"

# --- For the card sub-lists (review cycle 1: M3) ---------------------------
# Rule: a sub-list entry is a "- " line directly under its header or the
# previous entry. A blank line or a text line ends the list. A header with no
# entries is an error, and so is a "- " line (indented or not) that follows a
# list only after a blank line, or an indented "  - " line inside a list:
# either would otherwise be silently dropped.
echo "For the card sub-lists"
run_parse "$REPORTS/oos-empty-list.md"
assert_exit "oos-empty-list: exit 1" 1
assert_stderr_line "oos-empty-list: names the empty list" "parse-report: empty sub-list: Out of scope:"
assert_stderr_contains "oos-empty-list: the entry after the blank line is stray" "parse-report: stray list line in ## For the card"

run_parse "$REPORTS/bugs-empty-list.md"
assert_exit "bugs-empty-list: exit 1" 1
assert_stderr_line "bugs-empty-list: names the empty list" "parse-report: empty sub-list: Bugs found:"

run_parse "$REPORTS/oos-no-separator.md"
assert_exit "oos-no-separator: exit 1" 1
assert_stderr_line "oos-no-separator: quotes the entry" "parse-report: out of scope entry needs <title> :: <detail>: Add multiply, calc has no multiply"

run_parse "$REPORTS/oos-no-check.md"
assert_exit "oos-no-check: exit 1" 1
assert_stderr_line "oos-no-check: asks for a backticked check command" "parse-report: out of scope entry needs a backticked check command or the words no testable check: Add multiply :: calc has no multiply; a later card could add it"

run_parse "$REPORTS/oos-blank-backticks.md"
assert_exit "oos-blank-backticks: exit 1 (a blank span is not a command)" 1

INV_DIR="$(mktemp -d)"
sed "s/run \` \` to see/run \`$(printf '\302\240')\` to see/" "$REPORTS/oos-blank-backticks.md" > "$INV_DIR/oos-nbsp-span.md"
sed "s/run \` \` to see/run \`$(printf '\342\200\213')\` to see/" "$REPORTS/oos-blank-backticks.md" > "$INV_DIR/oos-zwsp-span.md"
run_parse "$INV_DIR/oos-nbsp-span.md"
assert_exit "oos-nbsp-span: exit 1 (a span holding only U+00A0 is blank)" 1
assert_stderr_line "oos-nbsp-span: names the check-command error" "parse-report: out of scope entry needs a backticked check command or the words no testable check: Add multiply :: calc has no multiply; run \`$(printf '\302\240')\` to see"

run_parse "$INV_DIR/oos-zwsp-span.md"
assert_exit "oos-zwsp-span: exit 1 (a span holding only U+200B is blank)" 1
assert_stderr_line "oos-zwsp-span: names the check-command error" "parse-report: out of scope entry needs a backticked check command or the words no testable check: Add multiply :: calc has no multiply; run \`$(printf '\342\200\213')\` to see"

rm -rf "$INV_DIR"

run_parse "$REPORTS/oos-checkout-word.md"
assert_exit "oos-checkout-word: exit 1 (no testable checkout is not the escape words)" 1

run_parse "$REPORTS/oos-stray-backtick.md"
assert_exit "oos-stray-backtick: exit 1 (an odd number of backticks pairs no span)" 1

run_parse "$REPORTS/oos-double-backtick.md"
assert_exit "oos-double-backtick: exit 1 (a double-backtick span is not a single span)" 1

run_parse "$REPORTS/oos-between-spans.md"
assert_exit "oos-between-spans: exit 0 (the blank span is skipped, make test is the command)" 0

run_parse "$REPORTS/oos-with-check.md"
assert_exit "oos-with-check: exit 0" 0
assert_jq "oos-with-check: one Out of scope item" '.out_of_scope | length == 1'

run_parse "$REPORTS/oos-no-testable-check.md"
assert_exit "oos-no-testable-check: exit 0 (the escape words are accepted)" 0
assert_jq "oos-no-testable-check: one Out of scope item" '.out_of_scope | length == 1'

run_parse "$REPORTS/oos-entry-after-blank.md"
assert_exit "oos-entry-after-blank: exit 1" 1
assert_stderr_line "oos-entry-after-blank: quotes the stray line" "parse-report: stray list line in ## For the card (sub-list entries follow their header or the previous entry directly, unindented): - Document calc :: the README does not list the exported functions"

run_parse "$REPORTS/bugs-indented-entry.md"
assert_exit "bugs-indented-entry: exit 1" 1
assert_stderr_contains "bugs-indented-entry: the indented entry is stray" "parse-report: stray list line in ## For the card"
assert_stderr_line "bugs-indented-entry: the list is then empty" "parse-report: empty sub-list: Bugs found:"

run_parse "$REPORTS/card-free-bullets.md"
assert_exit "card-free-bullets: exit 0 (bullets under a text line are free text)" 0
assert_jq_exact "card-free-bullets: one Out of scope item" '.out_of_scope' '[{"title":"Add multiply","detail":"calc has no multiply; `grep -c multiply src/calc.js` should print 1"}]'

# --- Resolutions separators (review cycle 1: M4) ---------------------------
echo "Resolutions separators"
run_parse --role fixer "$REPORTS/fixer-resolution-separators.md"
assert_exit "fixer-resolution-separators --role fixer: exit 0" 0
assert_jq_exact "fixer-resolution-separators: a finding holding ' :: '" '.resolutions[0]' '{"finding":"[Important] subtract(2, 5) :: returns -3 is unmapped","outcome":"fixed","why":null}'
assert_jq_exact "fixer-resolution-separators: a why holding ' :: '" '.resolutions[1]' '{"finding":"[Minor] calc.js has no header comment","outcome":"not fixed","why":"needs #41 :: tracked separately"}'

# --- whitespace variants (review cycle 1: M5) ------------------------------
echo "whitespace variants"
CRLF_DIR="$(mktemp -d)"
awk '{ printf "%s\r\n", $0 }' "$REPORTS/implementor-ok.md" > "$CRLF_DIR/implementor-crlf.md"
awk '{ printf "%s\r\n", $0 }' "$REPORTS/reviewer-ok.md" > "$CRLF_DIR/reviewer-crlf.md"
run_parse --role implementor "$CRLF_DIR/implementor-crlf.md"
assert_exit "implementor-crlf --role implementor: exit 0" 0
assert_jq_exact "implementor-crlf: status, pr, verified number" '[.status, .pr, .verified.number, .verified.command]' '["done",12,3,"node --test test/calc.test.js"]'
assert_jq "implementor-crlf: no carriage return in for_the_card" '.for_the_card | contains("\r") | not'
run_parse --role reviewer "$CRLF_DIR/reviewer-crlf.md"
assert_exit "reviewer-crlf --role reviewer: exit 0" 0
assert_jq_exact "reviewer-crlf: mutation and claim" '[.mutation.killed, .claim.matches, .claim.command]' '[2,true,"node --test test/calc.test.js"]'
rm -rf "$CRLF_DIR"

run_parse --role implementor "$REPORTS/padded-headings.md"
assert_exit "padded-headings --role implementor: exit 0" 0
assert_jq_exact "padded-headings: status, pr, finding" '[.status, .pr, .counts.minor]' '["done",12,1]'

run_parse --role implementor "$REPORTS/tabs.md"
assert_exit "tabs --role implementor: exit 0" 0
assert_jq_exact "tabs: finding, out of scope, verified" '[.findings[0].severity, .out_of_scope[0].title, .verified.number]' '["Important","Add multiply",3]'

# --- usage -----------------------------------------------------------------
echo "usage"
run_parse "$REPORTS/does-not-exist.md"
assert_exit "missing file: exit 2" 2
assert_stderr_contains "missing file: names the file" "does-not-exist.md"

run_parse --role manager "$REPORTS/implementor-ok.md"
assert_exit "unknown role: exit 2" 2

run_parse
assert_exit "no arguments: exit 2" 2
assert_stderr_contains "no arguments: prints usage" "usage: parse-report.sh"

# --- acceptance map items may contain " -> " (split on the last arrow) -----
echo "reviewer-amap-arrow-in-item"
run_parse --role reviewer "$REPORTS/reviewer-amap-arrow-in-item.md"
assert_exit "reviewer-amap-arrow-in-item --role reviewer: exit 0" 0
assert_jq_exact "reviewer-amap-arrow-in-item: item keeps its arrow" '.acceptance_map[0].item' '"f(x) -> y is returned"'
assert_jq_exact "reviewer-amap-arrow-in-item: test is the last arrow's target" '.acceptance_map[0].test' '"test/a.test.js::t"'

# --- Acceptance items no test can map to ---------------------------------------
echo "reviewer-amap-checked"
run_parse --role reviewer "$REPORTS/reviewer-amap-checked.md"
assert_exit "reviewer-amap-checked --role reviewer: exit 0" 0
assert_jq_exact "reviewer-amap-checked: a test entry keeps its shape" '.acceptance_map[0]' '{"item":"subtract(5, 2) returns 3","test":"test/calc.test.js::subtract(5, 2) returns 3"}'
assert_jq_exact "reviewer-amap-checked: CHECKED has no test and names the command" '.acceptance_map[1]' '{"item":"npm run typecheck exits 0","test":null,"command":"npm run typecheck"}'
assert_jq_exact "reviewer-amap-checked: NOT_APPLICABLE has no test and gives the reason" '.acceptance_map[2]' '{"item":"If the fix needs a schema change, it comes with a migration","test":null,"not_applicable":"the diff changes no schema file"}'

run_parse --role reviewer "$REPORTS/reviewer-amap-checked-no-backticks.md"
assert_exit "reviewer-amap-checked-no-backticks: exit 1" 1
assert_stderr_line "reviewer-amap-checked-no-backticks: quotes the line" "parse-report: malformed ## Acceptance map line: - npm run typecheck exits 0 -> CHECKED: npm run typecheck::ran"

run_parse --role reviewer "$REPORTS/reviewer-amap-not-applicable-empty.md"
assert_exit "reviewer-amap-not-applicable-empty: exit 1" 1
assert_stderr_line "reviewer-amap-not-applicable-empty: quotes the line" "parse-report: malformed ## Acceptance map line: - If the fix needs a schema change, it comes with a migration -> NOT_APPLICABLE:"

run_parse --role reviewer "$REPORTS/reviewer-amap-arrow-in-check.md"
assert_exit "reviewer-amap-arrow-in-check: exit 0" 0
assert_jq_exact "reviewer-amap-arrow-in-check: an arrow in the command is not a test mapping" '.acceptance_map[0]' '{"item":"the item","test":null,"command":"grep a -> b::c"}'
assert_jq_exact "reviewer-amap-arrow-in-check: an arrow in the reason is not a test mapping" '.acceptance_map[1]' '{"item":"the other item","test":null,"not_applicable":"no a -> b::c"}'

run_parse --role reviewer "$REPORTS/reviewer-amap-checked-blank.md"
assert_exit "reviewer-amap-checked-blank: exit 1" 1
assert_stderr_contains "reviewer-amap-checked-blank: names the line" "malformed ## Acceptance map line"

run_parse --role reviewer "$REPORTS/reviewer-amap-checked-lowercase.md"
assert_exit "reviewer-amap-checked-lowercase: exit 1" 1
assert_stderr_contains "reviewer-amap-checked-lowercase: names the line" "malformed ## Acceptance map line"

# --- an indented finding line is malformed ------------------------------------
echo "findings-indented"
run_parse "$REPORTS/findings-indented.md"
assert_exit "findings-indented: exit 1" 1
assert_stderr_contains "findings-indented: names the malformed line" "malformed finding line"

# --- not_reproducible: a fixer status; the other roles reject it ---------------
echo "not-reproducible"
NR_DIR="$(mktemp -d)"
trap 'rm -rf "$NR_DIR"' EXIT
sed 's/^done$/not_reproducible/' "$REPORTS/fixer-ok.md" > "$NR_DIR/fixer-not-reproducible.md"
sed 's/^clean$/not_reproducible/' "$REPORTS/reviewer-ok.md" > "$NR_DIR/reviewer-not-reproducible.md"
sed 's/^done$/not_reproducible/' "$REPORTS/implementor-ok.md" > "$NR_DIR/implementor-not-reproducible.md"

run_parse --role fixer "$NR_DIR/fixer-not-reproducible.md"
assert_exit "fixer report with status not_reproducible is accepted: exit 0" 0
assert_jq_exact "fixer not_reproducible: .status" '.status' '"not_reproducible"'

run_parse --role reviewer "$NR_DIR/reviewer-not-reproducible.md"
assert_exit "reviewer report with status not_reproducible is rejected: exit 1" 1
assert_stderr_line "reviewer not_reproducible: names the status" "parse-report: role reviewer does not allow status: not_reproducible"

run_parse --role implementor "$NR_DIR/implementor-not-reproducible.md"
assert_exit "implementor report with status not_reproducible is rejected: exit 1" 1
assert_stderr_line "implementor not_reproducible: names the status" "parse-report: role implementor does not allow status: not_reproducible"

run_parse "$NR_DIR/fixer-not-reproducible.md"
assert_exit "not_reproducible without --role: exit 0" 0

# Valid only with no commits since the reviewed head
run_parse --role fixer --commits-since-review 0 "$NR_DIR/fixer-not-reproducible.md"
assert_exit "fixer not_reproducible with 0 commits since the reviewed head: exit 0" 0
run_parse --role fixer --commits-since-review 2 "$NR_DIR/fixer-not-reproducible.md"
assert_exit "fixer not_reproducible with 2 commits since the reviewed head: exit 1" 1
assert_stderr_line "fixer not_reproducible with commits: names the rule" "parse-report: status not_reproducible needs no commits since the reviewed head, found 2"
run_parse --role fixer --commits-since-review 2 "$REPORTS/fixer-ok.md"
assert_exit "a done fixer report with commits since the reviewed head: exit 0" 0

# --- stage-reviewer role -----------------------------------------------------
echo "stage-reviewer"
run_parse --role stage-reviewer "$REPORTS/stage-reviewer-ok.md"
assert_exit "stage-reviewer-ok: exit 0" 0
assert_jq "stage-reviewer-ok: acceptance_map null" '.acceptance_map == null'
run_parse --role stage-reviewer "$REPORTS/stage-reviewer-findings.md"
assert_exit "stage-reviewer-findings: exit 0" 0
assert_jq "stage-reviewer-findings: counts" '.counts.important == 1'
run_parse --role stage-reviewer "$REPORTS/stage-reviewer-clean-with-critical.md"
assert_exit "stage-reviewer clean+critical: exit 1" 1
assert_stderr_line "stage-reviewer clean+critical: message" "parse-report: status clean needs zero Critical and Important findings, found 1"
run_parse --role stage-reviewer "$REPORTS/stage-reviewer-done.md"
assert_stderr_line "stage-reviewer done: not allowed" "parse-report: role stage-reviewer does not allow status: done"
run_parse --role stage-reviewer "$REPORTS/reviewer-missing-mutation.md"
assert_exit "stage-reviewer: a full reviewer report without Mutation passes" 0
run_parse --role nope "$REPORTS/stage-reviewer-ok.md"
assert_stderr_line "usage names the role" "parse-report: usage: parse-report.sh [--role implementor|reviewer|fixer|stage-reviewer|merger|checker|architect] [--mode after_merge|refusal|check|draft|record] [--commits-since-review <n>] <file>"

# --- merger role -------------------------------------------------------------
echo "merger"
for pair in after-merge-done:after_merge:done after-merge-attention:after_merge:attention \
            refusal-retry:refusal:retry refusal-fix:refusal:fix refusal-attention:refusal:attention; do
  name="${pair%%:*}"; rest="${pair#*:}"; mode="${rest%%:*}"; want="${rest#*:}"
  run_parse --role merger --mode "$mode" "$REPORTS/merger-$name.md"
  assert_exit "merger $name ($mode): exit 0" 0
  assert_jq "merger $name: status $want" ".status == \"$want\" and .verified.number == 1"
done
run_parse --role merger --mode after_merge "$REPORTS/merger-after-merge-fix.md"
assert_exit "merger fix in an after_merge report: exit 1" 1
assert_stderr_line "merger fix in after_merge: message" "parse-report: role merger does not allow status: fix in mode after_merge"
run_parse --role merger --mode refusal "$REPORTS/merger-refusal-done.md"
assert_exit "merger done in a refusal report: exit 1" 1
assert_stderr_line "merger done in refusal: message" "parse-report: role merger does not allow status: done in mode refusal"
run_parse --role merger --mode after_merge "$REPORTS/merger-refusal-retry.md"
assert_stderr_line "merger retry in after_merge: message" "parse-report: role merger does not allow status: retry in mode after_merge"
run_parse --role merger --mode refusal "$REPORTS/merger-clean.md"
assert_exit "merger clean in a refusal report: exit 1" 1
assert_stderr_line "merger clean in refusal: message" "parse-report: role merger does not allow status: clean in mode refusal"
run_parse --role merger --mode after_merge "$REPORTS/merger-clean.md"
assert_exit "merger clean in an after_merge report: exit 1" 1
assert_stderr_line "merger clean in after_merge: message" "parse-report: role merger does not allow status: clean in mode after_merge"
run_parse --role merger --mode refusal "$REPORTS/merger-bad-status.md"
assert_exit "merger unknown status: exit 1" 1
assert_stderr_line "merger unknown status: message" "parse-report: unknown status: merged"
run_parse --role merger --mode refusal "$REPORTS/merger-no-verified.md"
assert_stderr_line "merger without VERIFIED: message" "parse-report: expected exactly one VERIFIED: line, found 0"
run_parse --role merger "$REPORTS/merger-after-merge-done.md"
assert_exit "merger without --mode: exit 2" 2
run_parse --role merger --mode sideways "$REPORTS/merger-after-merge-done.md"
assert_exit "merger with an unknown mode: exit 2" 2
run_parse --role fixer "$REPORTS/merger-refusal-fix.md"
assert_exit "fix status for the fixer role: exit 1" 1
assert_stderr_line "fixer fix: reported once as a role error" "parse-report: role fixer does not allow status: fix"
if [ "$(printf '%s\n' "$LAST_ERR" | grep -c 'status')" = 1 ]; then pass "fixer fix: one status line"; else fail "fixer fix: one status line" "$LAST_ERR"; fi
run_parse "$REPORTS/merger-refusal-fix.md"
assert_stderr_line "no role, fix: unknown status" "parse-report: unknown status: fix"
run_parse --role reviewer --mode refusal "$REPORTS/reviewer-ok.md"
assert_exit "--mode with another role: exit 2" 2

# --- merger acceptance: statuses per mode ------------------------------------
echo "merger acceptance"
for s in retry fix attention; do
  run_parse --role merger --mode refusal "$REPORTS/merger-refusal-$s.md"
  assert_exit "acceptance: refusal mode accepts $s" 0
  assert_jq "acceptance: refusal mode reports $s" ".status == \"$s\""
done
for s in done attention; do
  run_parse --role merger --mode after_merge "$REPORTS/merger-after-merge-$s.md"
  assert_exit "acceptance: after_merge mode accepts $s" 0
  assert_jq "acceptance: after_merge mode reports $s" ".status == \"$s\""
done
run_parse --role merger --mode after_merge "$REPORTS/merger-after-merge-fix.md"
assert_exit "acceptance: after_merge mode rejects fix" 1

# --- checker role ------------------------------------------------------------
echo "checker"
for s in go needs built stale; do
  run_parse --role checker --mode check "$REPORTS/checker-$s.md"
  assert_exit "checker check mode accepts $s" 0
  assert_jq "checker check mode reports $s" ".status == \"$s\""
done
for s in duplicate fixed drafted; do
  run_parse --role checker --mode draft "$REPORTS/checker-$s.md"
  assert_exit "checker draft mode accepts $s" 0
  assert_jq "checker draft mode reports $s" ".status == \"$s\""
done
run_parse --role checker --mode check "$REPORTS/checker-needs.md"
assert_jq "checker needs: card is the number 40" '.card == 40 and (.card | type) == "number"'
run_parse --role checker --mode draft "$REPORTS/checker-duplicate.md"
assert_jq "checker duplicate: card is the number 12" '.card == 12 and (.card | type) == "number"'
run_parse --role checker --mode check "$REPORTS/checker-built.md"
assert_jq "checker built: evidence carries item, command and output" '.evidence == [{item: 1, command: "bash plugins/fleet-board/tests/test-premise.sh", output: "failed: 0"}, {item: 2, command: "grep -c checker plugins/fleet-board/scripts/parse-report.sh", output: "4"}]'
run_parse --role checker --mode check "$REPORTS/checker-stale.md"
assert_jq "checker stale: summary and proposal with scope and acceptance" '.summary == "plugins/fleet-board/scripts/premise.sh now owns the stamp." and (.proposal.scope | contains("plugins/fleet-board/scripts/premise.sh")) and .proposal.acceptance == ["stamp writes the head", "stamp refuses a missing card"]'
run_parse --role checker --mode check "$REPORTS/checker-stale-no-proposal.md"
assert_exit "checker stale without proposal: exit 0" 0
assert_jq "checker stale without proposal: proposal null" '.proposal == null and .summary == "The script moved."'
run_parse --role checker --mode draft "$REPORTS/checker-drafted.md"
assert_jq "checker drafted: why, proposal and repro" '.why == "The stamp is lost on a move." and (.proposal.scope | contains("premise.sh")) and .proposal.acceptance == ["stamp survives a move", "stamp is read back"] and .repro == {command: "bash plugins/fleet-board/tests/test-premise.sh", result: "failed", output: "1 case failed"}'
run_parse --role checker --mode draft "$REPORTS/checker-drafted-no-repro.md"
assert_jq "checker drafted without repro: repro null" '.repro == null'
run_parse --role checker --mode draft "$REPORTS/checker-fixed.md"
assert_jq "checker fixed: evidence carries command and output" '.evidence == [{command: "bash plugins/fleet-board/tests/test-premise.sh", output: "failed: 0"}]'

run_parse --role checker "$REPORTS/checker-go.md"
assert_exit "checker without --mode: exit 2" 2
run_parse --role checker --mode sideways "$REPORTS/checker-go.md"
assert_exit "checker with an unknown mode: exit 2" 2
run_parse --role checker --mode check "$REPORTS/checker-drafted.md"
assert_exit "checker drafted in mode check: exit 1" 1
assert_stderr_line "checker drafted in mode check: message" "parse-report: checker status drafted is not allowed in mode check"
run_parse --role checker --mode draft "$REPORTS/checker-go.md"
assert_stderr_line "checker go in mode draft: message" "parse-report: checker status go is not allowed in mode draft"
run_parse --role checker --mode check "$REPORTS/checker-clean.md"
assert_exit "checker clean: exit 1" 1
run_parse --role checker --mode draft "$REPORTS/checker-clean.md"
assert_exit "checker clean in draft mode: exit 1" 1
run_parse --role checker --mode check "$REPORTS/checker-needs-two-cards.md"
assert_exit "checker needs with two cards: exit 1" 1
assert_stderr_line "checker needs with two cards: message" "parse-report: ## Card must hold exactly one card number (#<n>)"
run_parse --role checker --mode check "$REPORTS/checker-stale-one-section.md"
assert_exit "checker stale with one proposed section: exit 1" 1
assert_stderr_line "checker stale with one proposed section: message" "parse-report: ## Proposed scope and ## Proposed acceptance must both be present or both absent"
run_parse --role checker --mode check "$REPORTS/checker-stale-no-path.md"
assert_exit "checker stale scope without a path: exit 1" 1
assert_stderr_line "checker stale scope without a path: message" "parse-report: ## Proposed scope names no repository path"
run_parse --role checker --mode check "$REPORTS/checker-stale-no-bullet.md"
assert_stderr_line "checker stale acceptance without a bullet: message" "parse-report: ## Proposed acceptance has no bullet"
run_parse --role checker --mode check "$REPORTS/checker-built-empty-evidence.md"
assert_exit "checker built with empty evidence: exit 1" 1
assert_stderr_line "checker built with empty evidence: message" "parse-report: ## Evidence has no entry"
run_parse --role checker --mode check "$REPORTS/checker-built-bad-item.md"
assert_exit "checker built evidence not a number: exit 1" 1
assert_stderr_line "checker built evidence not a number: message" "parse-report: ## Evidence item must be an acceptance item number"
run_parse --role checker --mode check "$REPORTS/checker-stale-no-what-changed.md"
assert_exit "checker stale without ## What changed: exit 1" 1
assert_stderr_line "checker stale without ## What changed: message" "parse-report: checker report needs ## What changed for status stale"
run_parse --role reviewer --mode check "$REPORTS/reviewer-ok.md"
assert_exit "--mode check with --role reviewer: exit 2" 2
assert_stderr_line "--mode check with --role reviewer: message" "parse-report: --mode applies only to --role merger"

# --- Acceptance map: a DOCS <path> mapping covers an item with no test ------
echo "reviewer-amap-docs"
docs_report() {
  local f="$1" status="$2"; shift 2
  { printf '## Status\n%s\n\n## Findings\n- none\n\n## For the card\nDocs mapping.\n\n## Acceptance map\n' "$status"
    printf '%s\n' "$@"
    printf '\n## Mutation\nkilled: 0 survived: 0 invalid: 0\n\n## Claim check\nskipped: review.verify_claim is off\n\nVERIFIED: `bash t.sh` -> 1 tests passed\n'
  } >"$f"
}
DOCS_TMP="$(mktemp -d)"
docs_report "$DOCS_TMP/ok.md" clean \
  "- subtract(5, 2) returns 3 -> test/calc.test.js::subtract(5, 2) returns 3" \
  "- the README documents the flag -> DOCS README.md"
run_parse --role reviewer "$DOCS_TMP/ok.md"
assert_exit "reviewer-amap-docs: a DOCS mapping next to a test mapping, status clean: exit 0" 0
assert_jq_exact "reviewer-amap-docs: DOCS has no test and names the path" '.acceptance_map[1]' '{"item":"the README documents the flag","test":null,"docs":"README.md"}'

docs_report "$DOCS_TMP/only.md" clean "- the README documents the flag -> DOCS docs/readme.md"
run_parse --role reviewer "$DOCS_TMP/only.md"
assert_exit "reviewer-amap-docs: a clean report whose only mapping is DOCS: exit 0" 0

docs_report "$DOCS_TMP/nopath.md" clean "- the README documents the flag -> DOCS"
run_parse --role reviewer "$DOCS_TMP/nopath.md"
assert_exit "reviewer-amap-docs: DOCS without a path: exit 1" 1
assert_stderr_line "reviewer-amap-docs: DOCS without a path quotes the line" "parse-report: malformed ## Acceptance map line: - the README documents the flag -> DOCS"

docs_report "$DOCS_TMP/lower.md" clean "- the README documents the flag -> docs README.md"
run_parse --role reviewer "$DOCS_TMP/lower.md"
assert_exit "reviewer-amap-docs: lowercase docs keyword is neither a test nor a docs mapping: exit 1" 1

docs_report "$DOCS_TMP/neither.md" clean "- the README documents the flag -> README.md"
run_parse --role reviewer "$DOCS_TMP/neither.md"
assert_exit "reviewer-amap-docs: a line that maps to neither a test nor a doc: exit 1" 1

# --- architect role (the record report) --------------------------------------
echo "architect"
run_parse --role architect --mode record "$REPORTS/architect-recorded.md"
assert_exit "architect recorded: exit 0" 0
if [ -z "$LAST_ERR" ]; then pass "architect recorded: stderr empty"; else fail "architect recorded: stderr empty" "$LAST_ERR"; fi
assert_jq "architect recorded: status" '.status == "recorded"'
assert_jq "architect recorded: built" '.built == "The epic record and epic.sh, with create, read and list."'
assert_jq "architect recorded: decisions" '.decisions == ["ids are allocated under a lock", "complete is derived, never stored"]'
assert_jq "architect recorded: departures" '.departures == ["list reads the cards once per epic"]'
assert_jq "architect recorded: design revised" '.design == "revised"'
assert_jq "architect recorded: intent holds is null" '.intent == null and has("intent")'
assert_jq "architect recorded: affects C12, #14" '.affects == [12, 14] and (.affects[0] | type) == "number"'
assert_jq "architect recorded: common keys kept" '.findings == [] and .verified.number == 101'

run_parse --role architect --mode record "$REPORTS/architect-no-change.md"
assert_exit "architect no_change: exit 0" 0
assert_jq "architect no_change: empty lists, unchanged design" '.status == "no_change" and .decisions == [] and .departures == [] and .design == "unchanged" and .affects == [] and .intent == null'

run_parse --role architect --mode record "$REPORTS/architect-intent.md"
assert_exit "architect intent paragraph: exit 0" 0
assert_jq "architect intent paragraph: intent is the text" '.intent == "The epic should also cover the board page, which the intent leaves out."'

run_parse --role architect --mode record "$REPORTS/architect-bad-status.md"
assert_exit "architect with a reviewer status: exit 1" 1
assert_stderr_line "architect with a reviewer status: message" "parse-report: architect status clean is not allowed in mode record"
run_parse --role architect --mode record "$REPORTS/architect-no-built.md"
assert_exit "architect without ## Built: exit 1" 1
assert_stderr_line "architect without ## Built: message" "parse-report: architect report needs ## Built"
run_parse --role architect --mode record "$REPORTS/architect-empty-built.md"
assert_exit "architect with an empty ## Built: exit 1" 1
assert_stderr_line "architect with an empty ## Built: message" "parse-report: architect report needs ## Built"
run_parse --role architect --mode record "$REPORTS/architect-bad-design.md"
assert_exit "architect design rewritten: exit 1" 1
assert_stderr_line "architect design rewritten: message" "parse-report: ## Design must be revised or unchanged"
run_parse --role architect --mode record "$REPORTS/architect-bad-affects.md"
assert_exit "architect affects with prose: exit 1" 1
assert_stderr_line "architect affects with prose: message" "parse-report: ## Affects must list cards (C<n> or #<n>) or none"
run_parse --role architect --mode record "$REPORTS/architect-bad-decisions.md"
assert_exit "architect decisions with a prose line: exit 1" 1
assert_stderr_line "architect decisions with a prose line: message" "parse-report: ## Decisions must be bullets or none"
for f in no-change-carries no-change-revised no-change-affects; do
  run_parse --role architect --mode record "$REPORTS/architect-$f.md"
  assert_exit "architect $f: exit 1" 1
  assert_stderr_line "architect $f: message" "parse-report: architect status no_change cannot carry decisions, departures, a revised design or affected cards"
done


# review round 1: rules the first fixtures left unpinned
run_parse --role architect --mode record "$REPORTS/architect-no-change-departs.md"
assert_exit "architect no_change with a departure: exit 1" 1
assert_stderr_line "architect no_change with a departure: message" "parse-report: architect status no_change cannot carry decisions, departures, a revised design or affected cards"
run_parse --role architect --mode record "$REPORTS/architect-bad-departures.md"
assert_exit "architect departures with a prose line: exit 1" 1
assert_stderr_line "architect departures with a prose line: message" "parse-report: ## Departures must be bullets or none"
for f in affects-leading-zero affects-zero; do
  run_parse --role architect --mode record "$REPORTS/architect-$f.md"
  assert_exit "architect $f: exit 1" 1
  assert_stderr_line "architect $f: message" "parse-report: ## Affects must list cards (C<n> or #<n>) or none"
done
run_parse --role architect --mode record "$REPORTS/architect-affects-unsorted.md"
assert_jq "architect affects unsorted with a repeat: sorted and distinct" '.affects == [12, 14]'
run_parse --role architect --mode record "$REPORTS/architect-none-mixed.md"
assert_exit "architect none mixed with bullets: exit 1" 1
assert_stderr_line "architect none mixed with bullets: message" "parse-report: ## Decisions must be bullets or none"
run_parse --role architect --mode record "$REPORTS/architect-dash-none.md"
assert_exit "architect - none alone means none: exit 0" 0
assert_jq "architect - none alone means none: empty lists" '.decisions == [] and .departures == []'
run_parse --role architect --mode record "$REPORTS/architect-dash-none-mixed.md"
assert_exit "architect - none mixed with bullets: exit 1" 1
assert_stderr_line "architect - none mixed with bullets: message" "parse-report: ## Decisions must be bullets or none"
run_parse --role architect --mode record "$REPORTS/architect-intent-holds-dot.md"
assert_jq "architect intent Holds. reads as holds" '.intent == null'
run_parse --role architect "$REPORTS/architect-recorded.md"
assert_exit "architect without --mode: exit 2" 2
run_parse --role architect --mode check "$REPORTS/architect-recorded.md"
assert_exit "architect with mode check: exit 2" 2
run_parse --role checker --mode record "$REPORTS/checker-go.md"
assert_exit "checker with mode record: exit 2" 2
run_parse --role checker --mode check "$REPORTS/architect-recorded.md"
assert_exit "checker rejects an architect status: exit 1" 1
run_parse "$REPORTS/architect-recorded.md"
assert_exit "no role rejects an architect status: exit 1" 1
run_parse --role checker --mode check "$REPORTS/checker-go.md"
assert_jq "checker JSON has no architect keys" 'has("built") or has("affects") | not'

rm -rf "$DOCS_TMP"

echo "-----------------------------------"
printf 'passed: %d   failed: %d\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
