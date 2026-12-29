#!/usr/bin/env bash
# tick-plan.sh - decides one step for every card on the board (the tick plan).
#
# Usage: tick-plan.sh                 (run inside the repo)
#        tick-plan.sh --candidates    (read-only eligibility snapshot for supervisor admission)
#        tick-plan.sh --candidates --card <n> (the same row for one card, read alone; never plans start)
#        tick-plan.sh --settle-merge <n>... (settle mode for merge-reviewed.sh, below)
#
# Epics: with epics.record true and <board.dir>/epics present, every card epic.sh pending lists (a Done child
# of an epic with a pr_url and no log line) gets one more row, action record_epic, reason "merged child of
# E<id> is not recorded", state done, epic <id> and pr_url, in the plan, --candidates and --candidates --card <n>
# (only that card's). epic.sh pending runs at most once per plan and never in --settle-merge; a failure plans
# nothing for epics and adds one warning. No Done column is listed and no Done card's note is read for it.
#
# Lists the ready, in_progress, in_review, review_<name> (one per configured
# review stage, in config order) and blocked columns, reads each card
# once (board-read.sh; the manager note is parsed from that read with
# note.sh parse), makes the PR lookups the decision needs, and prints:
#
#   {"dispatchable": bool, "warnings": [..], "cards": [
#     {"number", "title", "state", "action", "reason", "branch", "worktree", "pr",
#      "head_sha", "round", "models": {"implementor","reviewer","fixer"}, "escalated",
#      "needs_human_qa": bool|null, "stage": object|null,
#      "comment_needed": bool|null, "stack": object|null}]}
#
# stage is the config's stage object whole (as config.sh prints it: name,
# agent, provider, model, paths, label, advisory, max_rounds, brief,
# timeout, max_output_tokens, max_diff_bytes, required_passes, and default
# when the config sets it; provider is null for an agent
# stage, agent null for a provider stage): for advance_stage the stage being
# entered, for any other card in a stage column that column's stage, else null.
#
# Review stages: a card in a stage column (review_<name>) goes through the
# in_review branch of the table with these changes. Its reviews are
# review_stage, not review; "not reviewed yet" also holds when
# last_review.stage is not the column's stage (an in_review record has stage
# null), with reason "round <r> of <stage> not reviewed yet". The stage's own
# max_rounds bounds fix, and block reads "<ci> Critical/Important findings
# survive round <r> of <max> in <stage>". An advisory stage's findings count as
# clean. In in_review and every stage column, a clean, current review whose
# next stage is set plans advance_stage, reason
# "review clean; next stage <name>", before the human-QA tail; with no next
# stage the tail is unchanged. The next stage is the first stage in config
# order, other than the column's own, that is not in note.reviewed_stages and
# is routed: its label is on the card, or its paths match the PR's current
# files (review-stages.sh match; read-only, the plan adds no label). So a
# stage whose paths a later push touches cannot be skipped, even one before
# the current column; a label-only stage (empty paths) is skipped by removing
# its label. A card whose state names a stage that is
# not configured reads with no canonical state and gets skip ("state <state>
# is not planned"). For a provider stage whose providers.<name>.api_key_env is
# unset or empty, review_stage is planned as wait with the reason "stage <name>:
# <ENV> is not set" (stage-review.sh would exit 3 every tick), and the plan warns
# "stage <name>: <ENV> is not set; provider reviews will fail", once per stage,
# when a card in the plan has a held review_stage or fix in that stage, or
# advance_stage into it (the move is kept; the next tick's review_stage waits).
# fix is not held: the fixer still runs usefully. The check runs in bash, and jq
# never reads the environment.
#
# branch and worktree are always set: the note's when it has them, else the
# defaults fleet/<n>-<slug> and <base>/<n>-<slug> (slug from the title, "card"
# when empty). A note worktree outside the current base counts as none.
#
# Lookups per card (all through gh --repo <board.repo>):
#   (a review column below is in_review or a configured stage column)
#   gh pr list --head <branch> --state open --json number
#       in_progress/review column, when note.pr is null and note.branch is set
#   gh pr view <pr> --json isDraft,state,mergedAt,statusCheckRollup,headRefOid
#       in_progress/review column, when a PR is known
#   gh pr view <pr> --json mergeable
#       in_progress/review column, when the PR is open. Best effort: a failed or
#       unparsable answer reads as "unknown" and plans nothing (no skip).
#   review-stages.sh match <pr>
#       review column, when the PR is open and the review is clean and current
#       (last_review.round >= note.round, last_review.stage is the column's
#       stage, null in in_review, and no Critical or Important finding unless
#       the stage is advisory), and only when review.stages is not empty (with
#       no stages, no match, no next stage and no call); read-only, adds no
#       label; a failure is "review-stages.sh match <pr>"
#   review-stages.sh next --labels <labels> --after in_review --done <done> <n>
#       under the same condition, after match: <labels> is the card's labels
#       plus the label of every matched stage, so a file pushed after routing
#       (by a fixer, say) still routes the card; <done> is
#       note.reviewed_stages plus the column's own stage, and --after is always
#       in_review, so a stage before the current column that now matches and
#       was never visited is the next stage too. A failure is
#       "review-stages.sh next <n>"
#   needs-human-qa.sh --labels <card labels> <n> <pr>
#       review column, under the same condition, only when review-stages.sh
#       next printed nothing; otherwise needs_human_qa is null, since the
#       decision does not use it
#   gh pr view <blocking_pr> --json state,mergedAt
#       blocked, when note.blocking_pr is set
#   deps.sh parse-card / deps.sh check <n> <refs>
#       ready, with acceptance and a non-empty blocked_by: deps.sh check reads
#       each blocker's state from the local store (see deps.sh)
# A failed lookup (or a failed card or note read) makes that card's action
# skip, with reason "lookup failed: <command>" and a warning. It never falls
# through to any other action.
#
# A card whose manager note note.sh rejects as invalid is skipped with reason
# "invalid manager note: <field>" and the warning
# "#<n>: invalid manager note: <field>; fix or replace it (note.sh put)":
# note.sh merge refuses to write over an invalid note, so no action could
# record its effect (an attempt count, a round), and the card would loop.
#
# Dependency gate: a ready card with acceptance criteria and any unmet
# dependency (its blocked_by field) gets action wait, with reason
# "waits for <ref> (<state or column>)[, <ref> (...)]", and stays in ready.
# The card's waiting_on lists the unmet refs (null for any other card). Only
# ready cards are gated; the card is not dispatchable for itself, while the
# plan's dispatchable still reflects the other cards. A bullet that names no
# dependency warns "#<n>: unrecognized dependency line: <line>" and is
# ignored; a dependency closed as not planned (or at Status Won't Do) warns
# "#<n> depends on <ref>, which was closed as not planned".
#
# Stacked start (stacking.enabled, default false; off changes nothing): a ready card that would
# wait on dependencies starts instead (reason "ready, stacked on #<parent>") when exactly one
# dependency is unmet, its status is in_review, human_qa, merging or review_*, its manager note
# (note.sh get) has a valid branch and pr, and gh pr view <pr> --json state says OPEN. A failed
# lookup means the card waits with the dependency reason; the note and PR state are looked up only
# for a ready card with exactly one unmet dependency. The row's "stack" is {parent, base (the
# parent's branch), ancestors (the parent, then each further note stack.parent up the chain; at
# most 20 hops, stopping on a repeat)}; every other row, and a --candidates row of a card that
# does not start stacked, has stack null (the key is always there). The Scope checks (the
# ready-card overlap check and the reservations of the plan) skip the cards in ancestors, never
# the other cards, siblings included.
#
# Land: with stacking.enabled, an in_progress or review-state card whose note has stack (attention
# null) while the parent card's board state is done plans land (reason "#<parent> merged; land on
# <default branch>"), before the conflict, fix, update_branch, start_review and review rows; a stale
# conflicted_files does not stop it. The supervisor runs stack-land.sh. The note's landed pair is passed
# to review-drift.sh as --landing.
#
# Conflicting PRs: an open PR whose mergeable state is CONFLICTING, on an
# in_progress or in_review card, plans update_branch (reason "PR #<pr> has
# merge conflicts with its base branch"), before start_review, review, fix and
# every other dispatch for the card. The manager runs update-branch.sh, which
# merges the base into the branch and pushes (never rebases, never forces).
# A conflict is aborted and recorded in the note (note.conflicted_files, every
# file, test files included): such a card plans fix instead, whatever the PR's
# mergeable state, and the card's "findings" are one {severity: "Important",
# text: "merge conflict in <file>"} per file (null on any other card). The fixer
# re-runs the merge and commits the resolution; the merge resets last_review, so
# the next tick plans review. action_failures bounds the loop, as for any action.
#
# Card lint: a ready card whose body fails card-lint.sh (and has the Acceptance
# heading, or a "**Acceptance**" / "Acceptance:" line in place of it) gets action
# skip_card_lint with reason "card lint failed: <rules>", the lint lines in
# "lint" and a "lint_marker" HTML comment naming the result. comment_needed is
# true until a comment holding that marker exists, so each distinct result is
# commented once. A body with no Acceptance hint stays skip_no_acceptance.
#
# Scope overlap: a ready card that would start waits (reason "Scope overlaps
# #<n> on <path>") when an in_progress, in_review or stage-column card names a path that its
# "## Scope" also names. Active PR paths supplement declared scope, and
# selected starts reserve their scopes in card-number order within the plan.
# Directory scopes cover descendants; incomplete PR file lookups hold starts.
# Paths are backticked spans or plain-text tokens in that section with no
# whitespace and a "/" or an extension (leading "(" and trailing . , : ; )
# stripped); a card naming none starts as usual.
# Every card that can merge plans merge; the scheduler keeps the lane to one merge at a
# time and skips a held merge for the next. In settle mode (--settle-merge) only the
# lowest named card merges ("one merge per tick: #<n> merges first").
#
# The decision table itself is the single jq program below.
#
# Settle mode (--settle-merge <n>..., merge-reviewed.sh's planner): the same plan JSON for only the named cards,
# keeping only the steps that start no agent. Each card is read with
# board-read.sh (its column comes from that read); no column is listed. The
# table's result is filtered: to_human_qa, advance_stage, block and mark_ready stay;
# start_review becomes move_to_review (move the card to in_review and record
# round 1 and pr; no dispatch; the next tick's review action starts the
# reviewer); a table skip stays a skip; any other action becomes skip, with
# reason "<action> waits for the next tick". A settle plan always has
# dispatchable false. Outside settle mode move_to_review is planned only for a card found in a retired
# review_<name> column: it goes back to in_review with its reviewed_stages kept.
# Settle mode also keeps merge and verify_main actions (merge-reviewed.sh carries them out and
# ignores every other action). The by-hand --settle flag went with the by-hand settle script in 0.27.0.
# A card whose lookup fails is skipped with a warning, as in a normal plan.
# Exit 2 when --settle-merge has no card or a non-numeric card.
#
# Pending follow-ups (note.pending_followups) hold a card in file_pending when a
# PR is known to file them against (pending_followups.pr, else note.pr, else the
# PR this plan found), and always for a blocked card: without a PR they are
# filed with no PR comment (file-followups.sh takes an empty PR). Any other
# column with no PR goes through the table as usual and the plan warns
# "pending follow-ups on #<n> wait for a PR". A card in Done or Won't Do that
# still holds pending items gets the warning "pending follow-ups on #<n> were
# never filed (card is <state>): <titles>".
# Action failures: note.action_failures is the number of the manager's
# actions on the card, in a row, that failed to make progress, as the
# manager records them: any action (start, continue_implementor,
# start_review, review, review_stage, advance_stage, fix, mark_ready, merge, verify_main, to_human_qa,
# file_pending, block, unblock, finish, after_merge, merge_refusal, skip_no_acceptance, skip_card_lint) whose intended
# board or note change did not happen, for any reason (a failed setup step,
# a report rejected twice, a failed gh, board or script call, a refused
# merge); an action that made progress resets it to 0. This script only
# reads the count. Below, k is note.action_failures, max is
# review.max_rounds and <error> is note.last_action_error, or
# "no error recorded" when it is null:
#   ready, in_progress, in_review, a stage column, max <= k < 2*max: block, with reason
#     "no progress after <k> attempts: <error>", whatever action the table
#     would give. A block that fails is counted too, so k keeps rising while
#     the card stays in its column.
#   ready, in_progress, in_review, a stage column, k >= 2*max: skip, with reason
#     "could not be blocked after <k> attempts: <error>" and the warning
#     "#<n>: could not be blocked after <k> attempts: <error>; fix the board, move the card by hand, then run: bash <scripts>/note.sh reset-failures <n>".
#   blocked, with note.blocking_pr set and merged (the table would give
#     unblock), k >= max: skip (unblock is not tried again), with reason
#     "unblock made no progress after <k> attempts: <error>" and the warning
#     "#<n>: unblock made no progress after <k> attempts: <error>; move the card by hand, then run: bash <scripts>/note.sh reset-failures <n>".
#     The same holds for the unblock of a card with no PR (below).
#     Any other blocked card has no unblock to fail: it gets the table's
#     skip "blocked", whatever k is.
# Blocked with no PR: a blocked card with no PR (note.pr and the row's pr
# null), note.blocked_from in_progress, no note.blocking_pr and no
# note.no_progress_block (the supervisor sets that on its own blocks for no
# progress) plans unblock, reason "blocked with no PR; back to Ready". The
# driver counts every unblock of a card with no PR in note.no_pr_returns,
# which no action's reset clears. When an unblock is due for a card with no PR
# and no_pr_returns is max or more: skip, reason
# "unblock made no progress after <returns> attempts", with the same warning;
# note.sh reset-failures clears the count.
#   <scripts> is this script's absolute directory, single-quoted when it
#   holds a character the shell would split or expand. A hand move does not
#   reset k (it lives in the note), so without the reset the card would stay
#   skipped (k >= 2*max) or be blocked again (a blocked card moved to ready).
# So, file_pending aside (it comes first, and is never dispatchable by
# itself), the plan gives no action to a card whose recorded count is
# 2*max or more, or max or more when it is blocked: at most 2*max actions
# in a row without progress on a card before it waits for a person. The count lives in the note, not in the column: only an
# action that made progress (the manager resets it) or a person editing the
# note (note.sh reset-failures) clears it. It bounds only what the manager records; a failure the
# manager does not record is not counted. Order: a failed lookup, then an
# invalid note (both skip), then file_pending (it only files, and pending
# items are never dropped), then these rules, then the table.
# An in_review (or stage column) card with no known PR is skipped with the warning
# "#<n>: in review, but no PR is known".
# A clean, current review whose human-QA answer is unknown is skipped with
# the warning "human-QA need unknown for #<n>".
# Re-review, not fix: a current review with Critical or Important findings, an
# unmoved head and either note.last_fix = {"status":"not_reproducible","round":<n>}
# for the current round (the fixer re-ran the finding and committed nothing) or
# note.state "blocked" on a card now in In review (a person moved it back) plans
# review. The manager records last_fix when it reconciles a fixer report and
# bumps round for the re-review, which ends the rule; its note upkeep sets
# state in_review, which ends the other.
# A current review with Critical or Important findings plans review, not fix,
# when the open PR's headRefOid is no longer last_review.sha (compared by
# prefix, so a short sha never reads as a move), with reason "PR head <h7>
# differs from the round <round> review at <s7>; review the new commits before
# fixing again". The commits came from a fixer whose report was never
# reconciled (no round bump) or from a person; fixing again would redo the
# work, while the manager's review action reviews exactly those commits
# (prev_sha is last_review.sha, or base when there is no previous review).
# This comes before the max_rounds block. Exception: when every commit since
# last_review.sha is a clean merge of the base or a version-only change
# (review-drift.sh prints reviewed; the drift allowance the merge rows use), the
# card falls through to the rows below (normally fix): reviewing those commits
# again would only repeat the findings.
# A note's accepted entry (accept.sh) moved last_review.sha to the accepted
# head, so commits before it are not flagged and later ones are. It counts only
# when accepted.login is the local login (fb_login); otherwise a current review
# with Critical or Important findings plans review ("accept by <login> is not
# honored ...") instead of fix.
# Review drift warnings, for an open in_review (or stage column) PR whose head moved past
# last_review.sha (gh api compare, then each own commit of the PR, i.e. the
# first-parent chain from the head): "#<n>: unreviewed_merge: ..." when that
# chain holds a merge of main, and "#<n>: test_edit_after_review: ..." when one
# of its non-merge commits touches a file matching test_paths. Best effort: a
# failed lookup adds no warning and never skips the card or changes its action.
# A note worktree outside the current base (note.sh reads it as null) adds
# note.sh's warning to the plan's warnings:
# "manager note on #<n> names a worktree outside <base>; treating it as null: <path>".
#
# Preflight: when commands.preflight is set, it runs once before planning (not
# in settle mode). When it exits non-zero the plan holds every card (action
# wait, reason "preflight failed; ..."; a skip stays a skip), dispatchable is
# false, and the one warning "preflight failed: <command> (exit <n>)" followed
# by the last 20 lines of its output. No card's state or
# action_failures changes. A zero exit leaves the plan as if the key were unset.
#
# Rate limit failures: a card lookup (gh pr ...) that failed while gh named a
# GitHub rate limit fails the whole plan (exit 1, no plan printed), since every
# card's lookups would fail alike. When the script fails and its stderr names a
# GitHub rate limit, it asks gh api rate_limit for the reset time and adds the line
# "resets at <ISO UTC>" (e.g. 2026-01-01T00:00:00Z) to stderr, which
# the supervisor waits out. If that query fails, nothing is added. A
# failure that is not a rate limit never gets the line.
#
# Exit codes:
#   0 - plan printed
#   1 - a column could not be listed, or the plan could not be built
#   2 - usage error

set -uo pipefail
unset CDPATH # a relative cd must not follow CDPATH (it would also echo the path)
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/board-lib.sh"

SETTLE=false
SETTLE_NUMS=""
KEEP_MERGE=false
CANDIDATES=false
ONE_CARD=""
if [ $# -gt 0 ]; then
  case "$1" in
    --settle-merge) KEEP_MERGE=true ;; # merge-reviewed.sh: settle mode that also keeps merge
    --candidates) CANDIDATES=true ;;
    *) fb_die 2 "usage: tick-plan.sh [--candidates|--settle-merge <n>...]" ;;
  esac
  shift
  if [ "$CANDIDATES" = true ]; then
    if [ $# -gt 0 ]; then
      [ "$1" = --card ] && [ $# -eq 2 ] || fb_die 2 "usage: tick-plan.sh --candidates [--card <n>] (cannot combine with other modes)"
      fb_valid_number "$2" || fb_die 2 "card number must be numeric, got: $2"
      ONE_CARD="$2"
    fi
  else
    [ $# -gt 0 ] || fb_die 2 "usage: tick-plan.sh --settle-merge <n>... (at least one card)"
    for a in "$@"; do
      fb_valid_number "$a" || fb_die 2 "card number must be numeric, got: $a"
      case " $SETTLE_NUMS " in *" $a "*) ;; *) SETTLE_NUMS="$SETTLE_NUMS $a" ;; esac
    done
    SETTLE=true
  fi
fi

# stderr goes to a file so a rate-limit failure can be recognised at exit
ERR_FILE="$(mktemp)" || fb_die 1 "cannot create a temp file"
exec 3>&2 2>"$ERR_FILE"
finish() {
  local rc=$? reset
  exec 2>&3
  cat "$ERR_FILE" >&2
  if [ "$rc" -ne 0 ] && grep -qi 'rate limit' "$ERR_FILE"; then
    reset="$(gh api rate_limit 2>/dev/null | jq -r '.resources.core.reset | if type == "number" then todate else empty end' 2>/dev/null)" || reset=""
    case "$reset" in
      [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z) printf 'resets at %s\n' "$reset" >&2 ;;
    esac
  fi
  rm -f "$ERR_FILE" "${CARDS_FILE:-}" "${NOTE_ERR:-}" "${DEPS_FILE:-}" "${LINT_FILE:-}" "${SCOPE_FILE:-}" "${VERSION_FILE:-}"
  exit "$rc"
}
trap finish EXIT

fb_load_config
# the scripts started below reuse this config, its states and the values they read (board-lib.sh)
FB_CFG_FOR="$PWD"; export FB_CFG_FOR
fb_cfg_warm board.dir board.port board.repo worktrees.dir
FB_STATES_MEMO="$FB_STATES"; export FB_STATES_MEMO

# No configured stage: no stage column and no review-stages.sh next lookup
HAS_STAGES=false
[ -n "$(fb_stage_states)" ] && HAS_STAGES=true

# stacking.enabled (default false): a Ready card whose one unmet dependency is in review may start on it
STACKING="$(jq -r 'if .stacking.enabled == true then "true" else "false" end' <<<"$FLEET_CFG")" || fb_die 1 "cannot read stacking.enabled"

# The default branch the land row names: origin/HEAD, else main
DEFAULT_BRANCH="$(git symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null)" || DEFAULT_BRANCH=""
DEFAULT_BRANCH="${DEFAULT_BRANCH#origin/}"
[ -n "$DEFAULT_BRANCH" ] || DEFAULT_BRANCH=main

# premise_check.enabled (default false): a Ready card whose ground moved plans check_premise, not start
PREMISE_CHECK="$(jq -r 'if .premise_check.enabled == true then "true" else "false" end' <<<"$FLEET_CFG")" || fb_die 1 "cannot read premise_check.enabled"

WT_DIR="$FLEET_ROOT/$(fb_cfg worktrees.dir)"
BASE="$(mkdir -p "$WT_DIR" && cd "$WT_DIR" && pwd -P)" || fb_die 1 "cannot resolve the worktrees directory $WT_DIR"
[ -n "$BASE" ] || fb_die 1 "cannot resolve the worktrees directory $WT_DIR"

# Preflight: commands.preflight runs once before planning (never in settle mode,
# which starts no agent). A non-zero exit holds every card and adds the one
# warning below; the plan changes no card's state or action_failures.
PREFLIGHT_WARNING=""
PRE_CMD="$(fb_cfg commands.preflight)"
if [ "$SETTLE" != true ] && [ -n "$PRE_CMD" ]; then
  PRE_OUT="$(cd "$FLEET_ROOT" && bash -c "$PRE_CMD" 2>&1 </dev/null)"
  PRE_RC=$?
  if [ "$PRE_RC" -ne 0 ]; then
    PREFLIGHT_WARNING="preflight failed: $PRE_CMD (exit $PRE_RC)
$(printf '%s\n' "$PRE_OUT" | tail -n 20)"
  fi
fi

TEST_GLOBS="$(jq -r '.test_paths[]' <<<"$FLEET_CFG")" || fb_die 1 "cannot read test_paths"

SKIP_MARKER='<!-- fleet-board:skip-no-acceptance -->'

CARDS_FILE="$(mktemp)" || fb_die 1 "cannot create a temp file"
NOTE_ERR="$(mktemp)" || { rm -f "$CARDS_FILE"; fb_die 1 "cannot create a temp file"; }
DEPS_FILE="$(mktemp)" || { rm -f "$CARDS_FILE" "$NOTE_ERR"; fb_die 1 "cannot create a temp file"; }
LINT_FILE="$(mktemp)" || { rm -f "$CARDS_FILE" "$NOTE_ERR" "$DEPS_FILE"; fb_die 1 "cannot create a temp file"; }

# is_test_path <path>: true when the path matches a test_paths glob (same glob
# rule as needs-human-qa.sh: ** becomes *, and a leading **/ is optional)
is_test_path() {
  local path="$1" glob pat
  while IFS= read -r glob; do
    [ -n "$glob" ] || continue
    pat="${glob//\*\*/*}"
    # shellcheck disable=SC2254 # the glob is a pattern on purpose
    case "$path" in $pat) return 0 ;; esac
    case "$glob" in
      '**/'*)
        pat="${glob#\*\*/}"
        pat="${pat//\*\*/*}"
        # shellcheck disable=SC2254
        case "$path" in $pat) return 0 ;; esac
        ;;
    esac
  done <<<"$TEST_GLOBS"
  return 1
}

# landing_args <note-json>: prints "--landing <parent_head>:<squash>" for a note whose landed is
# set (a stacked child that landed), else nothing; review-drift.sh counts the landing's commits
landing_args() {
  jq -r 'if (.landed | type) == "object" and (.landed.parent_head | type) == "string" and (.landed.squash | type) == "string"
         then "--landing \(.landed.parent_head):\(.landed.squash)" else empty end' <<<"$1" 2>/dev/null
}

# drift_lookup <note-json> <pr-info-json>: prints {merge, test_edit, from} for
# the PR's own commits (the first-parent chain from the head, so commits that
# arrived through a merge of main are not the PR's) made after last_review.sha.
# Prints null when there is no reviewed sha, the head has not moved, or a
# lookup fails.
drift_lookup() {
  local from head cmp chain sha files f merge=false tedit=false unrev=true verdict also sbase
  from="$(jq -r '.last_review.sha // empty | strings' <<<"$1" 2>/dev/null)" || return 1
  head="$(jq -r '.headRefOid // empty | strings' <<<"$2" 2>/dev/null)" || return 1
  [ -n "$from" ] && [ -n "$head" ] || { echo null; return 0; }
  case "$head" in "$from"*) echo null; return 0 ;; esac
  case "$from" in "$head"*) echo null; return 0 ;; esac
  [ "$(jq -r '.state' <<<"$2")" = OPEN ] || { echo null; return 0; }
  cmp="$(gh api "repos/$FLEET_REPO/compare/$from...$head")" || return 1
  chain="$(jq -r --arg head "$head" '
    (.commits | map({key: .sha, value: .}) | from_entries) as $by
    | def walk_chain($sha): if $by[$sha] == null then empty
        else $by[$sha] as $c | $c, ($c.parents[0].sha // empty | walk_chain(.)) end;
    [walk_chain($head)] | .[]
    | "\(.sha)\t\(.parents | length)\t\(.commit.message | split("\n")[0])"' <<<"$cmp" 2>/dev/null)" || return 1
  while IFS="$(printf '\t')" read -r sha parents subject; do
    [ -n "$sha" ] || continue
    if [ "$parents" -gt 1 ]; then
      case "$subject" in
        *[Mm]erge*main*) merge=true ;;
      esac
    else
      # A commit whose files cannot be read is left out of the test-edit check
      files="$(gh api "repos/$FLEET_REPO/commits/$sha" 2>/dev/null | jq -r '.files[].filename' 2>/dev/null)" || continue
      while IFS= read -r f; do
        [ -n "$f" ] && is_test_path "$f" && tedit=true
      done <<<"$files"
    fi
  done <<<"$chain"
  # Reviewed unless a commit since is something other than a clean merge of main
  # (review-drift.sh); a failed check reads as unreviewed
  also=()
  sbase="$(stack_base_of "$1")" && [ -n "$sbase" ] && also=(--also-base "origin/$sbase")
  # shellcheck disable=SC2046
  verdict="$(bash "$FLEET_SCRIPTS/review-drift.sh" "$from" "$head" $(landing_args "$1") ${also[@]+"${also[@]}"} 2>/dev/null)" || verdict=unreviewed
  [ "$verdict" = reviewed ] && unrev=false
  jq -cn --argjson m "$merge" --argjson t "$tedit" --argjson u "$unrev" --arg from "$from" --arg head "$head" \
    '{merge: $m, test_edit: $t, unreviewed: $u, from: $from, head: $head}'
}

# stack_base_of <note-json>: prints the branch of the note's stack, when it is a valid card branch
stack_base_of() {
  jq -r 'if (.stack | type) == "object" and (.stack.base | type) == "string"
            and (.stack.base | test("\\Afleet/[0-9]+-[a-z0-9-]{1,40}\\z")) then .stack.base else "" end' <<<"$1" 2>/dev/null
}

# stack_fetch <base>: refreshes origin's copy of a stack base, at most once per 60 s per branch
# (the stamp lives beside the plan's version-fetch stamp); a failed fetch leaves the local ref in use
stack_fetch() {
  local stamp now last
  stamp="$(fb_git_common_dir .)/fleet-board-stack-fetch-$(printf '%s' "$1" | tr '/' '_')"
  now="$(date +%s)"; last="$(cat "$stamp" 2>/dev/null)" || last=0
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  [ $((now - last)) -ge 60 ] || return 0
  printf '%s\n' "$now" > "$stamp" 2>/dev/null || true
  git fetch -q origin "$1" >/dev/null 2>&1 || true
}

# stack_state <note-json> <pr> <pr-info-json>: for a card whose note has stack, prints {closed, moved}.
# closed: the parent card is wont_do, or its PR is CLOSED. moved: origin's copy of the parent branch
# exists and its head is not an ancestor of the PR head. Fails when a lookup fails (the card is then
# skipped as a failed lookup, never read as safe).
stack_state() {
  local parent base pstate pnote ppr pout closed=false moved=false head
  parent="$(jq -r 'if (.stack | type) == "object" and (.stack.parent | type) == "number" then (.stack.parent | tostring) else "" end' <<<"$1" 2>/dev/null)" || return 1
  base="$(stack_base_of "$1")" || return 1
  [ -n "$parent" ] && [ -n "$base" ] || return 1
  fb_valid_number "$parent" || return 1
  pstate="$(bash "$FLEET_SCRIPTS/board-read.sh" "$parent" 2>/dev/null | jq -r '.state // ""' 2>/dev/null)" || return 1
  if [ "$pstate" = wont_do ]; then
    closed=true
  else
    pnote="$(bash "$FLEET_SCRIPTS/note.sh" get "$parent" 2>/dev/null)" || return 1
    ppr="$(jq -r 'if (.pr | type) == "number" and .pr == (.pr | floor) and .pr > 0 then (.pr | tostring) else "" end' <<<"$pnote" 2>/dev/null)" || return 1
    if [ -n "$ppr" ]; then
      pout="$(gh pr view "$ppr" --repo "$FLEET_REPO" --json state 2>/dev/null)" || return 1
      [ "$(jq -r '.state // empty' <<<"$pout" 2>/dev/null)" = CLOSED ] && closed=true
    fi
  fi
  head="$(jq -r 'if .state == "OPEN" then (.headRefOid // "" | strings) else "" end' <<<"$3" 2>/dev/null)" || head=""
  case "$head" in *[!0-9a-f]*) head="" ;; esac
  if [ "$closed" = false ] && [ -n "$head" ]; then
    stack_fetch "$base"
    if git rev-parse -q --verify "refs/remotes/origin/$base^{commit}" >/dev/null 2>&1; then
      git cat-file -e "$head^{commit}" 2>/dev/null || git fetch -q origin "refs/pull/$2/head" >/dev/null 2>&1 || true
      if git cat-file -e "$head^{commit}" 2>/dev/null \
         && ! git merge-base --is-ancestor "refs/remotes/origin/$base" "$head" 2>/dev/null; then moved=true; fi
    fi
  fi
  jq -cn --argjson c "$closed" --argjson m "$moved" '{closed: $c, moved: $m}'
}

# stack_chain <note-json>: for a card whose note has stack, prints {parent, base, ancestors}: the note's
# parent, then each further note stack.parent up the chain (stopping on a repeat and after 20 hops). A parent
# whose note cannot be read ends the chain there. Prints nothing when the note has no stack parent.
stack_chain() {
  local parent base ancestors hop nxt pnote
  parent="$(jq -r 'if (.stack | type) == "object" and (.stack.parent | type) == "number" and .stack.parent == (.stack.parent | floor) and .stack.parent > 0 then (.stack.parent | tostring) else "" end' <<<"$1" 2>/dev/null)" || return 1
  [ -n "$parent" ] || return 0
  base="$(stack_base_of "$1")" || base=""
  ancestors="[$parent]"; nxt="$parent"; hop=0
  while [ "$hop" -lt 20 ]; do
    pnote="$(bash "$FLEET_SCRIPTS/note.sh" get "$nxt" 2>/dev/null)" || break
    nxt="$(jq -r 'if (.stack | type) == "object" and (.stack.parent | type) == "number" and .stack.parent == (.stack.parent | floor) and .stack.parent > 0 then (.stack.parent | tostring) else "" end' <<<"$pnote" 2>/dev/null)" || break
    [ -n "$nxt" ] || break
    [ "$(jq -r --argjson x "$nxt" 'index($x) != null' <<<"$ancestors")" = false ] || break
    ancestors="$(jq -c --argjson x "$nxt" '. + [$x]' <<<"$ancestors")" || break
    hop=$((hop + 1))
  done
  jq -cn --argjson p "$parent" --arg b "$base" --argjson a "$ancestors" '{parent: $p, base: (if $b == "" then null else $b end), ancestors: $a}'
}

# stack_lookup <deps_unmet-json>: for a Ready card with exactly one unmet dependency, prints
# {parent, base, ancestors} when the card may start stacked on it, and fails otherwise (any failed
# lookup fails closed: the card waits with its dependency reason). The dependency's status is in_review,
# human_qa, merging or review_*; its note (note.sh get) holds a valid branch and pr; gh says the PR is
# OPEN. ancestors: the parent, then each further stack.parent read from the notes up the chain (at most
# 20 further hops, stopping on a repeat).
stack_lookup() {
  local ref status repo num pnote branch pr out ancestors hop nxt
  [ "$(jq -r 'length' <<<"$1")" = 1 ] || return 1
  { IFS= read -r ref; IFS= read -r status; } <<<"$(jq -r '.[0].ref, .[0].status' <<<"$1")"
  case "$status" in in_review|human_qa|merging|review_*) ;; *) return 1 ;; esac
  repo="${ref%#*}"; num="${ref##*#}"
  fb_valid_number "$num" || return 1
  [ "$(printf '%s' "$repo" | tr 'A-Z' 'a-z')" = "$(printf '%s' "$FLEET_REPO" | tr 'A-Z' 'a-z')" ] || return 1
  pnote="$(bash "$FLEET_SCRIPTS/note.sh" get "$num" 2>/dev/null)" || return 1
  { IFS= read -r branch; IFS= read -r pr; } <<<"$(jq -r '
    (if (.branch | type) == "string" and (.branch | test("\\Afleet/[0-9]+-[a-z0-9-]{1,40}\\z")) then .branch else "" end),
    (if (.pr | type) == "number" and .pr == (.pr | floor) and .pr > 0 then (.pr | tostring) else "" end)' <<<"$pnote" 2>/dev/null)"
  [ -n "$branch" ] && [ -n "$pr" ] || return 1
  out="$(gh pr view "$pr" --repo "$FLEET_REPO" --json state 2>/dev/null)" || return 1
  [ "$(jq -r '.state // empty' <<<"$out" 2>/dev/null)" = OPEN ] || return 1
  ancestors="[$num]"
  hop=0
  while [ "$hop" -lt 20 ]; do
    nxt="$(jq -r 'if (.stack | type) == "object" and (.stack.parent | type) == "number" then (.stack.parent | tostring) else "" end' <<<"$pnote" 2>/dev/null)" || return 1
    [ -n "$nxt" ] || break
    [ "$(jq -r --argjson x "$nxt" 'index($x) != null' <<<"$ancestors")" = false ] || break
    ancestors="$(jq -c --argjson x "$nxt" '. + [$x]' <<<"$ancestors")" || return 1
    pnote="$(bash "$FLEET_SCRIPTS/note.sh" get "$nxt" 2>/dev/null)" || return 1
    hop=$((hop + 1))
  done
  jq -cn --argjson p "$num" --arg b "$branch" --argjson a "$ancestors" '{parent: $p, base: $b, ancestors: $a}'
}

# card_input <state> <n> <title-json>: prints one JSON object holding every
# input the decision needs. The first failed lookup is recorded in
# lookup_failed and no further lookups are made for the card.
# rs_run <review-stages.sh args>: review-stages.sh in the checkout of the card's repo (CARD_DIR, set
# by card_input for a card of another repo), so its stages and PR lookups are that repo's.
rs_run() {
  if [ -n "${CARD_DIR:-}" ]; then (cd "$CARD_DIR" && bash "$FLEET_SCRIPTS/review-stages.sh" "$@")
  else bash "$FLEET_SCRIPTS/review-stages.sh" "$@"; fi
}

card_input() {
  local st="$1" n="$2" title="$3"
  local failed="" read="" note='{}' has_acc=false marker=false pr=null info=null invalid="" outside="" mergeable=null
  local blocking_merged=null nhq=null body branch bpr out cmd found labels card_labels='[]' state_revision=null
  local deps_unmet='[]' deps_warn='[]' refs checked has_deps accepted_mine=null me
  local drift=null scope='[]' stack=null premise_moved=null stack_st=null land=false lparent lread
  local lint='[]' lint_gate=false lint_marker=null lint_commented=false lint_out lint_rc digest
  local stage=null next_stage=null nxt done_stages review_col=false matched next_labels
  local have_matched=false parallel='[]' stage_findings='[]'
  local CARD_DIR="" card_cfg HAS_STAGES="$HAS_STAGES"
  local fields c_labels c_rev c_acc c_marker c_scope c_repo="" c_nodeps=false nf note_branch='' note_accepted=false

  # A review column: in_review, or the column of a configured review stage
  # (a review_<name> state whose stage is not configured stays unplanned)
  if [ "$st" = in_review ]; then
    review_col=true
  else
    case "$st" in
      review_*)
        stage="$(fb_stage_of_state "$st")" || stage=""
        if [ -n "$stage" ]; then review_col=true; else stage=null; fi ;;
    esac
  fi

  if [ "${4:-}" = FAILED ]; then
    failed="board-read.sh $n"
  elif [ -n "${4:-}" ]; then
    read="$4"
  else
    read="$(bash "$FLEET_SCRIPTS/board-read.sh" "$n")" || failed="board-read.sh $n"
  fi
  # One jq reads every field the card read feeds (body, labels, revision, acceptance, skip marker,
  # Scope paths, whether blocked_by is empty), as shell assignments
  if [ -z "$failed" ]; then
    if fields="$(jq -r --arg m "$SKIP_MARKER" "(.body // \"\") as \$body | (\$body | tostring) as \$b
        | (try ((.labels // []) | if type == \"array\" and all(.[]; type == \"string\") then tojson else error(\"invalid labels\") end) catch \"\") as \$labels
        | (try (.revision // .updatedAt // null | tojson) catch \"null\") as \$rev
        | ((try ((.acceptance | type) == \"array\" and (.acceptance | length) > 0) catch false)) as \$acc
        | (try ([(.comments // [])[] | (.body // \"\") | contains(\$m)] | any | tostring) catch \"\") as \$marker
        | (try (\$b | $FB_SCOPE_JQ | tojson) catch \"[]\") as \$scope
        | ((.blocked_by // []) == []) as \$nodeps
        | ((.repo // \"\") | tostring) as \$repo
        | \"body=\(\$body | @sh)\", \"c_labels=\(\$labels | @sh)\", \"c_rev=\(\$rev | @sh)\", \"c_acc=\(\$acc)\",
          \"c_marker=\(\$marker | @sh)\", \"c_scope=\(\$scope | @sh)\", \"c_repo=\(\$repo | @sh)\", \"c_nodeps=\(\$nodeps)\"" <<<"$read" 2>/dev/null)"; then
      eval "$fields"
      state_revision="$c_rev"
      if [ -z "$c_labels" ]; then
        failed="board-read.sh $n (malformed labels)"
      else
        card_labels="$c_labels"
        [ "$c_acc" = true ] && has_acc=true
        if [ -n "$c_marker" ]; then marker="$c_marker"; else failed="board-read.sh $n (unparsable comments)"; fi
      fi
    else
      failed="board-read.sh $n (unparsable)"
    fi
  fi
  if [ -z "$failed" ]; then
    note="$(bash "$FLEET_SCRIPTS/note.sh" parse "$n" <<<"$read" 2>"$NOTE_ERR")" || { note='{}'; failed="note.sh parse $n"; }
    cat "$NOTE_ERR" >&2
    invalid="$(sed -n "s/^fleet-board: warning: ignoring invalid manager note on #$n: //p" "$NOTE_ERR" | head -1)"
    outside="$(sed -n "s/^fleet-board: warning: \(manager note on #$n names a worktree outside .*\)$/\1/p" "$NOTE_ERR" | head -1)"
  fi
  if [ -z "$failed" ]; then
    if [ "$note" = '{}' ]; then
      nf=$'null\n\nfalse' # no note: the same three fields, without a jq launch
      { IFS= read -r pr; IFS= read -r note_branch; IFS= read -r note_accepted; } <<<"$nf"
    elif nf="$(jq -r '"\(.pr | tojson)", (.branch // ""), (.accepted != null)' <<<"$note")"; then
      { IFS= read -r pr; IFS= read -r note_branch; IFS= read -r note_accepted; } <<<"$nf"
    else
      failed="note.sh parse $n (unparsable)"
    fi
  fi

  # A card of another repo (card.repo, listed in board.repos): its PR lookups go to that repo and its
  # review stages come from that repo's config. FLEET_REPO and FLEET_CFG are shadowed for the rest of
  # this card's lookups (a local of card_input; rs_run reads the repo's own config in its checkout).
  if [ -z "$failed" ] && [ -n "$c_repo" ] \
     && [ "$(printf '%s' "$c_repo" | tr 'A-Z' 'a-z')" != "$(printf '%s' "$FLEET_REPO" | tr 'A-Z' 'a-z')" ]; then
    CARD_DIR="$(jq -r --arg r "$c_repo" '[(.board.repos // [])[] | select((.repo | ascii_downcase) == ($r | ascii_downcase)) | .path][0] // empty' <<<"$FLEET_CFG")"
    if [ -z "$CARD_DIR" ]; then
      failed="repo $c_repo is not listed in board.repos"
    elif ! card_cfg="$(bash "$FLEET_SCRIPTS/config.sh" --dir "$CARD_DIR")"; then
      failed="config of repo $c_repo ($CARD_DIR)"; CARD_DIR=""
    else
      local FLEET_REPO="$c_repo" FLEET_CFG="$card_cfg"
      HAS_STAGES=false
      [ -n "$(fb_stage_states)" ] && HAS_STAGES=true
    fi
  fi

  # The card's own PR: known from the note, or discovered from its branch
  if [ -z "$failed" ] && [ -z "$invalid" ] && { [ "$st" = in_progress ] || [ "$st" = merging ] || [ "$review_col" = true ] || { [ "$CANDIDATES" = true ] && [ "$st" = human_qa ]; }; }; then
    branch="$note_branch"
    if [ "$pr" = null ] && [ -n "$branch" ]; then
      cmd="gh pr list --repo $FLEET_REPO --head $branch --state open --json number"
      if out="$(gh pr list --repo "$FLEET_REPO" --head "$branch" --state open --json number)"; then
        found="$(jq -r 'if type == "array" then (.[0].number // "none") else error("not a list") end' <<<"$out" 2>/dev/null)" \
          || failed="$cmd (unexpected response)"
        if [ -z "$failed" ] && [ "$found" != none ]; then
          if fb_valid_number "$found"; then pr="$found"; else failed="$cmd (unexpected response)"; fi
        fi
      else
        failed="$cmd"
      fi
    fi
    if [ -z "$failed" ] && [ "$pr" != null ]; then
      cmd="gh pr view $pr --repo $FLEET_REPO --json isDraft,state,mergedAt,statusCheckRollup,headRefOid"
      if out="$(gh pr view "$pr" --repo "$FLEET_REPO" --json isDraft,state,mergedAt,statusCheckRollup,headRefOid)"; then
        info="$(jq -c 'if (.state | type) == "string" and (.isDraft | type) == "boolean"
                       then {isDraft, state, mergedAt, statusCheckRollup, headRefOid}
                       else error("unexpected") end' <<<"$out" 2>/dev/null)" \
          || { info=null; failed="$cmd (unexpected response)"; }
      else
        failed="$cmd"
      fi
    fi
    # Mergeable state of an open PR (best effort: unknown on any failure)
    if [ -z "$failed" ] && [ "$info" != null ] && [ "$(jq -r '.state' <<<"$info")" = OPEN ]; then
      mergeable="$(gh pr view "$pr" --repo "$FLEET_REPO" --json mergeable 2>/dev/null \
        | jq -c 'if (.mergeable | type) == "string" then .mergeable else null end' 2>/dev/null)" || mergeable=null
      [ -n "$mergeable" ] || mergeable=null
    fi
    # A card whose note has stack: is its parent closed, has the parent branch moved past the PR head
    if [ -z "$failed" ] && [ "$(jq -r '(.stack | type) == "object"' <<<"$note")" = true ]; then
      stack_st="$(stack_state "$note" "$pr" "$info")" || { stack_st=null; failed="stack lookup for the parent of #$n"; }
      [ -n "$stack_st" ] || stack_st=null
    fi
    # Parallel review: an in_review card's routed stages (matched files plus the stage
    # labels the card carries, in config order) review the head together with the
    # evidence reviewer; a stage whose report already covers this head is not planned again
    if [ -z "$failed" ] && [ "$st" = in_review ] && [ "$HAS_STAGES" = true ] && [ "$info" != null ] \
       && [ "$(jq -r '.state' <<<"$info")" = OPEN ]; then
      labels="$(jq -c '[(.labels // [])[] | strings]' <<<"$read" 2>/dev/null)" || labels='[]'
      if ! matched="$(rs_run match "$pr")"; then
        failed="review-stages.sh match $pr"
      elif ! parallel="$(jq -cn --argjson cfg "$FLEET_CFG" --argjson m "$matched" --argjson l "$labels" --argjson note "$note" --argjson info "$info" \
             '($note.last_review // null) as $lr
              | (if ($note.reviews | type) == "object" then $note.reviews else {} end) as $rv
              | (if ($note.review_passes | type) == "object" then $note.review_passes else {} end) as $rp
              | [$cfg.review.stages[] | select(.name as $s | .label as $x | ($m | index($s)) != null or ($l | index($x)) != null)
                 | .name as $s | (.required_passes // 1) as $nreq | (.advisory == true) as $adv
                 # required_passes 1: a stage has reported at this head when its own record (note.reviews), or else last_review, covers it
                 # required_passes N: the pass records at this head; a finding ends the planning (the fixer takes it), else the missing passes are planned
                 | if $nreq <= 1 then
                     select(($rv[$s] // (if ($lr.stage // null) == $s then $lr else null end)) as $r
                            | ($r != null and ($r.sha // "") == $info.headRefOid and (($r.round // 0) >= ($note.round // 0))) | not)
                     | {name: $s, pass: null}
                   else
                     [($rp[$s] // [])[]? | select(type == "object" and (.sha // "") == $info.headRefOid and ((.round // 0) >= ($note.round // 0)))] as $recs
                     | ([$recs[] | select($adv | not) | select((.critical // 0) + (.important // 0) > 0)] | length) as $bad
                     | ([$recs[] | select($adv or ((.critical // 0) + (.important // 0) == 0)) | .pass] | unique) as $clean
                     | select($bad == 0)
                     | ([range(1; $nreq + 1)] - $clean)[] | {name: $s, pass: .}
                   end]' 2>/dev/null)"; then
        parallel='[]'; failed="review-stages.sh match $pr (unexpected answer)"
      else
        have_matched=true
        # The Critical and Important findings of every routed, non-advisory stage whose own record covers
        # this head, each labelled with the stage name (the fix row lists them with the evidence reviewer's).
        # A record that counts findings but lists none gets one entry saying so.
        stage_findings="$(jq -c --argjson cfg "$FLEET_CFG" --argjson m "$matched" --argjson l "$labels" --argjson info "$info" \
          '(.last_review // null) as $lr | (.round // 0) as $rd | (.review_passes // {}) as $rps
           | (if (.reviews | type) == "object" then .reviews else {} end) as $rv
           | [$cfg.review.stages[] | select(.advisory != true)
              | select(.name as $s | .label as $x | ($m | index($s)) != null or ($l | index($x)) != null)
              | .name as $s | ($rv[$s] // (if ($lr.stage // null) == $s then $lr else null end)) as $r0
              # every pass record at the head counts (a finding in any pass), beside the latest record of the stage
              | ([$r0] + [($rps[$s] // [])[]?]) as $cand
              | [$cand[] | select(type == "object" and (.sha // "") == $info.headRefOid and ((.round // 0) >= $rd))] as $recs
              | select(($recs | length) > 0)
              | [$recs[] | . as $r
                 | [($r.findings // [])[]? | select(type == "object" and (.severity == "Critical" or .severity == "Important"))
                    | {severity, text: (.text // ""), reviewer: $s}] as $fs
                 | if ($fs | length) > 0 then $fs[]
                   elif (($r.critical // 0) + ($r.important // 0)) > 0
                   then {severity: (if ($r.critical // 0) > 0 then "Critical" else "Important" end),
                         text: "\(($r.critical // 0) + ($r.important // 0)) Critical/Important findings; see the \($s) report", reviewer: $s}
                   else empty end]
              | reduce .[] as $e ([]; if index([$e]) != null then . else . + [$e] end) | .[]]' <<<"$note" 2>/dev/null)" || stage_findings='[]'
      fi
      # The evidence reviewer is judged on its own report: a stage report written later to last_review
      # must not make it look unreviewed (which replanned it, and then the stage, forever). Only a stage
      # record in last_review is replaced (by note.reviews.evidence, or null when there is none); an
      # evidence record, the accept.sh baseline or a refused merge's record in last_review is kept.
      # driver.py review_for applies the same rule to the fixer's findings, a block and prev_sha.
      if [ -z "$failed" ]; then
        note="$(jq -c 'if (.last_review | type) == "object" and (.last_review.stage // null) != null
                       then .last_review = (if (.reviews | type) == "object" and (.reviews.evidence | type) == "object"
                                            then .reviews.evidence else null end)
                       else . end' <<<"$note")" || failed="note.sh parse $n (unparsable)"
      fi
    fi
    # The next stage and the human-QA question matter only for a clean review
    # of the current round (and of this column's stage; an advisory stage's
    # findings count as clean). The next stage comes first: needs-human-qa.sh
    # runs only when there is none.
    if [ -z "$failed" ] && [ "$review_col" = true ] && [ "$info" != null ] \
       && [ "$(jq -r '.state' <<<"$info")" = OPEN ] \
       && [ "$(jq -r --argjson stage "$stage" '(.last_review // null) as $lr | $lr != null and (($lr.round // 0) >= (.round // 0))
                        and (($lr.stage // null) == ($stage.name // null))
                        and ($stage.advisory == true or ((($lr.critical // 0) + ($lr.important // 0)) == 0))' <<<"$note")" = true ]; then
      labels="$(jq -c '[(.labels // [])[] | strings]' <<<"$read" 2>/dev/null)" || labels='[]'
      done_stages="$(jq -c '[(.reviewed_stages // [])[] | strings]' <<<"$note" 2>/dev/null)" || done_stages='[]'
      # In in_review the routed stages review in parallel and report into note.reviews; reviewed_stages
      # (kept by a card that came back from a retired stage column) still counts unless the stage's own
      # current record has findings. A stage whose own report is current (this head, this round) and
      # clean (an advisory stage's findings count as clean) is done, so the card is not held for it
      if [ "$st" = in_review ] && [ "$info" != null ]; then
        # A stage is done when its own record at the head is clean, or when reviewed_stages lists it and
        # its record at the head (if any) has no findings: a listed stage whose current record holds
        # Critical or Important findings is not done
        done_stages="$(jq -c --argjson cfg "$FLEET_CFG" --argjson info "$info" \
          '(if (.reviews | type) == "object" then .reviews else {} end) as $rv | (.round // 0) as $rd | (.review_passes // {}) as $rps
           | [(.reviewed_stages // [])[] | strings] as $done
           | [$cfg.review.stages[] | . as $st | .name as $s | ($rv[$s] // null) as $r
               | ($r != null and ($r.sha // "") == $info.headRefOid and (($r.round // 0) >= $rd)) as $cur
               | ($st.advisory == true or ((($r.critical // 0) + ($r.important // 0)) == 0)) as $ok
               # required_passes N: done only when N distinct clean pass records exist at the head
               | (($st.required_passes // 1) as $nreq
                  | $nreq <= 1 or ([($rps[$s] // [])[]? | select(type == "object" and (.sha // "") == $info.headRefOid
                       and ((.round // 0) >= $rd) and ($st.advisory == true or (((.critical // 0) + (.important // 0)) == 0))) | .pass] | unique | length) >= $nreq) as $enough
               | select(($cur and $ok and $enough) or (($done | index($s)) != null and (($cur and ($ok | not)) | not)))
               | .name] | unique' \
          <<<"$note" 2>/dev/null)" || done_stages='[]'
      fi
      # With no stages configured there is no next stage, and no call. Else
      # the PR's current files are matched first (routing ran once, at the
      # move to in_review; a later push may touch a stage's paths), and every
      # stage before or after this column that is routed and not yet visited
      # counts.
      if [ "$HAS_STAGES" = false ]; then
        :
      elif [ "$have_matched" != true ] && ! matched="$(rs_run match "$pr")"; then
        failed="review-stages.sh match $pr"
      elif ! next_labels="$(jq -c --argjson cfg "$FLEET_CFG" --argjson m "$matched" \
             '(. + [$cfg.review.stages[] | select(.name as $s | $m | index($s) != null) | .label]) | unique' <<<"$labels" 2>/dev/null)"; then
        failed="review-stages.sh match $pr (unexpected answer)"
      elif ! done_stages="$(jq -c --argjson stage "$stage" 'if $stage == null then . else . + [$stage.name] end' <<<"$done_stages")"; then
        failed="note.sh parse $n (unparsable)"
      elif nxt="$(rs_run next --labels "$next_labels" --after in_review --done "$done_stages" "$n")"; then
        if [ -n "$nxt" ]; then
          if [ "$(jq -r --arg s "$nxt" 'any((.review.stages // [])[]; .name == $s)' <<<"$FLEET_CFG")" = true ]; then
            next_stage="$(jq -cn --arg s "$nxt" '$s')"
          else
            failed="review-stages.sh next $n (unexpected answer)"
          fi
        fi
      else
        failed="review-stages.sh next $n"
      fi
      if [ -z "$failed" ] && [ "$next_stage" = null ]; then
        nhq="$(bash "$FLEET_SCRIPTS/needs-human-qa.sh" --labels "$labels" "$n" "$pr")" || { nhq=null; failed="needs-human-qa.sh $n $pr"; }
        case "$nhq" in
          true|false|null) ;;
          *) nhq=null; failed="needs-human-qa.sh $n $pr (unexpected answer)" ;;
        esac
      fi
    fi
  fi

  # A merging card (an open PR): stages are routed per card, so it merges only once every routed stage is
  # done (next_stage, computed as the In Review row computes it, with --done = the stages whose own record
  # is clean at the head, plus those reviewed_stages lists whose record at the head has no findings) and
  # the evidence reviewer is clean. The human-QA question is asked for every such card, as the review row
  # asks it (a lookup failure: lookup_failed, so the card is skipped); the merge needs the answer false.
  if [ -z "$failed" ] && [ -z "$invalid" ] && [ "$st" = merging ] && [ "$info" != null ] \
     && [ "$(jq -r '.state' <<<"$info")" = OPEN ]; then
    labels="$(jq -c '[(.labels // [])[] | strings]' <<<"$read" 2>/dev/null)" || labels='[]'
    if [ "$HAS_STAGES" = true ] && [ "$(jq -r '.last_review != null' <<<"$note")" = true ]; then
      # As the In Review row judges: a routed stage is done when its own record at the head
      # (note.reviews[<stage>], or last_review when it is that stage's record) is clean, or when
      # reviewed_stages lists it and its record at the head (if any) has no findings; an advisory
      # stage's findings count as clean.
      # A stage record at an older head still counts when every commit since is a clean merge of main
      # (review-drift.sh, as the drift allowance of the rows); a failed check reads as not covered
      covered='[]'
      head_oid="$(jq -r '.headRefOid // empty | strings' <<<"$info" 2>/dev/null)"
      if [ -n "$head_oid" ]; then
        for rsha in $(jq -r '[(.reviews | if type == "object" then .[] else empty end), .last_review | objects | .sha // empty | strings] | unique | .[]' <<<"$note" 2>/dev/null); do
          case "$head_oid" in "$rsha"*) continue ;; esac
          also=(); sbase="$(stack_base_of "$note")" && [ -n "$sbase" ] && also=(--also-base "origin/$sbase")
          # shellcheck disable=SC2046
          if [ "$(bash "$FLEET_SCRIPTS/review-drift.sh" "$rsha" "$head_oid" $(landing_args "$note") ${also[@]+"${also[@]}"} 2>/dev/null)" = reviewed ]; then
            covered="$(jq -c --arg s "$rsha" '. + [$s]' <<<"$covered")"
          fi
        done
      fi
      if ! done_stages="$(jq -c --argjson cfg "$FLEET_CFG" --argjson info "$info" --argjson covered "$covered" \
             '(if (.reviews | type) == "object" then .reviews else {} end) as $rv | (.round // 0) as $rd | (.last_review // null) as $lr
              | [(.reviewed_stages // [])[] | strings] as $done
              | [$cfg.review.stages[] | . as $st | .name as $s | ($rv[$s] // (if ($lr.stage // null) == $s then $lr else null end)) as $r
                  | ($r != null and (($r.sha // "") == $info.headRefOid or (($covered | index($r.sha // "")) != null)) and (($r.round // 0) >= $rd)) as $cur
                  | ($st.advisory == true or ((($r.critical // 0) + ($r.important // 0)) == 0)) as $ok
                  | select(($cur and $ok) or (($done | index($s)) != null and (($cur and ($ok | not)) | not)))
                  | .name] | unique' <<<"$note" 2>/dev/null)"; then
        failed="note.sh parse $n (unparsable)"
      elif ! matched="$(rs_run match "$pr")"; then
        failed="review-stages.sh match $pr"
      elif ! next_labels="$(jq -c --argjson cfg "$FLEET_CFG" --argjson m "$matched" \
             '(. + [$cfg.review.stages[] | select(.name as $s | $m | index($s) != null) | .label]) | unique' <<<"$labels" 2>/dev/null)"; then
        failed="review-stages.sh match $pr (unexpected answer)"
      elif nxt="$(rs_run next --labels "$next_labels" --after in_review --done "$done_stages" "$n")"; then
        if [ -n "$nxt" ]; then
          if [ "$(jq -r --arg s "$nxt" 'any((.review.stages // [])[]; .name == $s)' <<<"$FLEET_CFG")" = true ]; then
            next_stage="$(jq -cn --arg s "$nxt" '$s')"
          else
            failed="review-stages.sh next $n (unexpected answer)"
          fi
        fi
      else
        failed="review-stages.sh next $n"
      fi
    fi
    # The evidence reviewer is judged on its own record: a stage record in last_review is replaced by
    # reviews.evidence (null when there is none), as the In Review row does
    # (a note with no reviews map, on a board with stages, is a sequential-model note: its last_review stands)
    if [ -z "$failed" ] && { [ "$HAS_STAGES" != true ] || [ "$(jq -r '(.reviews | type) == "object"' <<<"$note")" = true ]; }; then
      note="$(jq -c 'if (.last_review | type) == "object" and (.last_review.stage // null) != null
                     then .last_review = (if (.reviews | type) == "object" and (.reviews.evidence | type) == "object"
                                          then .reviews.evidence else null end)
                     else . end' <<<"$note")" || failed="note.sh parse $n (unparsable)"
    fi
    if [ -z "$failed" ]; then
      nhq="$(bash "$FLEET_SCRIPTS/needs-human-qa.sh" --labels "$labels" "$n" "$pr")" || { nhq=null; failed="needs-human-qa.sh $n $pr"; }
      case "$nhq" in
        true|false|null) ;;
        *) nhq=null; failed="needs-human-qa.sh $n $pr (unexpected answer)" ;;
      esac
    fi
  fi

  # Review drift: commits on the PR since the last reviewed sha. Best effort: a
  # lookup that fails adds no warning and never skips the card.
  if [ -z "$failed" ] && [ -z "$invalid" ] && { [ "$review_col" = true ] || [ "$st" = merging ]; } && [ "$info" != null ]; then
    drift="$(drift_lookup "$note" "$info")" || drift=null
  fi

  # An accepted entry (accept.sh) counts only when its login is the local one (fb_login)
  if [ -z "$failed" ] && [ -z "$invalid" ] && [ "$note_accepted" = true ]; then
    if me="$(fb_login 2>/dev/null)"; then
      accepted_mine="$(jq --arg me "$me" '.accepted.login == $me' <<<"$note")"
    else
      failed="gh api user"
    fi
  fi

  # A blocked card's blocking PR
  if [ -z "$failed" ] && [ -z "$invalid" ] && [ "$st" = blocked ]; then
    bpr="$(jq -r '.blocking_pr // empty' <<<"$note")"
    if [ -n "$bpr" ]; then
      cmd="gh pr view $bpr --repo $FLEET_REPO --json state,mergedAt"
      if out="$(gh pr view "$bpr" --repo "$FLEET_REPO" --json state,mergedAt)"; then
        blocking_merged="$(jq 'if (.state | type) == "string" then .state == "MERGED" else error("unexpected") end' <<<"$out" 2>/dev/null)" \
          || { blocking_merged=null; failed="$cmd (unexpected response)"; }
      else
        failed="$cmd"
      fi
    fi
  fi

  # A ready card's lint (card-lint.sh on the body already read). A failing lint
  # gates the card when it has the Acceptance heading, or when the body shows
  # "**Acceptance**" / "Acceptance:" without it; a body with no hint at all
  # stays skip_no_acceptance. The marker names the lint result, so the manager
  # comments once per distinct result (compared with the latest posted lint comment only).
  if [ -z "$failed" ] && [ -z "$invalid" ] && [ "$st" = ready ]; then
    # the card read is linted on its acceptance field
    if printf '%s\n' "$read" > "$LINT_FILE"; then
      lint_out="$(bash "$FLEET_SCRIPTS/card-lint.sh" --read-file "$LINT_FILE")"; lint_rc=$?
      case "$lint_rc" in
        0) ;;
        1)
          lint="$(jq -Rn '[inputs]' <<<"$lint_out")" || { lint='[]'; failed="card-lint.sh $n (unparsable)"; }
          if [ "$has_acc" = true ] || [ "$(jq -r 'any(.[]; startswith("no-heading: found "))' <<<"$lint")" = true ]; then
            lint_gate=true
            digest="$(printf '%s\n' "$lint_out" | cksum | cut -d' ' -f1)"
            lint_marker="\"<!-- fleet-board:card-lint:$digest -->\""
            lint_commented="$(jq --argjson m "$lint_marker" '[(.comments // [])[] | (.body // "") | select(contains("<!-- fleet-board:card-lint:"))] | (last // "") | contains($m)' <<<"$read" 2>/dev/null)" \
              || failed="board-read.sh $n (unparsable comments)"
          else
            lint='[]'
          fi ;;
        *) failed="card-lint.sh $n" ;;
      esac
    else
      failed="card-lint.sh $n (cannot write the card body)"
    fi
  fi

  # File paths in the body's "## Scope" section: a backticked span, or a
  # plain-text token (leading "(" and trailing . , : ; ) stripped), with no
  # whitespace that holds a "/" or ends in an extension
  if [ -z "$failed" ]; then
    scope="${c_scope:-[]}"
  fi

  # A ready card's dependencies, its blocked_by field (only a card that could
  # start is looked up)
  has_deps=1; deps_cmd=parse-card
  if [ -z "$failed" ] && [ -z "$invalid" ] && [ "$st" = ready ] && [ "$has_acc" = true ] && [ "$lint_gate" = false ]; then
    # a card whose blocked_by is empty has no refs and no warnings: deps.sh has nothing to report
    if [ "$c_nodeps" = true ]; then has_deps=1
    elif printf '%s\n' "$read" > "$DEPS_FILE"; then has_deps=0; else has_deps=2; fi
    [ "$has_deps" -le 1 ] || failed="deps.sh parse-card $n (cannot write the card)"
  fi
  if [ -z "$failed" ] && [ "$has_deps" -eq 0 ]; then
    if out="$(bash "$FLEET_SCRIPTS/deps.sh" "$deps_cmd" "$DEPS_FILE")" \
       && refs="$(jq -c '.refs' <<<"$out" 2>/dev/null)" \
       && deps_warn="$(jq -c --argjson n "$n" '[.warnings[] | "#\($n): \(.)"]' <<<"$out" 2>/dev/null)"; then
      if [ "$refs" != '[]' ]; then
        if checked="$(bash "$FLEET_SCRIPTS/deps.sh" check "$n" "$refs" 2>"$NOTE_ERR")" \
           && deps_unmet="$(jq -c '.unmet' <<<"$checked" 2>/dev/null)" \
           && out="$(jq -c '.warnings' <<<"$checked" 2>/dev/null)" \
           && deps_warn="$(jq -c --argjson w "$out" '. + $w' <<<"$deps_warn" 2>/dev/null)"; then
          :
        else
          failed="$(sed -n 's/^deps-lookup-failed: //p' "$NOTE_ERR" | head -1)"
          [ -n "$failed" ] || failed="deps.sh check $n"
          deps_unmet='[]'; deps_warn='[]'
        fi
      fi
    else
      failed="deps.sh parse-card $n"; deps_warn='[]'
    fi
  fi

  # Stacking: only a Ready card with exactly one unmet dependency is looked up further
  if [ "$STACKING" = true ] && [ -z "$failed" ] && [ -z "$invalid" ] && [ "$st" = ready ] && [ "$has_deps" -eq 0 ] \
     && [ "$(jq -r 'length' <<<"$deps_unmet")" = 1 ]; then
    stack="$(stack_lookup "$deps_unmet")" || stack=null
    [ -n "$stack" ] || stack=null
  fi

  # A card past Ready whose note has stack carries the chain of its ancestors on every row, so its fix,
  # review, update_branch and land do not hold the cards it is stacked on
  if [ "$st" != ready ] && [ -z "$failed" ] && [ -z "$invalid" ] && [ "$(jq -r '(.stack | type) == "object"' <<<"$note")" = true ]; then
    stack="$(stack_chain "$note")" || stack=null
    [ -n "$stack" ] || stack=null
  fi

  # Land: a stacked child (note.stack, no attention) whose parent card is done is planned land. A failed
  # lookup reads as not done (the card keeps today's row).
  if [ "$STACKING" = true ] && [ -z "$failed" ] && [ -z "$invalid" ]; then
    case "$st" in
      in_progress|in_review|review_*)
        lparent="$(jq -r 'if (.stack | type) == "object" and .stack.attention == null and (.stack.parent | type) == "number"
                            and .stack.parent == (.stack.parent | floor) and .stack.parent > 0 then (.stack.parent | tostring) else "" end' <<<"$note" 2>/dev/null)" || lparent=""
        if [ -n "$lparent" ] && lread="$(bash "$FLEET_SCRIPTS/board-read.sh" "$lparent" 2>/dev/null)" \
           && [ "$(jq -r '.state // ""' <<<"$lread" 2>/dev/null)" = done ]; then
          land=true
        fi
        ;;
    esac
  fi

  # Premise check: a Ready card that could start (acceptance, lint clean, no unmet dependency)
  # is asked whether a file it names changed on the default branch since its stamp. A failed
  # lookup reads as not moved: the planner never fails on it.
  if [ "$PREMISE_CHECK" = true ] && [ -z "$failed" ] && [ -z "$invalid" ] && [ "$st" = ready ] && [ "$has_acc" = true ] \
     && [ "$lint_gate" = false ] && [ "$(jq -r 'length' <<<"$deps_unmet")" = 0 ]; then
    premise_moved="$(bash "$FLEET_SCRIPTS/premise.sh" moved "$n" 2>/dev/null | jq -c 'select(type == "object" and (.moved | type) == "boolean")' 2>/dev/null)" || premise_moved=null
    [ -n "$premise_moved" ] || premise_moved=null
  fi

  # a card of another repo carries that repo's review stages (the final plan reads stages from the row)
  local card_stages=null
  # and its merge policy and review round limit (null for a home-repo card: the planner uses the home config)
  local card_policy=null card_max=null
  if [ -n "$CARD_DIR" ]; then
    card_stages="$(jq -c '.review.stages // []' <<<"$FLEET_CFG")" || card_stages=null
    card_policy="$(jq -c '.merge.policy // null' <<<"$FLEET_CFG")" || card_policy=null
    card_max="$(jq -c '.review.max_rounds // null' <<<"$FLEET_CFG")" || card_max=null
  fi

  jq -cn --arg st "$st" --argjson n "$n" --argjson title "$title" --argjson card_labels "$card_labels" --argjson state_revision "$state_revision" --arg failed "$failed" --arg invalid "$invalid" \
    --arg outside "$outside" --argjson deps_unmet "$deps_unmet" --argjson deps_warn "$deps_warn" \
    --argjson has_acc "$has_acc" --argjson lint "$lint" --argjson lint_gate "$lint_gate" --argjson lint_commented "$lint_commented" --argjson lint_marker "$lint_marker" --argjson marker "$marker" --argjson note "$note" \
    --argjson pr "$pr" --argjson info "$info" --argjson mergeable "$mergeable" --argjson bm "$blocking_merged" --argjson amine "$accepted_mine" --argjson nhq "$nhq" --argjson drift "$drift" --argjson scope "$scope" --arg repo "${c_repo:-}" --argjson stack "$stack" --argjson stack_state "$stack_st" --argjson land "$land" --argjson premise_moved "$premise_moved" \
    --argjson card_stages "$card_stages" --argjson card_policy "$card_policy" --argjson card_max "$card_max" --argjson stage "$stage" --argjson next_stage "$next_stage" --argjson parallel "$parallel" --argjson stage_findings "$stage_findings" \
    '{number: $n, title: $title, state: $st, labels: $card_labels, state_revision:$state_revision,
      lookup_failed: (if $failed == "" then null else $failed end),
      invalid_note: (if $invalid == "" then null else $invalid end),
      outside_warning: (if $outside == "" then null else $outside end),
      deps_unmet: $deps_unmet, deps_warnings: $deps_warn,
      has_acceptance: $has_acc, lint: $lint, lint_gate: $lint_gate, lint_marker: $lint_marker,
      lint_commented: $lint_commented,
      skip_marker: $marker, note: $note, pr: $pr,
      pr_info: $info, mergeable: $mergeable, accepted_mine: $amine, blocking_merged: $bm, needs_human_qa: $nhq, drift: $drift, scope_paths: $scope, repo: (if $repo == "" then null else $repo end), stack: $stack, stack_state: $stack_state, land: $land, premise_moved: $premise_moved,
      card_stages: $card_stages, card_policy: $card_policy, card_max_rounds: $card_max, stage: $stage, next_stage: $next_stage, parallel_stages: $parallel, stage_findings: $stage_findings}'
}

if [ "$SETTLE" = true ]; then
  for n in $SETTLE_NUMS; do
    if READ="$(bash "$FLEET_SCRIPTS/board-read.sh" "$n")" \
       && ST="$(jq -r '.state // "none"' <<<"$READ" 2>/dev/null)" \
       && TITLE="$(jq -c '.title // ""' <<<"$READ" 2>/dev/null)"; then
      card_input "$ST" "$n" "$TITLE" "$READ" >> "$CARDS_FILE" || fb_die 1 "cannot build the plan input for card #$n"
    else
      card_input none "$n" '""' FAILED >> "$CARDS_FILE" || fb_die 1 "cannot build the plan input for card #$n"
    fi
  done
fi

# --candidates --card <n>: only the named card is read (board-read.sh, its column from that read) and no column is
# listed. Admitting new work needs the whole board for the Scope overlap check, so a card the table plans to start
# is printed as wait. A card outside the planned columns prints no row, as in the board-wide pass.
if [ -n "$ONE_CARD" ]; then
  if READ="$(bash "$FLEET_SCRIPTS/board-read.sh" "$ONE_CARD")" \
     && ST="$(jq -r '.state // "none"' <<<"$READ" 2>/dev/null)" \
     && TITLE="$(jq -c '.title // ""' <<<"$READ" 2>/dev/null)"; then
    case " ready in_progress in_review $(fb_stage_states | tr '\n' ' ') merging blocked human_qa " in
      *" $ST "*) card_input "$ST" "$ONE_CARD" "$TITLE" "$READ" >> "$CARDS_FILE" || fb_die 1 "cannot build the plan input for card #$ONE_CARD" ;;
    esac
  else
    card_input none "$ONE_CARD" '""' FAILED >> "$CARDS_FILE" || fb_die 1 "cannot build the plan input for card #$ONE_CARD"
  fi
fi

SEEN=" "
for st in $([ "$SETTLE" = true ] || [ -n "$ONE_CARD" ] || echo ready in_progress in_review $(fb_stage_states) merging blocked $([ "$CANDIDATES" = true ] && echo human_qa) $([ "$PREMISE_CHECK" = true ] && echo backlog)); do
  LIST="$(bash "$FLEET_SCRIPTS/board-list.sh" "$st")" || fb_die 1 "cannot list the $st column"
  # Backlog is listed only for the follow-ups that await a draft: the rest is dropped before any per-card read,
  # so the cost does not grow with the Backlog
  if [ "$st" = backlog ]; then
    LIST="$(jq -c 'if type == "array" then [.[] | select(.followup_draft == "pending")] else error("not a list") end' <<<"$LIST" 2>/dev/null)" \
      || fb_die 1 "cannot parse the $st column"
  fi
  ROWS="$(jq -r 'if type == "array" then .[] | "\(.number)\t\((.title // "") | tojson)" else error("not a list") end' <<<"$LIST" 2>/dev/null)" \
    || fb_die 1 "cannot parse the $st column"
  NUMS="$(printf '%s\n' "$ROWS" | cut -f1)"
  for n in $NUMS; do
    fb_valid_number "$n" || fb_die 1 "the $st column lists a non-numeric card: $n"
    case "$SEEN" in *" $n "*) continue ;; esac
    SEEN="$SEEN$n "
    TITLE="$(printf '%s\n' "$ROWS" | awk -F'\t' -v n="$n" '$1 == n { sub(/^[^\t]*\t/, ""); print; exit }')"
    [ -n "$TITLE" ] || TITLE='""'
    card_input "$st" "$n" "$TITLE" >> "$CARDS_FILE" || fb_die 1 "cannot build the plan input for card #$n"
  done
done

# Cards in Done or Won't Do that still hold pending follow-ups: nothing will
# file them now, so the plan warns, naming each title. A card that cannot be
# read or parsed is left out (these columns are not planned).
CLOSED_PENDING='[]'
if [ "$SETTLE" != true ] && [ "$CANDIDATES" != true ]; then
  for st in done wont_do; do
    LIST="$(bash "$FLEET_SCRIPTS/board-list.sh" "$st")" || continue
    for n in $(jq -r 'if type == "array" then .[].number else empty end' <<<"$LIST" 2>/dev/null); do
      fb_valid_number "$n" || continue
      READ="$(bash "$FLEET_SCRIPTS/board-read.sh" "$n" 2>/dev/null)" || continue
      case "$READ" in *pending_followups*) ;; *) continue ;; esac
      pnote="$(bash "$FLEET_SCRIPTS/note.sh" parse "$n" <<<"$READ" 2>/dev/null)" || continue
      CLOSED_PENDING="$(jq -c --argjson note "$pnote" --arg st "$st" --argjson n "$n" '
        ([($note.pending_followups.out_of_scope // [])[]?, ($note.pending_followups.bugs // [])[]?] | map(.title? | strings)) as $t
        | if ($t | length) == 0 then . else . + ["pending follow-ups on #\($n) were never filed (card is \($st)): \($t | join("; "))"] end' <<<"$CLOSED_PENDING")" || CLOSED_PENDING='[]'
    done
  done
fi

# Epics: the merged children not yet recorded (one epic.sh pending per plan; none without <board.dir>/epics)
EPIC_PENDING='[]'
EPIC_WARN=""
if [ "$SETTLE" != true ] && [ "$(fb_cfg epics.record)" = true ] && [ -e "$FLEET_ROOT/$(fb_cfg board.dir)/epics" ]; then
  if OUT_EPICS="$(bash "$FLEET_SCRIPTS/epic.sh" pending 2>/dev/null)" \
     && OUT_EPICS="$(jq -c 'if type == "array" then [.[] | select((.card | type) == "number" and (.epic | type) == "number")] else error("not a list") end' <<<"$OUT_EPICS" 2>/dev/null)"; then
    EPIC_PENDING="$OUT_EPICS"
  else
    EPIC_WARN="epics: epic.sh pending failed; no merged child of an epic is recorded this cycle"
  fi
  if [ -n "$ONE_CARD" ]; then
    EPIC_PENDING="$(jq -c --argjson n "$ONE_CARD" 'map(select(.card == $n))' <<<"$EPIC_PENDING")" || EPIC_PENDING='[]'
  fi
fi

# A lookup that failed on a GitHub rate limit fails the plan, so the wrapper
# waits out the reset (finish adds "resets at") instead of skipping the cards
if grep -qi 'rate limit' "$ERR_FILE" && jq -se 'any(.[]; .lookup_failed != null)' "$CARDS_FILE" >/dev/null 2>&1; then
  fb_die 1 "a GitHub lookup hit a rate limit; no plan printed"
fi

# Actual PR paths supplement declared scope only when admitting new work.
# Reuse the normal card snapshot; settle-only calls never need these lookups.
SCOPE_FILE="$(mktemp)" || fb_die 1 "cannot create scope input"
if [ "$SETTLE" != true ] && { [ "$CANDIDATES" = true ] || jq -es 'any(.[]; .state == "ready")' "$CARDS_FILE" >/dev/null; }; then
  while IFS= read -r active; do
    [ -n "$active" ] || continue
    n="$(jq -r '.number' <<<"$active")"
    pr="$(jq -r '.pr // empty' <<<"$active")"
    paths='[]'
    unknown=false
    if jq -e '.lookup_failed != null or .invalid_note != null' <<<"$active" >/dev/null; then
      unknown=true
    elif [ -n "$pr" ] && [ "$(jq -r '.pr_info.state' <<<"$active")" = OPEN ]; then
      if files="$(gh pr view "$pr" --repo "$FLEET_REPO" --json files,changedFiles)" \
        && paths="$(jq -ce 'if (.files | type) == "array" and (.changedFiles | type) == "number"
            and .changedFiles == (.files | length)
            and all(.files[]; (.path | type) == "string" and (.path | length) > 0)
            then [.files[].path] else error("incomplete file list") end' <<<"$files" 2>/dev/null)"; then
        :
      else
        paths='[]'; unknown=true
      fi
    fi
    jq -cn --argjson n "$n" --argjson paths "$paths" --argjson unknown "$unknown" \
      '{number:$n, paths:$paths, unknown:$unknown}' >> "$SCOPE_FILE" || fb_die 1 "cannot record scope input"
  done <<<"$(jq -c 'select(.state == "in_progress" or .state == "in_review" or .state == "merging" or .state == "human_qa" or .stage != null)' "$CARDS_FILE")"
fi

# supervisor.version_files: for each open PR in progress, in review or merging,
# the version files whose "version" keys the PR's own non-merge commits changed
# to a value not strictly above origin/<baseRefName> (version-lib.sh, the rule
# update-branch.sh uses). A card whose base, base ref or head commit cannot be
# read is held ("version check needs <ref>"), never read as current.
# Cost: one `gh pr view --json baseRefName` per such PR, and at most one
# `git fetch origin <bases> [refs/pull/<pr>/head...]` per 60 s, stamped in
# <git common dir>/fleet-board-version-fetch. A failed fetch does not fail the
# plan: it goes on with the local refs. Then local git log and git show per file.
VERSION_FILE="$(mktemp)" || fb_die 1 "cannot create version input"
VFILES="$(jq -c '.supervisor.version_files // []' <<<"$FLEET_CFG")" || fb_die 1 "cannot read supervisor.version_files"
if [ "$VFILES" != '[]' ]; then
  . "$FLEET_SCRIPTS/version-lib.sh"
  VL_JQ="$(cat "$FLEET_SCRIPTS/path-glob.jq" "$FLEET_SCRIPTS/versions.jq")" || fb_die 1 "cannot read path-glob.jq or versions.jq"
  VROWS="$(jq -c 'select((.state == "in_progress" or .state == "in_review" or .state == "merging" or .stage != null)
      and .pr != null and .pr_info.state == "OPEN" and (.pr_info.headRefOid | type) == "string")
      | {number, pr, head: .pr_info.headRefOid}' "$CARDS_FILE")" || fb_die 1 "cannot read the plan input"
  if [ -n "$VROWS" ]; then
    VTMP="$(mktemp -d)" || fb_die 1 "cannot create version scratch"
    : > "$VTMP/rows"
    VBASES=""; VPULLS=""
    while IFS= read -r vrow; do
      [ -n "$vrow" ] || continue
      vn="$(jq -r .number <<<"$vrow")"; vpr="$(jq -r .pr <<<"$vrow")"; vhead="$(jq -r .head <<<"$vrow")"
      vbase="$(gh pr view "$vpr" --repo "$FLEET_REPO" --json baseRefName --jq .baseRefName 2>/dev/null)" || vbase=""
      case "$vbase" in ''|*[!A-Za-z0-9/._-]*|-*) vbase="" ;; esac
      case "$vhead" in ''|*[!0-9a-f]*) vhead="" ;; esac
      printf '%s %s %s %s\n' "$vn" "$vpr" "${vhead:--}" "${vbase:--}" >> "$VTMP/rows"
      if [ -n "$vbase" ]; then case " $VBASES " in *" $vbase "*) ;; *) VBASES="$VBASES $vbase" ;; esac; fi
      if [ -n "$vhead" ] && ! git cat-file -e "$vhead^{commit}" 2>/dev/null; then VPULLS="$VPULLS refs/pull/$vpr/head"; fi
    done <<<"$VROWS"
    # At most one fetch per 60 s; a failed fetch leaves the local refs in use
    VSTAMP="$(fb_git_common_dir .)/fleet-board-version-fetch"
    vnow="$(date +%s)"; vlast="$(cat "$VSTAMP" 2>/dev/null)" || vlast=0
    case "$vlast" in ''|*[!0-9]*) vlast=0 ;; esac
    if [ -n "$VBASES$VPULLS" ] && [ $((vnow - vlast)) -ge 60 ]; then
      printf '%s\n' "$vnow" > "$VSTAMP" 2>/dev/null || true
      # shellcheck disable=SC2086 # the lists are validated words
      [ -z "$VBASES" ] || git fetch -q origin $VBASES >/dev/null 2>&1 || true
      # A missing pull ref fails its own fetch only, never the base fetch
      [ -z "$VPULLS" ] || git fetch -q origin $VPULLS >/dev/null 2>&1 || true
    fi
    while read -r vn vpr vhead vbase; do
      vneeds=""; vstale='[]'
      if [ "$vbase" = - ]; then vneeds="the base branch of PR #$vpr"
      elif ! git rev-parse -q --verify "refs/remotes/origin/$vbase^{commit}" >/dev/null 2>&1; then vneeds="origin/$vbase"
      elif [ "$vhead" = - ] || ! git cat-file -e "$vhead^{commit}" 2>/dev/null; then vneeds="the head commit of PR #$vpr"
      elif ! vlist="$(vl_files . "origin/$vbase" "$vhead" 2>/dev/null)"; then vneeds="the history of PR #$vpr"
      else
        while IFS= read -r vf; do
          [ -n "$vf" ] || continue
          case "$vf" in *.json) ;; *) continue ;; esac
          [ "$(jq -rn --arg p "$vf" --argjson g "$VFILES" "$VL_JQ"' $p | pg_match($g)')" = true ] || continue
          if [ "$(git cat-file -t "$vhead:$vf" 2>/dev/null)" != blob ] \
             || [ "$(git ls-tree "$vhead" -- "$vf" 2>/dev/null | cut -c1-6)" = 120000 ]; then
            vneeds="$vf at the head of PR #$vpr (the branch changed it, and it is missing)"; break
          fi
          if ! vch="$(vl_changes . "origin/$vbase" "$vhead" "$vf" "$VTMP" 2>/dev/null)"; then vneeds="the history of $vf"; break; fi
          [ -n "$vch" ] && [ "$vch" != '[]' ] || continue
          vstale="$(jq -c --arg f "$vf" '. + [$f]' <<<"$vstale")"
        done <<<"$vlist"
      fi
      jq -cn --argjson n "$vn" --argjson stale "$vstale" --arg needs "$vneeds" \
        '{number: $n, stale: $stale, needs: (if $needs == "" then null else $needs end)}' >> "$VERSION_FILE" \
        || fb_die 1 "cannot record version input"
    done < "$VTMP/rows"
    rm -rf "$VTMP"
  fi
fi
PATH_GLOB_JQ="$(cat "$FLEET_SCRIPTS/path-glob.jq")" || fb_die 1 "cannot read path-glob.jq"

# Provider stages whose API key variable is unset or empty (checked here, so
# jq never reads the environment); a provider with a null api_key_env is skipped
UNSET='[]'
while IFS="$(printf '\t')" read -r sname kenv; do
  [ -n "$sname" ] || continue
  case "$kenv" in ''|*[!A-Z0-9_]*|[0-9]*) continue ;; esac
  [ -n "${!kenv:-}" ] && continue
  UNSET="$(jq -c --arg s "$sname" '. + [$s]' <<<"$UNSET")" || fb_die 1 "cannot build the tick plan"
done <<<"$(jq -r '. as $c | (.review.stages // [])[] | select(.provider != null)
  | ($c.providers[.provider].api_key_env // empty) as $k | "\(.name)\t\($k)"' <<<"$FLEET_CFG")"

# merge.ignore_checks is judged against today (UTC; FLEET_BOARD_TODAY overrides it for tests)
TODAY="${FLEET_BOARD_TODAY:-$(date -u +%Y-%m-%d)}"
IGNORE_CHECKS_JQ="$(cat "$FLEET_SCRIPTS/ignore-checks.jq")" || fb_die 1 "cannot read ignore-checks.jq"

jq -s -c --slurpfile actual_scope "$SCOPE_FILE" --slurpfile version_scope "$VERSION_FILE" --argjson settle "$SETTLE" --argjson candidates "$CANDIDATES" --argjson no_start "$([ -n "$ONE_CARD" ] && echo true || echo false)" --argjson keepmerge "$KEEP_MERGE" --argjson cfg "$FLEET_CFG" --arg base "$BASE" --arg pre "$PREFLIGHT_WARNING" --arg note_sh "$FLEET_SCRIPTS/note.sh" --arg default_branch "$DEFAULT_BRANCH" --argjson unset "$UNSET" --argjson closed_pending "$CLOSED_PENDING" --argjson epic_pending "$EPIC_PENDING" --arg epic_warn "$EPIC_WARN" --arg today "$TODAY" "$IGNORE_CHECKS_JQ$PATH_GLOB_JQ"'
  # One shared rule (ignore-checks.jq) for every merge decision: the review rows and the merging row
  def green: .statusCheckRollup | ic_green($cfg.merge.ignore_checks; $today);
  # The red checks nothing ignores (name, detailsUrl), and whether any uncovered check is still pending
  def red_checks: [(.statusCheckRollup // [])[] | select(ic_red and ic_cover($cfg.merge.ignore_checks; $today) == null)
                   | {name: ic_name, detailsUrl: (.detailsUrl // .targetUrl // null)}];
  def any_pending: any((.statusCheckRollup // [])[]; ic_pending and ic_cover($cfg.merge.ignore_checks; $today) == null);
  def scope_key: sub("^(\\./)+"; "") | sub("/+$"; "");
  def overlap($left; $right):
    first($left[] as $a | $right[] as $b
      | ($a | scope_key) as $x | ($b | scope_key) as $y
      | select($x == "" or $y == "" or $x == $y or ($x | startswith($y + "/")) or ($y | startswith($x + "/")))
      | $a) // null;
  def slug: ascii_downcase | gsub("[^a-z0-9]+"; "-") | sub("^-+"; "") | sub("-+$"; "")
    | .[0:40] | sub("-+$"; "") | if . == "" then "card" else . end;
  def act($a; $r): {action: $a, reason: $r};
  # True when the open PR head is known and is not the commit the last review
  # saw. Compared by prefix, so an abbreviated sha on either side never reads
  # as a move (a false "moved" would plan a review every tick).
  def head_moved($c; $lr):
    ($c.pr_info.headRefOid // null) as $h | ($lr.sha // null) as $s
    | ($h | type) == "string" and ($s | type) == "string" and $h != "" and $s != ""
      and (($h | startswith($s)) or ($s | startswith($h)) | not);
  # The command a person runs after moving a skipped card by hand: the path is
  # absolute, and single-quoted when the shell would split or expand it
  # A review column: in_review, or the column of a configured stage ($c.stage set)
  def is_review($c): $c.state == "in_review" or $c.stage != null;
  # merging (merge.policy auto only): the card is past review, its PR is being merged
  def is_merging($c): $c.state == "merging";
  # The status the merger recorded for this PR head in mode $mode (after_merge or refusal), else null
  def merger_for($c; $n; $mode):
    ($n.merger // null) as $mg
    | if ($mg | type) == "object" and $mg.mode == $mode and ($mg.head | type) == "string"
         and (head_moved($c; {sha: $mg.head}) | not) then $mg.status else null end;
  # The conflicted files update-branch.sh recorded in the note (strings only)
  def conflict_files($n): [($n.conflicted_files // [])[]? | strings | select(. != "")];
  def reset_cmd($n): "bash \($note_sh | if test("\\A[A-Za-z0-9/._+:@-]+\\z") then . else @sh end) reset-failures \($n)";

  $cfg.review.max_rounds as $max
  # supervisor.scope_ignore: dropped from both sides of every overlap check (pg_drop,
  # the same rule as scopes.drop_ignored: a scope wholly ignored is kept)
  | ($cfg.supervisor.scope_ignore // []) as $ign
  | $cfg.models as $m
  | ($m.reviewer | if type == "object" then .model else . end) as $reviewer_model

  # The action table (AC1). $c is the card input, $n its note.
  | def decide($c; $n; $round):
      ($c.card_max_rounds // $max) as $max
      | ($c.card_policy // $cfg.merge.policy) as $policy
      | ($n.last_review) as $lr
      | ((($lr.critical // 0) + ($lr.important // 0))) as $ci
      # A stage column: its own max_rounds; an advisory stage findings count
      # as clean; its reviews are review_stage
      | ($c.stage.max_rounds // $max) as $smax
      | (if $c.stage.advisory == true then 0 else $ci end) as $ci_eff
      | (if $c.stage != null then "review_stage" else "review" end) as $ra
      | ($n.implementor_attempts // 0) as $tries
      | ($n.action_failures // 0) as $fails
      | ($n.last_action_error // "no error recorded") as $err
      | if $c.lookup_failed != null then act("skip"; "lookup failed: \($c.lookup_failed)")
        elif $c.invalid_note != null then act("skip"; "invalid manager note: \($c.invalid_note)")
        # A stacked card (note.stack) whose parent was closed without merging, or whose landing needs
        # attention, waits for a person, before every other row
        elif ($c.state == "in_progress" or is_review($c) or is_merging($c)) and ($n.stack | type) == "object"
             and ($c.stack_state.closed // false) == true
          then act("skip"; "stacked on #\($n.stack.parent), which was closed without merging; a person decides")
        elif ($c.state == "in_progress" or is_review($c) or is_merging($c)) and ($n.stack | type) == "object"
             and ($n.stack.attention // null) != null
          then act("skip"; "landing needs attention: \($n.stack.attention); a person decides")
        # A role session tripped the role guard: a person clears note.role_guard first
        elif ($n.role_guard.status // null) == "attention"
          then act("skip"; "role guard needs attention (\($n.role_guard.reason // "no reason recorded")); a person clears it")
        # A follow-up filed in Backlog awaits its draft (the listing keeps only those): the check session drafts it
        elif $c.state == "backlog" and $fails >= $max
          then act("skip"; "follow-up draft made no progress after \($fails) attempts: \($err)")
        elif $c.state == "backlog"
          then act("draft_followup"; "follow-up awaits a draft")
        # Never let failure limits or follow-ups move an unverified merge out
        # of review, where the headless recovery pass can still find it.
        elif (is_review($c) or is_merging($c)) and $c.pr_info.state == "MERGED" and $n.main_check.ok != true
          then act("verify_main"; "PR #\($c.pr) merged; successful main verification required")
        elif $n.pending_followups != null and ($c.state == "blocked" or ($n.pending_followups.pr // $n.pr // $c.pr) != null)
          then act("file_pending"; "pending follow-ups")
        elif ($c.state == "ready" or $c.state == "in_progress" or is_review($c) or is_merging($c))
             and $fails >= 2 * $max
          then act("skip"; "could not be blocked after \($fails) attempts: \($err)")
        elif ($c.state == "ready" or $c.state == "in_progress" or is_review($c) or is_merging($c))
             and $fails >= $max
          then act("block"; "no progress after \($fails) attempts: \($err)")
        elif $c.state == "blocked" and $n.blocking_pr != null and $c.blocking_merged == true and $fails >= $max
          then act("skip"; "unblock made no progress after \($fails) attempts: \($err)")
        elif $c.state == "ready" and $c.lint_gate
          then act("skip_card_lint"; "card lint failed: \([$c.lint[] | split(":")[0]] | unique | join(", "))")
        elif $c.state == "ready" then
          if $c.has_acceptance then
            if ($c.deps_unmet | length) > 0
            then (if $c.stack != null then act("start"; "ready, stacked on #\($c.stack.parent)")
                  else act("wait"; "waits for \([$c.deps_unmet[] | "\(.ref) (\(.status))"] | join(", "))") end)
            elif $cfg.premise_check.enabled == true and ($c.premise_moved.moved // false)
            then act("check_premise"; $c.premise_moved.reason)
            else act("start"; "ready, with acceptance criteria") end
          else act("skip_no_acceptance"; "no acceptance criteria") end
        # A stacked child whose parent card is done lands on the default branch (stack-land.sh), before
        # any conflict, fix, update_branch, start_review or review row; a stale conflicted_files does not stop it
        elif $c.land == true and ($c.state == "in_progress" or is_review($c))
          then act("land"; "#\($n.stack.parent) merged; land on \($default_branch)")
        # update-branch.sh recorded the files of an aborted conflicting merge: the
        # fixer resolves them (test files included), so update_branch is not
        # planned again while the PR still reads CONFLICTING
        elif ($c.state == "in_progress" or is_review($c)) and $c.pr != null
             and ($c.pr_info.state // null) == "OPEN" and conflict_files($n) != []
          then act("fix"; "merge conflicts in \(conflict_files($n) | length) file(s): \(conflict_files($n) | join(", "))")
        elif ($c.state == "in_progress" or is_review($c)) and $c.pr != null
             and ($c.pr_info.state // null) == "OPEN" and $c.mergeable == "CONFLICTING"
          then act("update_branch"; "PR #\($c.pr) has merge conflicts with its base branch")
        # A stacked card with a PR head that does not contain its parent branch head: merge the parent branch in
        elif ($c.state == "in_progress" or is_review($c)) and $c.pr != null
             and ($c.pr_info.state // null) == "OPEN" and ($n.stack | type) == "object" and ($c.stack_state.moved // false) == true
          then act("update_branch"; "parent branch \($n.stack.base) moved")
        elif $c.state == "in_progress" then
          if $c.pr != null then act("start_review"; "PR #\($c.pr) exists")
          elif $tries >= $max then act("block"; "implementor produced no PR after \($tries) attempts")
          else act("continue_implementor"; "no PR yet (\($tries) of \($max) implementor attempts)") end
        # merging: the merge itself. A merge_operation marker (merge-reviewed.sh, keyed form)
        # means the merge is in flight or was refused: the supervisor decides, not the planner.
        # The merger gates the way out: a merged, verified card plans finish only once note.merger
        # is {mode: after_merge, status: done} for this head (none yet: after_merge, the supervisor
        # starts the after-merge merger); a pending merge_refusal at this head plans merge_refusal
        # (the refusal merger) unless the merger asked for attention. A merge after a merger retry
        # carries retry_after (note.merge_retry.after), the time before which the supervisor holds it.
        # Attention moves the card to Blocked (blocked_from: merging), where it waits for a person; the Blocked row
        # skips it. The person moves the card out of Blocked (move.sh clears merger, merge_refusal and merge_retry).
        elif is_merging($c) then
          if $c.pr == null or $c.pr_info == null then act("skip"; "in merging, but no PR is known")
          elif $c.pr_info.state == "MERGED" then
            if $n.main_check.ok != true then act("verify_main"; "PR #\($c.pr) merged; successful main verification required")
            # The merger gates finish: only its after-merge result for this merge lets the card leave
            elif merger_for($c; $n; "after_merge") == "done" then act("finish"; "PR #\($c.pr) merged, main verified, merger done")
            elif merger_for($c; $n; "after_merge") == "attention" then act("skip"; "merger needs attention; a person decides")
            else act("after_merge"; "PR #\($c.pr) merged and main verified; the merger runs the after-merge steps") end
          elif $c.pr_info.state == "CLOSED" then act("block"; "PR #\($c.pr) closed without a merge")
          elif $c.pr_info.state != "OPEN" then act("skip"; "PR #\($c.pr) is \($c.pr_info.state | ascii_downcase) without a merge")
          # A stacked child merges after its parent does
          elif ($n.stack | type) == "object" then act("skip"; "waits for #\($n.stack.parent) to merge")
          elif $n.merge_operation != null then act("skip"; "merge in flight or refused; supervisor decides")
          # A keyed refusal leaves pending_merge at the same head: the merger session decides
          # (and clears merge_refusal), the planner must not re-plan the same refused merge every cycle
          elif ($n.merge_refusal.head // null) != null and (head_moved($c; {sha: $n.merge_refusal.head}) | not) then
            if merger_for($c; $n; "refusal") == "attention" then act("skip"; "merger needs attention; a person decides")
            else act("merge_refusal"; "merge of PR #\($c.pr) refused; the merger decides retry, fix or attention") end
          elif (($n.pending_merge.bumped_head // $n.pending_merge.head_sha) // null) != null and head_moved($c; {sha: ($n.pending_merge.bumped_head // $n.pending_merge.head_sha)})
            then act("skip"; "PR head \($c.pr_info.headRefOid[0:7]) differs from the journaled merge head \(($n.pending_merge.bumped_head // $n.pending_merge.head_sha)[0:7]); supervisor decides")
          # Nothing merges here that the review rows would not merge: a clean review (an advisory
          # stage findings count as clean, as in its column) covering this head, or a head moved
          # only by clean merges of main (the drift allowance of the review row) whose PR needs no human
          # QA; the PR not a draft, its checks green, and merge.policy auto.
          elif $policy != "auto" then act("skip"; "merge.policy is not auto; supervisor decides")
          elif $lr == null then act("skip"; "no review recorded for the merging card; supervisor decides")
          # Stages are routed per card: every routed stage needs its own clean record at the head
          # (next_stage names one that has none); $lr is the evidence record
          elif $c.next_stage != null
            then act("skip"; "routed stage \($c.next_stage) not reviewed yet; supervisor decides")
          elif ((($lr.stage // null) as $ls | any(($cfg.review.stages // [])[]; .name == $ls and .advisory == true)) | not) and $ci > 0
            then act("skip"; "the last review has \($ci) Critical/Important findings; supervisor decides")
          elif head_moved($c; $lr) and ($c.drift == null or $c.drift.unreviewed)
            then act("skip"; "PR head \($c.pr_info.headRefOid[0:7]) differs from the reviewed head \($lr.sha[0:7]); supervisor decides")
          elif $c.needs_human_qa != false
            then act("skip"; "human-QA need is \(if $c.needs_human_qa == true then "true" else "unknown" end); supervisor decides")
          elif $c.pr_info.isDraft then act("skip"; "PR #\($c.pr) is a draft; supervisor decides")
          elif ($c.pr_info | green | not) then act("skip"; "PR #\($c.pr) checks are not green; supervisor decides")
          else act("merge"; "PR #\($c.pr) open at the reviewed head, green checks, merge.policy auto") end
        elif is_review($c) then
          if $c.pr == null or $c.pr_info == null then act("skip"; "in review, but no PR is known")
          elif $c.pr_info.state == "MERGED" then
            if $n.main_check.ok != true then act("verify_main"; "PR #\($c.pr) merged; successful main verification required")
            else act("finish"; "PR #\($c.pr) merged and main verified") end
          elif $c.pr_info.state != "OPEN" then act("skip"; "PR #\($c.pr) is \($c.pr_info.state | ascii_downcase) without a merge")
          # A record from another stage (or from in_review) never counts
          elif $lr == null or ($lr.round // 0) < $round or ($lr.stage // null) != ($c.stage.name // null)
            then act($ra; if $c.stage != null then "round \($round) of \($c.stage.name) not reviewed yet" else "round \($round) not reviewed yet" end)
          # Commits landed after a review with findings (a fixer whose report
          # was never reconciled, or a person): review them; never fix again.
          # A head moved only by clean merges of main (the drift allowance, as in
          # the merge rows) goes to the fixer: re-reviewing it repeats the findings.
          # An accept by another login is not honored: its baseline is not trusted
          elif $ci_eff > 0 and $n.accepted != null and $c.accepted_mine == false
            then act($ra; "accept by \($n.accepted.login) is not honored (not the authenticated login); review PR head \($c.pr_info.headRefOid[0:7]) before fixing again")
          elif $ci_eff > 0 and head_moved($c; $lr) and ($c.drift == null or $c.drift.unreviewed)
            then act($ra; "PR head \($c.pr_info.headRefOid[0:7]) differs from the round \($round) review at \($lr.sha[0:7]); review the new commits before fixing again")
          # Re-review instead of fixing again: a fixer that re-ran the finding and
          # could not reproduce it (note.last_fix, for this round), or a card a
          # person moved back to In review from Blocked (the note still says
          # blocked) with the head still the reviewed one. The finding may be
          # stale; fixing it again would only block again.
          elif $ci_eff > 0 and ($n.last_fix | type) == "object" and $n.last_fix.status == "not_reproducible"
               and ($n.last_fix.round // $round) == $round
            then act($ra; "the round \($round) fixer could not reproduce the finding; review PR head \($c.pr_info.headRefOid[0:7]) again before fixing")
          elif $ci_eff > 0 and $n.state == "blocked"
            then act($ra; "moved back from Blocked; review PR head \($c.pr_info.headRefOid[0:7]) again before fixing")
          # A clean review covers a later head only when every commit since is a
          # clean merge of main (review-drift.sh); a lookup that failed reads as not covered
          elif $ci_eff == 0 and head_moved($c; $lr) and ($c.drift == null or $c.drift.unreviewed)
            then act($ra; "PR head \($c.pr_info.headRefOid[0:7]) has commits after the round \($round) review at \($lr.sha[0:7]) that are not clean merges of the base; review them before merging")
          # The evidence reviewer counts its own finding rounds (note.finding_rounds.evidence; a note without
          # the count reads as the card round, the limit in force before this counter); a stage column still reads the card round
          elif $ci_eff > 0 and (if $c.stage != null then $round else (($n.finding_rounds.evidence.count // $round)) end) >= $smax
            then act("block"; "\($ci) Critical/Important findings survive round \($round) of \($smax)\(if $c.stage != null then " in \($c.stage.name)" else "" end)")
          elif $ci_eff > 0 then act("fix"; "\($ci) Critical/Important findings in round \($round)")
          # Clean (or advisory) and current: a next stage comes before the tail
          # In in_review the routed stages review in parallel (review_stage rows), never one after another
          elif $c.next_stage != null and $c.state == "in_review"
            then act("review_stage"; "routed stage \($c.next_stage) not reviewed yet at this head")
          elif $c.next_stage != null then act("advance_stage"; "review clean; next stage \($c.next_stage)")
          # Clean, current, no stage left: a stacked child waits for its parent to merge
          elif ($n.stack | type) == "object" then act("wait"; "waits for #\($n.stack.parent) to merge")
          elif $c.needs_human_qa == true then act("to_human_qa"; "no Critical/Important findings; needs human QA")
          elif $c.needs_human_qa != false then act("skip"; "human-QA need unknown")
          elif $c.pr_info.isDraft then act("mark_ready"; "no Critical/Important findings; PR is a draft")
          elif $policy == "auto" and ($c.pr_info | green) then act("merge"; "clean review, green checks, merge.policy auto")
          elif $policy == "auto" and ($c.pr_info | any_pending | not) and ($c.pr_info | red_checks | length) > 0
               and (($c.pr_info.headRefOid // "") | type == "string" and test("^[0-9a-f]{40}$")) then
            ($c.pr_info | red_checks | map(.name) | join(", ")) as $names
            | ($c.pr_info.headRefOid // "") as $h
            | if ($n.checks_rerun.sha // null) != null and ($h | type) == "string" and $h != "" and $n.checks_rerun.sha == $h
              then act("checks_failed"; "PR #\($c.pr) checks still red at \($h[0:7]) after a re-run (\($names))")
              else act("rerun_checks"; "PR #\($c.pr) checks failed at \($h[0:7]) (\($names)); re-running the failed jobs once") end
          else act("wait"; "waiting for a human merge or green checks") end
        elif $c.state == "blocked" then
          ($c.pr == null and $n.pr == null) as $no_pr
          | ($n.no_pr_returns // 0) as $returns
          # A card a merger attention blocked waits for a person, whatever its blocking PR does
          | (if $n.blocked_from == "merging" then act("skip"; "blocked, waiting for a person")
             elif $n.blocking_pr != null and $c.blocking_merged == true then act("unblock"; "blocking PR #\($n.blocking_pr) merged")
             # The implementor blocked it before opening a PR: nothing to save, and blocked_by and the premise
             # check hold it in Ready until it can start
             elif $no_pr and $n.blocked_from == "in_progress" and $n.blocking_pr == null and $n.no_progress_block != true
             then act("unblock"; "blocked with no PR; back to Ready")
             else act("skip"; "blocked") end) as $b
          # The returns of a card with no PR are bounded, and so is an unblock of one that keeps failing
          | if $no_pr and $b.action == "unblock" and $returns >= $max
            then act("skip"; "unblock made no progress after \($returns) attempts")
            elif $no_pr and $b.action == "unblock" and $fails >= $max
            then act("skip"; "unblock made no progress after \($fails) attempts: \($err)")
            else $b end
        else act("skip"; "state \($c.state) is not planned") end;

  map(. as $c | (first($actual_scope[] | select(.number == $c.number)) // {paths:[],unknown:false}) as $actual
    | .scope_paths = ((.scope_paths // []) + $actual.paths | unique)
    | .scope_unknown = $actual.unknown
    # version files whose PR head version is not above the base (supervisor.version_files)
    | (first($version_scope[] | select(.number == $c.number)) // {stale: [], needs: null}) as $vs
    # supervisor.version_bump: merge - the merge lane raises the version, so only a card bound for
    # Human QA (merged by a person, never in the lane) is kept above the base by update_branch
    | .version_stale = (if ($cfg.supervisor.version_bump // "pr") == "merge" and .needs_human_qa != true then [] else ($vs.stale // []) end)
    | .version_needs = $vs.needs) as $all
  | $all
  # Open cards (in_progress, in_review and every review stage column) and the lowest card number whose table
  # action is merge: in settle mode only that card merges; otherwise every such card plans merge and the
  # scheduler admits one at a time
  | [$all[] | select(.state == "in_progress" or is_review(.) or is_merging(.))] as $open
  | (first($open[] | select(.scope_unknown)) // null) as $unknown_scope
  | (any($all[]; .pr_info.state == "MERGED" and .note.main_check.ok != true)) as $verify_pending
  | ([$all[] | select(decide(.; (.note // {}); ((.note // {}).round // 0)).action == "merge" and (.version_stale | length) == 0 and .version_needs == null)
      | .number] | min) as $merger
  | [ .[] | . as $c | ($c.note // {}) as $n
    | ($n.round // 0) as $round
    # Models (AC6.2): from escalate_after_rounds on, implementor and fixer use
    # models.escalation, or the reviewer model when that is null
    | ($round >= $m.escalate_after_rounds) as $esc
    | ($m.escalation // ($m.reviewer | strings)) as $emodel
    | {implementor: (if $esc then $emodel else $m.implementor end),
       reviewer: $m.reviewer,
       fixer: (if $esc then $emodel else $m.fixer end)} as $models
    | (($c.title // "") | slug) as $slug
    | decide($c; $n; $round) as $d00
    # A ready card that would start waits when an open card names one of its Scope paths
    | (if ($d00.action == "start" or $d00.action == "check_premise")
        then (first($open[] | select(.number != $c.number) | . as $o
                # a stacked child is not held by the scope of its ancestors
                | select(((($c.stack // {}).ancestors // []) | index($o.number)) == null)
                | overlap(($c.scope_paths // [] | pg_drop($ign)); ($o.scope_paths // [] | pg_drop($ign))) as $p
                | select($p != null) | {num: $o.number, path: $p}) // null)
        else null end) as $ov
    | (if ($d00.action == "start" or $d00.action == "check_premise") and (($c.scope_paths // []) | length) == 0 then act("wait"; "Scope lists no paths")
       elif $d00.action == "start" and $unknown_scope != null then act("wait"; "Scope unknown for #\($unknown_scope.number): PR file lookup failed or incomplete")
       elif $ov != null then act("wait"; "Scope overlaps #\($ov.num) on \($ov.path)")
       elif ($d00.action == "review" or $d00.action == "review_stage" or $d00.action == "merge") and $c.version_needs != null
         then act("wait"; "version check needs \($c.version_needs)")
       elif ($d00.action == "review" or $d00.action == "review_stage" or $d00.action == "merge") and ($c.version_stale | length) > 0
         then act("update_branch"; "version not above base: \($c.version_stale | join(", "))")
       elif $d00.action == "merge" and $verify_pending
         then act("wait"; "successful main verification required before another merge")
       elif $settle and $d00.action == "merge" and $merger != $c.number
         then act("wait"; "one merge per tick: #\($merger) merges first")
       elif (($c.state // "") | startswith("review_")) and $d00.action != "skip"
         then act("move_to_review"; "retired column \($c.state); move back to in_review, keeping reviewed_stages")
       else $d00 end) as $d0
    # Settle mode keeps only the steps that start no agent
    | (if $settle | not then $d0
       elif ($d0.action == "to_human_qa" or $d0.action == "advance_stage" or $d0.action == "block" or $d0.action == "mark_ready" or $d0.action == "skip" or ($keepmerge and ($d0.action == "merge" or $d0.action == "verify_main"))) then $d0
       elif $d0.action == "start_review" then act("move_to_review"; "\($d0.reason); move to in_review without dispatching")
       else act("skip"; "\($d0.action) waits for the next tick") end) as $d
    # A failed preflight holds every card: no role runs, nothing is recorded
    | (if $pre != "" and $d.action != "skip"
       then act("wait"; "preflight failed; nothing is planned until the environment works")
       else $d end) as $d
    # A provider stage whose key variable is unset holds review_stage: the call
    # would exit 3 every tick. fix and advance_stage are unaffected.
    | (if $d.action == "review_stage" and $c.stage != null and $c.stage.provider != null
          and ($c.stage.name as $sn | any($unset[]; . == $sn))
       then act("wait"; "stage \($c.stage.name): \($cfg.providers[$c.stage.provider].api_key_env) is not set")
       else $d end) as $d2
    | ($d2.action != $d.action) as $keyheld
    | $d2 as $d
    | ({key_held: $keyheld, number: $c.number, title: $c.title, state: $c.state, action: $d.action, reason: $d.reason,
       branch: ($n.branch // "fleet/\($c.number)-\($slug)"),
       worktree: ($n.worktree // "\($base)/\($c.number)-\($slug)"),
       pr: $c.pr, head_sha: $c.pr_info.headRefOid, round: $n.round, models: $models, escalated: $esc,
       # merge after a merger retry: the time before which the supervisor holds it
       retry_after: (if $d.action == "merge" and ($n.merge_retry.after | type) == "string"
                        and (head_moved($c; {sha: $n.merge_retry.head}) | not)
                     then $n.merge_retry.after else null end),
       # merge: the red checks that merge goes past (the driver records them in the note)
       ignored_checks: (if $d.action == "merge" then ($c.pr_info.statusCheckRollup | ic_used($cfg.merge.ignore_checks; $today)) else null end),
       stack: (if $d.action == "start" or $c.state != "ready" then $c.stack else null end),
       waiting_on: (if $c.state == "ready" and $d.action == "wait" then [$c.deps_unmet[].ref] else null end),
       needs_human_qa: (if is_review($c) or is_merging($c) then $c.needs_human_qa else null end),
       # fix on a conflicted card: its findings are the conflicted files
       findings: (if $d.action == "fix" and conflict_files($n) != []
                  then [conflict_files($n)[] | {severity: "Important", text: "merge conflict in \(.)"}]
                  else null end),
       # rerun_checks / checks_failed: the red checks the driver re-runs or reports; review / review_stage: the red
       # checks each reviewer report counts its lap against (note.review_laps)
       red_checks: (if $d.action == "rerun_checks" or $d.action == "checks_failed" or $d.action == "review"
                       or $d.action == "review_stage"
                    then ($c.pr_info | red_checks) else null end),
       drift: ($c.drift // null),
       # advance_stage: the stage being entered; a stage column: its stage
       stage: (if $d.action == "advance_stage"
               then first(($c.card_stages // $cfg.review.stages)[] | select(.name == $c.next_stage))
               else ($c.stage // null) end),
       comment_needed: (if $d.action == "skip_no_acceptance" then ($c.skip_marker | not)
                        elif $d.action == "skip_card_lint" then ($c.lint_commented | not)
                        else null end),
       lint: (if $d.action == "skip_card_lint" then $c.lint else null end),
       lint_marker: (if $d.action == "skip_card_lint" then $c.lint_marker else null end),
       pending_wait: ($n.pending_followups != null and $d.action != "file_pending" and $c.lookup_failed == null),
       outside_warning: $c.outside_warning, deps_warnings: ($c.deps_warnings // [])}) as $row
    # Parallel review: an in_review card plans the evidence reviewer (review) and one review_stage
    # per routed stage that has not reported at this head, all on the same head. The rows share the card number.
    | ($c.card_max_rounds // $max) as $max
    | ($c.parallel_stages // []) as $ps
    # One fixer pass: once every routed reviewer has a record at the head, a fix row carries the
    # Critical and Important findings of all of them (the evidence reviewer, and each non-advisory
    # stage), each labelled with its reviewer. While a stage is still to report, the card plans
    # that review, not the fix.
    | ($c.stage_findings // []) as $sf
    | (if $c.state == "in_review" and (($c.card_stages // $cfg.review.stages) | length) > 0 and $row.action == "fix" and $row.findings == null
       then [($n.last_review.findings // [])[]? | select(type == "object" and (.severity == "Critical" or .severity == "Important"))
             | {severity, text: (.text // ""), reviewer: "evidence"}] as $efs
            | (if ($efs | length) > 0 then $efs
               else [{severity: (if ($n.last_review.critical // 0) > 0 then "Critical" else "Important" end),
                      text: "\(($n.last_review.critical // 0) + ($n.last_review.important // 0)) Critical/Important findings; see the evidence report",
                      reviewer: "evidence"}] end)
       else [] end) as $evf
    | def stage_rows:
        $ps[] as $pe | $pe.name as $sn | first(($c.card_stages // $cfg.review.stages)[] | select(.name == $sn)) as $sg
        | ($sg.provider != null and any($unset[]; . == $sn)) as $held
        | $row + {key_held: $held, stage: $sg, pass: $pe.pass,
                  action: (if $held then "wait" else "review_stage" end),
                  reason: (if $held then "stage \($sn): \($cfg.providers[$sg.provider].api_key_env) is not set"
                           else "round \($round) of \($sn) not reviewed yet; reviews run in parallel at this head" end),
                  findings: null};
      # A review loop: the reviewers reported again and again at this head with the same red checks and no fixer
      # between (the driver counts the laps in note.review_laps). A third lap plans one block instead of reviewers.
      ($c.pr_info.headRefOid // "") as $lh
      | ([$c.pr_info | red_checks | .[].name] | unique) as $lc
      | (($n.review_laps | type) == "object" and ($lh | type) == "string" and ($lh | test("^[0-9a-f]{40}$"))
         and $n.review_laps.sha == $lh and (($n.review_laps.checks // []) | type == "array")
         and ((($n.review_laps.checks // []) | unique) == $lc)
         and (($n.review_laps.count // 0) | type == "number" and . >= 3)) as $looping
      | [if $c.state == "in_review" and ($row.action == "fix" or $row.action == "review" or $row.action == "review_stage") then
        if ($ps | length) == 0 then
          (if $row.action == "review" then $row
           elif $row.action == "fix" and $row.findings != null then $row
           elif (($evf + $sf) | length) > 0
           then ($evf + $sf) as $all
                # a reviewer with findings blocks the card when its own count of finding rounds has reached its limit
                | ([$all[].reviewer] | unique
                   | map(. as $rn
                         | (if $rn == "evidence" then $max else (first(($c.card_stages // $cfg.review.stages)[] | select(.name == $rn)).max_rounds // $max) end) as $lim
                         | (if $rn == "evidence" then ($n.finding_rounds.evidence.count // $round) else ($n.finding_rounds[$rn].count // 0) end) as $cnt
                         | select($cnt >= $lim)
                         | "\($rn): findings after \($cnt) round\(if $cnt == 1 then "" else "s" end) (max_rounds \($lim))")) as $over
                | if ($over | length) > 0
                  then $row + {action: "block", stage: null, findings: null, reason: ($over | join("; "))}
                  else $row + {action: "fix", stage: null, findings: $all,
                          reason: "\($all | length) Critical/Important findings from \([$all[].reviewer] | unique | length) reviewer(s) in round \($round)"} end
           elif $row.action == "fix" then $row
           else $row + {action: "wait", reason: "routed stage review pending; no stage to plan", stage: null} end)
        elif $row.action == "fix" and ($evf | length) == 0 then $row
        else
          ((if $row.action == "review" then $row else empty end), stage_rows)
        end
      else $row end] as $rows
      | if $c.state == "in_review" and $looping and any($rows[]; .action == "review" or .action == "review_stage")
        then $row + {action: "block", stage: null, findings: null, pass: null, red_checks: ($c.pr_info | red_checks),
                     reason: "review loop: reviewed \($n.review_laps.count) times at \($lh[0:7]) with no fixer between; red checks: \(if $lc == [] then "none" else ($lc | join(", ")) end)"}
        else $rows[] end
  ] as $planned
  # --candidates --card: a single card is planned without the board, so it never starts
  | ($planned | map(if $no_start and .action == "start"
      then . + {action: "wait", reason: "a Ready card starts only in the board-wide pass (the Scope overlap check needs the whole board)", waiting_on: [], stack: null}
      else . end)) as $planned
  # Reserve only starts that actually survived every gate. A waiting card
  # contributes no reservation, so it cannot unnecessarily serialize others.
  | (if $candidates then {cards:$planned} else reduce ($planned | sort_by(.number)[]) as $card ({cards:[], reserved:[]};
      (first($all[] | select(.number == $card.number)).scope_paths // [] | pg_drop($ign)) as $paths
      | (if $card.action == "start" then
          first(.reserved[] | . as $r
            | select(((($card.stack // {}).ancestors // []) | index($r.number)) == null)
            | overlap($paths; $r.paths) as $p
            | select($p != null) | {number:$r.number,path:$p}) // null
         else null end) as $overlap
      | if $overlap != null then
          .cards += [$card + {action:"wait", reason:"Scope overlaps #\($overlap.number) on \($overlap.path)", waiting_on:[], stack:null}]
        else .cards += [$card]
          | if $card.action == "start" then .reserved += [{number:$card.number,paths:$paths}] else . end
        end) end) as $selected
  | $selected.cards as $cards
  # a merged child of an epic that is not recorded: one record_epic row, for a card the plan does not hold
  | ($cards + [$epic_pending[] | .card as $c | select(any($cards[]; .number == $c) | not)
      | {number: .card, title: "", state: "done", action: "record_epic", reason: "merged child of E\(.epic) is not recorded",
         epic: .epic, pr_url: .pr_url, failures: (.failures // 0), branch: null, worktree: null, pr: null, head_sha: null,
         round: null, models: null, escalated: false, needs_human_qa: null, stage: null, comment_needed: null, stack: null, deps_warnings: []}]) as $cards
  | (if $candidates then
       {schema_version:2,warnings:(ic_expired($cfg.merge.ignore_checks; $today) + (if $epic_warn != "" then [$epic_warn] else [] end)),candidates:[$cards[] as $card
         | (first($all[] | select(.number == $card.number)) // {state: $card.state}) as $source
         | (first($actual_scope[] | select(.number == $card.number)) // {paths:[],unknown:false}) as $actual
         | ([$source.labels[]? | (if type == "object" then .name else . end)
             | select(. == "fleet:priority:high" or . == "fleet:priority:normal" or . == "fleet:priority:low")] | unique) as $priority_labels
         | {number:$card.number,repo:($source.repo // $cfg.board.repo),action:$card.action,reason:$card.reason,
            preconditions:{state:$source.state,head_sha:$card.head_sha,round:$card.round,stage:$card.stage,dependencies:$source.deps_unmet,state_revision:$source.state_revision},
            declared_paths:($source.scope_paths // []),actual_paths:($actual.paths // []),scope_complete:(($actual.unknown // false) | not),
            dependencies:($source.deps_unmet // []),stage:$card.stage,head_sha:$card.head_sha,round:$card.round,
            priority:(if ($priority_labels|length)>1 then "conflict" elif ($priority_labels|length)==1 then ($priority_labels[0]|sub("fleet:priority:";"")) else "normal" end),
            priority_conflict:(($priority_labels|length)>1),state_revision:$source.state_revision,
            stack:$card.stack,title:$card.title,state:$card.state,branch:$card.branch,worktree:$card.worktree,pr:$card.pr,
            models:$card.models,escalated:$card.escalated,findings:$card.findings,waiting_on:$card.waiting_on,
            needs_human_qa:$card.needs_human_qa,comment_needed:$card.comment_needed,lint:$card.lint,
            lint_marker:$card.lint_marker,ignored_checks:$card.ignored_checks,retry_after:$card.retry_after,
            red_checks:$card.red_checks,pass:$card.pass}
           + (if $card.epic != null then {epic:$card.epic,pr_url:$card.pr_url} else {} end)]}
     else
  {dispatchable: (($settle | not) and ($pre == "") and any($cards[];
        (.action != "skip" and .action != "wait" and .action != "file_pending" and .action != "skip_no_acceptance" and .action != "skip_card_lint")
        or ((.action == "skip_no_acceptance" or .action == "skip_card_lint") and .comment_needed == true))),
     warnings: (
       (if $pre != "" then [$pre] else [] end)
       + ic_expired($cfg.merge.ignore_checks; $today)
       + (if $m.implementor == $reviewer_model
        then ["implementor and reviewer share model \($m.implementor); the reviewer shares the writer'"'"'s blind spots"]
        else [] end)
       + (if $m.escalation != null and $m.escalation == $reviewer_model
          then ["escalation and reviewer share model \($m.escalation); the escalated writer shares the reviewer'"'"'s blind spots"]
          else [] end)
       + [$cards[] | select(.action == "skip" and (.reason | startswith("lookup failed")))
          | "#\(.number): \(.reason)"]
       + [$cards[] | select(.action == "skip" and (.reason | test("without a merge$")))
          | "#\(.number): \(.reason)"]
       + [$cards[] | select(.action == "skip" and (.reason | startswith("invalid manager note: ")))
          | "#\(.number): \(.reason); fix or replace it (note.sh put)"]
       + [$cards[] | select(.action == "skip" and .reason == "in review, but no PR is known")
          | "#\(.number): \(.reason)"]
       + [$cards[] | select(.action == "skip" and .reason == "human-QA need unknown")
          | "human-QA need unknown for #\(.number)"]
       + [$cards[] | select(.action == "skip" and (.reason | startswith("could not be blocked after ")))
          | "#\(.number): \(.reason); fix the board, move the card by hand, then run: \(reset_cmd(.number))"]
       + [$cards[] | select(.action == "skip" and (.reason | startswith("unblock made no progress after ")))
          | "#\(.number): \(.reason); move the card by hand, then run: \(reset_cmd(.number))"]
       + [$cards[] | select(.drift != null and .drift.merge) | "#\(.number): unreviewed_merge: PR head \(.drift.head[0:7]) contains a merge of main made after the last review at \(.drift.from[0:7])"]
       + [$cards[] | select(.drift != null and .drift.test_edit) | "#\(.number): test_edit_after_review: commits after the last review at \(.drift.from[0:7]) touch a test file"]
       + [$cards[] | select(.outside_warning != null) | .outside_warning]
       + [$cards[] | .deps_warnings[]]
       + [$cards[] | select(.pending_wait) | "pending follow-ups on #\(.number) wait for a PR"]
       + $closed_pending
       + (if $epic_warn != "" then [$epic_warn] else [] end)
       # Once per provider stage acted on whose key is unset: a held review_stage,
       # fix in it, or advance_stage into it (the following review_stage waits)
       + ([$cards[] | select((.key_held or .action == "fix" or .action == "advance_stage")
                             and .stage != null and .stage.provider != null
                             and (.stage.name as $s | any($unset[]; . == $s)))
           | "stage \(.stage.name): \($cfg.providers[.stage.provider].api_key_env) is not set; provider reviews will fail"]
          | reduce .[] as $w ([]; if any(.[]; . == $w) then . else . + [$w] end))),
     cards: [$cards[] | del(.key_held, .pending_wait, .outside_warning, .deps_warnings, .drift, .retry_after)]}
     end)
' "$CARDS_FILE" || fb_die 1 "cannot build the tick plan"
