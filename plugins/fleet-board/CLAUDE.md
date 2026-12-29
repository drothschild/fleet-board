# fleet-board

Last verified: 2026-11-12

## Purpose

Turns a local card board into a work queue for coding agents. A command-line supervisor
(`scripts/supervisor.sh`) plans each card's next action and runs it; role agents (implementor, reviewer, fixer,
merger) work in worktrees; a PreToolUse hook enforces the human-QA and merge gates. The tick system (the `tick` and
`run` skills, the headless wrapper and the manager agent) was removed in 0.26.0.

This public repo carries only the clean-room specs from the implementation plan, under
`docs/implementation-plans/2026-09-28-fleet-board/specs/`. The plan itself, its rehearsal
notes and its handoff stay in the author's private repo, so references to them below have
no file here. The gate's residual bypasses and false positives are listed in the README's
`## Gates`.

## Contracts

- **Local store.** The board is always local: cards are JSON files under `board.dir`
  (default `.fleet-board`). Callers use only the `scripts/board-*.sh` contract scripts
  (`read`, `list`, `move`, `create`, `comment`, `note`, `cache-clear`). Each validates its
  arguments (exit 2 on usage), loads config, and execs `scripts/adapters/local/<verb>.sh`.
  There is no `board.backend`: `config.sh` exits 5 on `board.backend`, `board.project_number`
  and `board.project_owner`, pointing at `scripts/import-github.sh`. The github-labels and
  github-projects adapters, `cards.sh` and `migrate-to-local.sh` are gone; no script under
  `scripts/` or `hooks/` calls `gh issue`, `gh label`, `gh project` or GraphQL, except the
  read-only importer `import-github.sh` (pinned by `test-no-github-board.sh`). `list` reads
  every card file, has no truncation rule and fails closed (exit 1) when a file is
  unparsable; `--allow-truncated` is accepted and ignored.
  Card JSON keys: `number`, `title`, `body` (prose only), `state` (canonical, else read as
  null with a warning), `labels`, `acceptance` (array of strings), `blocked_by` (array of
  card numbers on this board), `pr_url`, `pr_url_source` (`note`, `person` or null),
  `created_at`, `updated_at`, `next_comment_id`, `comments`, `proposal` (null, or `{kind: rewrite|close, head, at, ...}` set by `premise-settle.sh propose`; a `rewrite` from the Architect also carries `source: "architect"` and `from: "backlog"|"ready"`), `premise` (null, or `{sha, at, by}` stamped by create, edit of acceptance or Scope, move into ready, or `premise.sh stamp`; `FLEET_BOARD_ACTOR=supervisor` stops edit and move stamping), `premise_recheck` (true, or absent: `premise.sh clear <n>` sets it with `premise` null when an epic's record names the card under `## Affects`; while it is true a person's move from Backlog into Ready, or edit of Scope or acceptance, does not stamp (a person's move into Ready from Blocked or a later column still stamps, so a card whose check failed can be started without one); every stamp write removes it: `premise.sh stamp`, the move and edit stamps, `premise-settle.sh approve`), `epic` (a positive integer naming an existing epic, or absent: `board-create.sh --epic <id>`, `edit.sh --epic <id>` with an empty id clearing it, an `epic` on an `import-plan.sh` card; `fl_check_epic` in `epic-lib.sh` refuses an unknown or malformed id with exit 2 before anything is written, and `import-plan.sh` refuses one with exit 1 before its table (a null `epic` there means none); setting it never re-stamps; `read` and `list` rows return the id or null, and any other stored value reads as null). Every write goes through
  `fl_write_card` under `fb_lock`. `fl_split_body` moves `## Acceptance` and `## Depends on`
  sections out of a body into the fields (first real heading wins, not inside a fence);
  `read` returns the stored prose and the fields side by side, never a rendered section.
  `blocked_by` naming a missing card or the card itself is refused on write (exit 2). A
  dependency outside this board stays in the body as prose. `migrate-card-fields.sh
  [--dry-run]` upgrades an older store in place (idempotent).
- **Epics.** An epic is a record for a change that spans several cards: `<board.dir>/epics/<id>/epic.json`
  `{id, title, state: open|closed, repo, intent, design_rev, conversation, attention: [{reason, card, at}],
  created_at, updated_at, exported}`, with `design.md` and `log.jsonl` beside it, and `<board.dir>/epics/next`
  the next id. The first `epic.sh create` makes `epics/`; a store without it has no epics and needs no migration.
  `epic.sh create|read|list|set-intent|set-state|clear-attention|record|approve-design|fail|pending|relations|report` (exit 0 done, 1 failure, 2 usage, 3 `epic E<id>
  does not exist`, 4 a stale `--expect-rev`) is the only writer; writes go through `fl_write_epic` (`adapters/local/epic-lib.sh`, refuses
  anything but one object with that id, state open or closed, string title and intent, integer design_rev and an
  attention array: `fl_epic_shape_ok`) under `fl_epic_lock`, and a file without that shape is read as absent.
  `design.md` and `log.jsonl` reach jq as files, never as arguments. The stored `state` is only `open` or `closed`; `complete` is derived on `read`/`list` (`effective_state`:
  at least one child, every child done or dropped, every Done child with a `pr_url` has a `log.jsonl` line whose
  `card` is its number) and never stored. A child is a card whose `epic` is the id; its `progress` is `waiting`
  (backlog, or ready with a `blocked_by` card not done), `ready`, `in_flight` (in_progress, in_review, a stage
  state, merging, human_qa), `blocked`, `done` or `dropped` (wont_do).
  `record <id> <card> <json-file> [--design-file <f>] [--expect-rev <n>]` appends one `log.jsonl` line for a merged child
  from exactly one of `{pr, merge_commit, built, decisions, departures, intent}` (line `{card, pr, merge_commit, at, built,
  decisions, departures, design_rev}`; a string `intent` adds attention `contradicts the intent: <text>`), `{unrecorded:
  true, pr}` (attention `not recorded: the record session failed 3 times`) or `{skipped: <reason>, pr}` (no attention);
  any other content is exit 2. A non-empty `--design-file` (only with the first shape) copies `design.md` to
  `revisions/<rev>.md` (none at rev 0), writes the new design and raises `design_rev`; the line carries the new number.
  Refusals, exit 1 with nothing written: the card's `epic` is not the id, the card already has a line (`card C<n> is
  already recorded in E<id>`), a missing or empty design file; exit 4 `E<id> is at design revision <a>, not <b>`. All
  checks run under the epic's lock before the first write; design, `epic.json` and the log are moved into place together
  (`commit_epic` puts back what it moved on a failure). `approve-design <id> <file>` is the revision step alone. `fail
  <id> <card>` raises the card's count in `failures.json` and prints it; `record` removes it. `pending` prints `[{epic,
  card, pr_url, failures}]` for each done card with an existing epic, a `pr_url` and no log line, by number; a card whose
  epic cannot be read is left out with `fleet-board: warning: card C<n> names epic E<id>, which cannot be read`; `[]`
  without `epics/`, exit 1 when `epics/` cannot be read. `relations <id>` prints `{touches: [{epic, paths}], waits_on:
  [{epic, child, on}], waited_on_by: [{epic, child, on}]}` over open epics (`--all`: one object keyed by id), from children not
  done or wont_do. Overlap is tick-plan's rule on `FB_SCOPE_JQ` paths, except that a Scope whose every path is in
  `supervisor.scope_ignore`, or that names no path, touches nothing (`pg_drop` keeps such a list); a Scope of only `./` is the
  whole repository (`scopes.drop_blank`), printed as `./`. A `body`, `blocked_by` or `repo` of the wrong type does not fail it. `report <id>` prints markdown from the
  record alone. The page serves both at `GET /api/epics/<id>/relations` and `/report` (plain text), and `GET /api/epics`
  rows add `touches` and `waits_on` (epic ids).
  Canonical states (`FB_STATES` in `board-lib.sh`, set by `fb_load_config`, not a
  constant): backlog ready in_progress in_review human_qa blocked done wont_do
  (stages are not states); board names come from `board.states.*` or the default.
- **Active marker** (`fb_mark_active` in `board-lib.sh`). `worktree.sh create|review`
  and `stage-review.sh` write `<board.dir>/active/<n>`; the `comment` verb removes it
  for validated CLI role reports. Web comments and notes leave it in place. `stage-review.sh`
  also removes its marker in its EXIT trap. The page lights a card while its marker exists and a
  supervisor is running; the board server never removes a marker (the supervisor owns them, see
  below). A failed write or removal is a warning.
- **Manager note** (`scripts/note.sh get|parse|put|merge|reset-failures|fail`). One comment per
  card, starting with `FB_MARKER`, holding one fenced JSON block. Trust boundary: only a
  marker comment authored by `fb_login` counts (`FLEET_BOARD_USER`, else `$USER`, else `id -un`, with no `gh` call, exit 1 when all are empty; the boundary is filesystem access); `get` validates fields
  that could steer shell commands (`pr`, `branch` = `fleet/<n>-<slug>`, absolute `worktree`
  inside the worktrees base, integer counters, control-char-free `last_action_error`) and
  treats an invalid note as `{}` with a warning. `put`/`merge` refuse to write an invalid
  note; `merge` refuses to overwrite a stored invalid one. Review-stage fields: `stage`
  (null or a stage name), `reviewed_stages` (list of names), `last_review.stage` and
  `last_review.provider` (null for an In Review or agent-stage record), each validated
  against `^[a-z][a-z0-9_]*$` (`provider` also allows `-`). `review_passes` (null or an object) counts, per
  reviewer, the clean passes at the current head; `finding_rounds` (null or an object) counts, per reviewer,
  its own rounds with findings. `reviews` (null or an object) keeps
  each reviewer's latest report beside `last_review`, keyed `evidence` (the In Review evidence reviewer) or
  the stage name, so parallel reviewers at one head never overwrite each other. In in_review the planner
  and the driver (`driver.review_for`) judge a stage on `reviews[<stage>]` and the evidence reviewer on
  `last_review`, unless that holds a stage's record, then on `reviews.evidence`. An accept.sh baseline
  or a refused merge's record in `last_review` is therefore kept. A conflict resolution and a refused
  merge reset `reviews`. `review_laps` (null or `{sha, checks, count, seen}`) counts review laps at one head:
  each reviewer report at a 40-hex head adds its key (`evidence`, the stage name, or `<stage>#<pass>`) to
  `seen`; a key already in `seen` ends the lap (`count + 1`, `seen` restarts with it); another head or another
  set of red checks (the row's `red_checks` names) restarts at 1; every fixer report and a review-loop block
  set it to null.
  Stacking fields (config `stacking.enabled`, default false, boolean): `stack` (null, else
  `parent` positive integer, `base` a `fleet/<n>-<slug>` branch, `start` 40-hex, `attention` null
  or at most 300 characters without a control character) and `landed` (null, else `parent`
  positive integer, `parent_head`, `squash` and `sha` each 40-hex); an invalid one makes the
  note `{}` with a warning naming the field.
  Note-to-card mirror: the local `note` verb copies the note's `pr` into the card's `pr_url`
  (`https://github.com/<board.repo>/pull/<pr>`, `pr_url_source: note`); `pr: null` clears a
  note-sourced URL. A URL a person set (`pr_url_source: person`) is kept unless a note names
  a different PR. An unparsable note leaves `pr_url` unchanged and warns.
- **Tick plan** (`scripts/tick-plan.sh`). Prints one JSON plan: an action per card from a
  single jq decision table (start, continue_implementor, start_review, review, fix,
  mark_ready, merge, verify_main, finish, after_merge, merge_refusal, rerun_checks, checks_failed, to_human_qa, file_pending, block, unblock,
  skip, skip_no_acceptance, skip_card_lint, wait, advance_stage, review_stage, check_premise, draft_followup, record_epic).
  With `epics.record` (default true; `models.architect_record`, default sonnet) and `<board.dir>/epics` present, each
  card `epic.sh pending` lists gets one more row after the table: `record_epic`, reason `merged child of E<id> is not
  recorded`, `state: done`, `epic: <id>` (also in `--candidates`, whose row carries `epic` only for it, and in
  `--candidates --card <n>` for that card); `epic.sh pending` runs at most once per plan and never in `--settle-merge`,
  and a failure plans nothing for epics and adds one plan warning. `tests/tick-plan-lib.sh` `setup_case` writes
  `epics.record: false` unless the case's extra YAML sets `epics:`; `epic_case` builds an epic and a Done child. With `premise_check.enabled` it also lists Backlog and keeps only the rows whose `followup_draft` is `pending` before any per-card read; such a card plans `draft_followup` (reason `follow-up awaits a draft`; `skip` once `action_failures` reaches `review.max_rounds`). A clean, current review in In Review
  with `merge.policy: auto`, a non-draft PR, no human QA need, no pending check and a red check that
  `merge.ignore_checks` does not cover plans `rerun_checks` (no `checks_rerun` for the PR head: the driver runs
  `gh run rerun <id> --failed` per red check and notes `checks_rerun {sha, checks, at}`) or, with `checks_rerun.sha`
  at the head, `checks_failed` (the driver records the red checks as one Important finding in `last_review` and as the
  evidence record in `reviews`, keeping every other reviewer's record, so the planner plans `fix`). Both rows, in the plan and in `--candidates` (from which the supervisor admits), carry `red_checks` (each red check's `name` and `detailsUrl`), as do `review` and `review_stage` rows (the checks a lap is counted against); a `review_stage` row there also carries its `pass`. Neither starts an agent. Review loop: an in_review card whose planned rows hold a `review` or `review_stage` while `review_laps.count` is 3 or more at the PR head with the same red check names plans one `block` instead (reason `review loop: reviewed <count> times at <sha7> with no fixer between; red checks: <names or none>`, carrying `red_checks`); the driver moves it to Blocked, clears `review_laps` and posts one comment naming the full head sha, each red check and its URL, and how to release the card (fix the cause on the PR branch, then move it back to In Review). Precedence: failed lookup, invalid note, file_pending,
  the `action_failures` rules, then the table. `action_failures` bound: at `max_rounds`
  consecutive no-progress actions the card is blocked; at `2*max_rounds` (or `max_rounds`
  for a blocked card awaiting unblock) it is skipped for a person, who clears it with
  `note.sh reset-failures <n>`. tick-plan only reads the count; the supervisor's driver writes it.
  Blocked with no PR: a Blocked card with no PR, `blocked_from: in_progress`, no `blocking_pr` and no
  `no_progress_block` (so the implementor blocked it before opening a PR) plans `unblock`, reason
  `blocked with no PR; back to Ready`; in Ready, `blocked_by` and the premise check hold it until it can
  start. Cards with a PR, cards blocked from ready, in_review, a review stage or merging, and the
  supervisor's own no-progress blocks (`no_progress_block: true`, set by the driver's `block` for a
  `no progress after ...` reason or any block from in_progress) stay Blocked. The returns stop at
  `review.max_rounds`: the driver counts each unblock of a card with no PR in `note.no_pr_returns`, which
  no action's reset clears, and once it reaches the limit an unblock that is due (this one or a merged
  `blocking_pr`) is a `skip`, `unblock made no progress after <k> attempts`, with a warning.
  `note.sh reset-failures <n>` clears the count and the mark.
  `tick-plan.sh --settle-merge <n>...` (merge-reviewed.sh's planner) plans only the named cards
  (read with `board-read.sh`, no column listed) through the same table, keeping only steps that
  start no agent plus `merge` and `verify_main`: `to_human_qa`, `block` and `mark_ready` stay,
  `start_review` becomes `move_to_review` (only settle mode emits it), and every other action is
  a `skip`. A settle plan is never dispatchable. The by-hand `--settle` flag and the by-hand settle script were
  removed in 0.27.0 (run beside a supervisor, it wrote the board outside the gate and the run lock).
  Reviewed heads only: an in_review PR whose head moved past `last_review.sha` plans
  `review`, not `mark_ready`, `to_human_qa` or `merge`, unless every commit since
  is a merge of the base (second parent on `origin/HEAD`, else `origin/main`) whose tree
  equals the `git merge-tree` result for its parents, or, with `supervisor.version_files`
  set, a version-only change: a single-parent commit that changes only whole-line
  `"version"` values in version files, or a merge of the base that differs from the
  automatic merge only that way. Only the top-level `version` and `plugins[].version` may
  change, each to semver strictly above the old value (a merge: the three-way result, or above both sides);
  every other `"version"` must equal the three-way result, and no key may be repeated
  (`scripts/review-drift.sh <reviewed-sha> <head-sha> [--landing <parent_head>:<squash>]` prints `reviewed` or
  `unreviewed`; a failed check reads as unreviewed). With `--landing` (the pair from the note's `landed`; `tick-plan.sh`
  and the gate pass it) two more kinds of merge count: the bridge commit (second parent the squash, the squash on the
  default branch, `parent_head` an ancestor of its first parent, its tree equal to `stack-bridge.sh tree <repo>
  <parent_head> <first parent> <squash>`) and a clean merge whose second parent is an ancestor of `parent_head`;
  a malformed pair counts as none. `update-branch.sh` keeps `last_review` as it is.
- Every script the supervisor runs (`scripts.run_argv`, `spawn_argv`) sees `FLEET_BOARD_ACTOR=supervisor`; it is
  never set in `os.environ`, which every role session copies. `board-list.sh` rows carry `state`, `pr_url` and `epic`.
- **Premise check** (`premise_check.enabled`, default true; `models.checker`, default sonnet).
  With it on, a Ready card that would plan a non-stacked `start` (acceptance, lint clean, no unmet
  dependency) asks `premise.sh moved <n>` and plans `check_premise` instead when it returns
  `moved` true, with its reason (`ground moved: <path>`, `no premise stamp`, `premise stamp commit is
  unknown`) as the plan reason. `moved` is false with no default head (no `origin`). The `Scope lists
  no paths` wait still comes first, and the Scope-overlap wait applies too: a card held by an open card's Scope plans `wait` (`Scope overlaps #<n>`), not `check_premise`, until the holder is gone. The supervisor runs
  `check_premise` (`CardDriver._do_check_premise`): `worktree.sh premise <n>` makes a detached checkout
  `<base>/<n>-premise_check` of the default branch, and a session with no agent file (`Read,Write,Bash,Grep,Glob`
  through `--tools`, placed before `--permission-mode`; `models.checker`) gets the instructions in
  `scripts/supervisor/defaults/premise-check-prompt.md`. Its final reply is checked with `parse-report.sh --role
  checker --mode check`; the driver posts an accepted report and `_settle_premise` acts on it. `go` stamps
  `premise.sh stamp <n> --by check --sha <head worktree.sh printed>` and records note `premise_check`
  `{head, verdict, at}`. `needs` (`_premise_needs`) reads the named card with `board-read.sh`: when it is in flight (`ready`, `in_progress`, `in_review`, any `review_*`, `merging`, `human_qa`), not already in `blocked_by`, and neither it nor a card it depends on (any depth) depends on this card, the driver runs `premise.sh add-dep <n> <m>`, comments `Premise check: needs #<m>, which is <state>. Added as a dependency.` and leaves the card Ready with no stamp. Otherwise (`backlog`, `done`, `wont_do`, missing, the card itself, already listed, or a cycle) `_premise_question` moves the card to Blocked, writes the note `blocked_from: ready` with `action_failures` 0, and comments `Waiting for a person: the premise check could not settle this card.` plus the reason. `built` and `stale` reach the owner as one proposal: the driver stores it with `premise-settle.sh propose <n> <file>` (the only call it makes to that script), moves the card to Blocked (`blocked_from: ready`), and comments `Waiting for a person: close as already built?` (a `close` proposal, only when the evidence covers every acceptance item and names none the card lacks, listing each item with its command and output) or `Waiting for a person: approve this rewrite?` (a `rewrite` proposal from a `stale` verdict that has one: the summary, then the current and proposed Scope and acceptance). A `built` verdict with missing or unknown items, and a `stale` one with no proposal, ask `Waiting for a person: the premise check could not settle this card.` with the reason and store nothing. Only `go` writes a stamp. The fleet never moves a card to done or rewrites its Scope or acceptance on a verdict: `premise-settle.sh approve <n>` (Blocked, `rewrite` proposal whose Scope names a path: replaces the body's `## Scope` and the acceptance, keeps `blocked_by`, clears `proposal`, moves to ready, stamps `by approve` with the proposal's `head`), `confirm <n>` (Blocked, `close` proposal: label `fleet:closed-as-built`, done) and `reject <n>` (clears `proposal`, leaves the state) are run by a person (gate rule G4); a `rewrite` proposal with `source: "architect"` (it must carry `from`, `backlog` or `ready`; `from` without that source, another `source`, or a `source` on a `close` proposal is exit 2) is approved into its `from` instead of ready, and its `reject` on a Blocked card moves the card to `from`; `propose` of an Architect proposal on a card holding one with no `source` exits 1 (`card C<n> already has a premise-check proposal`) and stores nothing, while a second Architect proposal replaces the first (the board server, not this script, moves such a card to Blocked); `confirm` and `reject` append `{card, decision, at}` to `<board.dir>/premise-decisions.jsonl`, and a person's move out of Blocked (not `FLEET_BOARD_ACTOR=supervisor`) clears the proposal as a `reject`. An empty reply, a twice-rejected report
  and any other failure count one `action_failures` with the error `premise check failed: <first line>; move the
  card to Ready to start it without a check`. A digest of the card's state, body, acceptance and `blocked_by`
  is kept at launch and compared at the end: a change drops the verdict (one `premise` event, no stamp, no move,
  no failure); a comment or note write is not a change. A checker's `Out of scope:` and `Bugs found:` lines file
  nothing. `tests/tick-plan-lib.sh` `setup_case` writes `premise_check.enabled: false` unless the case's extra YAML sets the key.
- **Epic record** (`record_epic`, `CardDriver._do_record_epic`, role `architect`, mode `record`). The driver first
  reads the pull request named by the row's `pr_url` (`gh pr view <n> --repo <host/owner/repo from the URL> --json
  state,mergeCommit`): `CLOSED` runs `epic.sh record <epic> <n> <file>` with `{skipped: "pull request was closed
  without merging", pr}` and starts no session; `OPEN`, any other state or a failed read writes nothing and ends with
  one `epic` event (it is planned again). `MERGED` reads the epic (`epic.sh read`, keeping `design_rev`), makes
  `worktree.sh epic <n>` (`<base>/<n>-epic_record`, the premise checkout's behaviour) and starts a session with no agent
  file (`models.architect_record`, never escalated; the instructions are `defaults/epic-record-prompt.md`). Its inputs
  (`_SECTIONS['architect']`, the paths first so no card or report text can stand in for them): the card number,
  `Mode` record, `Design out`, `Checkout`, then the card, `Pull request` (`#<pr>, merged as <sha>`), `Role reports` (every
  comment with `## Status` and a `VERIFIED:` line, oldest first, each under `From <author> at <time>:`), `Epic intent`
  (`E<id>: <title>` then the intent), `Epic design` (`revision <n>` then the design), `Epic log` (`C<card>: <built>` then
  `  - decision:`/`  - departure:` lines; `skipped`/`not recorded` entries), `Sibling cards` (the epic's other children in
  Backlog or Ready with no `pr_url`, read with `board-read.sh`: `C<n> <state> <title>`, its Scope, its numbered
  acceptance), the scripts dir and the config. `Design out` is `<log dir>/epic-record/<card>-<ms>.md`, outside the
  checkout and the store, deleted when the action ends. The report is checked with `parse-report.sh --role
  architect --mode record`; `_settle_epic` posts it, runs `epic.sh record <epic> <n> <file> --expect-rev <rev read at
  launch>` (`{pr, merge_commit, built, decisions, departures, intent}`; `--design-file <design out>` when `design` is
  `revised`), then for each `affects` number that the sibling list held and that `board-read.sh` still shows in Backlog or
  Ready with no `pr_url` runs `premise.sh clear <m>` (event `E<id>: C<m> will be checked before it starts`); any other
  number, or a sibling that started meanwhile, is one event and nothing else. Follow-up lines file nothing.
  Failures count on the epic, never on the card: an empty reply, a twice-rejected report, a `revised` report with a
  missing or empty design file, a non-zero `epic.sh record` (exit 4, a stale revision, included), a failed `worktree.sh
  epic` or another `_Fail` (`_failed`, `_rejected_twice`) run `epic.sh fail <epic> <n>`; at a printed count of 3 the
  driver runs `epic.sh record` with `{unrecorded: true, pr}`. It never writes the card's note, never moves the card,
  `loop._count_exception` writes no `action_failures` for `record_epic` (only its event), and `loop._note_cancelled`
  (a cancel) writes no `cancelled` note and makes no move back for it. A tripped role guard (the
  session changed `.fleet-board.yml`) pauses the board with an `attention` event and no note write. The usage line is a
  card line: `column` done, `action` record_epic, `role` architect.
- **The Epic section** (`CardDriver._epic_text`). For a card whose `epic` (from `board-read.sh`) is set, every
  implementor, reviewer, fixer and checker dispatch runs `epic.sh read <id>` once and adds the input `epic`, label `Epic`,
  as the last section of `_SECTIONS` for those four roles (the intent and design are Markdown that may hold any heading):
  `E<id>: <title>`, `### Intent` and the intent, `### Design (revision <n>)` and the design; for the checker (modes
  `check` and `draft`) also `### As-built log` in the `_epic_log_text` form. A provider implementor and a provider
  evidence reviewer get the same text as a file: the driver puts `--epic-file <file>` first in the script's arguments,
  and `implementor-run.sh` adds it as the prompt's last section `## Epic`, `evidence-review.sh` after the card as
  `Epic of this card:`. A stage reviewer (agent or provider) and the merger get no epic. A card with no epic makes no
  `epic.sh` call and has no section. A read that fails (non-zero exit, a timeout, or no integer `design_rev`) gives no
  section and one `epic` event `E<id> could not be read for C<n>`; the action goes on. No file under `agents/` mentions
  the section; whether a role acts on it is checked only by a paid behavioral run.
- **Follow-up drafts** (`premise_check.enabled`). `file-followups.sh` files every new card in Backlog (whatever `followups.status` says) with `--followup-file`, which `board-create.sh` and `adapters/local/create.sh` store as the card's `followup`: `{draft: pending|done|failed, kind: bug|out_of_scope, entry: <the parsed item>, from: <card number>}`, and posts neither "Filed in Backlog" comment. With the check off the card is filed as before and has no `followup` field. `board-read.sh` returns `followup` (a record of another shape reads as `null`) and `board-list.sh` rows carry `followup_draft`. `draft_followup` (`CardDriver._do_draft_followup`, role `checker`, mode `draft`) runs the check session with the entry, the filing card's number and a `#<n> <state> <title>` line for every other card, closed ones included. `_settle_draft` acts on the verdict: `duplicate` #n (must exist and not be the card; else a failed draft) and `fixed` move the card to Won't do with `Follow-up draft: duplicate of #<n>.` or `Follow-up draft: already fixed on the default branch.` plus the evidence; `drafted` runs `premise.sh apply-draft <n> <file>` (writes `## Why` and `## Scope`, replaces the acceptance, sets `followup.draft` done, no stamp), `card-lint.sh <n>` (via `c.soft`: exit 1 is a lint failure) and `premise.sh stamp <n> --by check --sha <head>`. The card goes to Ready only for `followup.kind: bug`, a repro result `failed`, a passing lint, `followups.auto_ready: bugs` (`none` keeps every draft in Backlog) and `State.take_auto_ready(followups.auto_ready_cap)` (default 5, counted per supervisor run and shown in the snapshot as `followups_auto_ready: {count, cap}`); else one comment `Drafted; left in Backlog: <reason>.` names the first reason. A draft that fails (`action_failures`) `review.max_rounds` times runs `premise.sh set-followup <n> failed` and comments `Follow-up draft failed after <count> attempts; left as filed. A person writes the criteria and moves it to Ready.`; the card is then not planned again.
- **Declared Scope parsing.** `tick-plan.sh` reads a card's `## Scope` section for backticked
  spans and plain-text path tokens (no whitespace, holding a `/` or ending in an extension;
  leading `(` and trailing `.,:;)` stripped). A token ending in `/` is a directory scope.
- **Scope reservations.** A normal plan supplements open cards' declared Scope paths
  with their complete PR file lists when ready cards exist. Missing or truncated PR
  paths hold new starts, while existing work can continue. Selected starts reserve
  scope in ascending card-number order; a waiting card reserves nothing. Normalized
  directory scopes cover descendants with path-boundary matching. `start_review`, `review`,
  `review_stage`, `update_branch`, `land`, `after_merge`, `merge_refusal`, `merge`, `rerun_checks`, `checks_failed`, `check_premise`, `draft_followup` and `record_epic` (`scheduler.SCOPE_FREE_ACTIONS`) reserve no scope and are never
  scope-checked against other cards; they still take a slot and one action per card, except that one card's
  reviewer actions (`scheduler.REVIEWER_ACTIONS`: `start_review`, `review`, `review_stage`) run together, one per
  reviewer (the evidence reviewer, one per stage): the scheduler holds a running reviewer's own row, and holds
  every other action of the card (a fix, an update_branch, a start, a merge) while any reviewer runs, and the
  reviewers while any of those runs. At most one `record_epic` per `epic` is admitted, none beside a running one of that
  epic (`E<id> is recording C<n>`): `state.Action.epic`, copied by `driver.begin` from the row when a positive integer,
  reaches the scheduler through `loop._active_claims` (the key only when set). `State.active` keeps the card's first action, `State.actions_for(card)` all
  of them, `State.end(card, action)` ends one, and the snapshot lists the further ones under `also`. The card's
  marker stays until its last action ends. `worktree.sh review <n> <pr> <stage>` gives a stage reviewer its own
  checkout `<n>-review-<stage>` (and copy), so reviewers never share one. It first removes the card's stage checkouts and copies whose stage is no longer in the configured `review.stages` (built-ins merged, disabled dropped), as `remove` does; a path resolving outside the base is left with a warning. Settle plans do
  not fetch scope files or start workers. Every overlap check (the scheduler,
  `state.reserve`, and tick-plan's Ready-card checks) first drops paths matching
  `supervisor.scope_ignore`; a scope wholly ignored is kept. Globs are
  segment-wise (`*` never crosses `/`, `**` spans segments), defined once per
  language: `scripts/path-glob.jq` and `scopes.glob_regex`, pinned equal by a
  parity test over `fixtures/glob-cases.json`.
- **Stacked start** (`stacking.enabled`, default false; off changes nothing). `tick-plan.sh` plans a
  Ready card start, reason `ready, stacked on #<parent>`, instead of wait when exactly one dependency is
  unmet, its status is in_review, human_qa, merging or `review_*`, the parent's note (`note.sh get`) has a
  valid branch and pr, and `gh pr view <pr> --json state` says OPEN; any failed lookup keeps today's wait
  reason, and the note and PR state are read only for a Ready card with exactly one unmet dependency. The
  row's `stack` is `{parent, base, ancestors}` (`base` the parent's branch, `ancestors` the parent then each
  further note `stack.parent`, at most 20 hops, stopping on a repeat); every other row has `stack` null, and
  `--candidates` rows carry the key. A child's start is not held by the Scope of its `ancestors`, but is by
  every other card, siblings included: the Ready-card Scope check and the plan's reservations in
  `tick-plan.sh`, the scheduler's reservation and occupied checks (`stack.ancestors` of the candidate), and
  `State.reserve(card, paths, ignore=None, exempt=())`, where owners in `exempt` are not overlap-checked
  (`loop._begin` passes the row's ancestors). Suite: `tests/test-stack-plan.sh`.
- **Stacked start branch and PR retarget.** `worktree.sh create <n> <branch> <path> [<start-branch>]`: the
  start branch must match `fleet/<n>-<slug>` (else exit 2); a branch that exists neither locally nor on origin is
  created from origin's copy of it, and a missing one exits 1 (`fleet-board: origin/<start-branch> does not
  exist`) with no worktree and no branch; an existing branch ignores the argument. The driver's `start` for a
  row with `stack` passes `stack.base` as that fourth argument and merges the note's `stack`
  `{parent, base, start (the sha of origin's copy of the base), attention: null}`; `start_review` for a card
  whose note has `stack` runs `gh pr edit <pr> --repo <repo> --base <stack.base>` before `review-stages.sh
  route`, and a failed edit fails the action with `route` not called. A row with `stack` null and a card without
  `stack` behave as before.
- **Stacked child follows its parent** (rows for a card whose note has `stack`, stacking on or off; with
  `stacking.enabled` off nothing else changes). `tick-plan.sh`, for a card in in_progress, a review column or
  merging: (1) parent card wont_do, or the parent's PR CLOSED: skip, `stacked on #<parent>, which was closed
  without merging; a person decides`, before every row except an invalid note; (2) `stack.attention` set: skip,
  `landing needs attention: <attention>; a person decides`; (3) PR open and origin's copy of `stack.base` exists
  but its head is not an ancestor of the PR head (`git merge-base --is-ancestor`, after a fetch of the base
  throttled to one per 60 s per branch): update_branch, `parent branch <stack.base> moved`, planned after the
  CONFLICTING row; (4) review clean and current with no stage left, where an unstacked card plans
  to_human_qa, mark_ready or merge: wait, `waits for #<parent> to merge`; (5) merging: skip, `waits for
  #<parent> to merge`. A failed parent lookup is a failed lookup (the card is skipped). A stacked card with no
  review yet is still planned review. `review-drift.sh <reviewed-sha> <head-sha> [--also-base <ref>]`: a clean
  merge whose second parent is an ancestor of the ref counts as a clean merge of the default branch (its
  subject need only say merge); a ref that does not resolve after one fetch prints unreviewed. `tick-plan.sh`
  and the gate pass `--also-base origin/<stack.base>` for a card whose note has `stack`.
  `worktree.sh review <n> <pr> [<stage>] [<base-branch>]`: a `fleet/<n>-<slug>` argument makes `base` the
  merge-base of origin's copy of that branch and the head (exit 1 when origin lacks it); the driver passes
  `stack.base` for a card with `stack`. `update-branch.sh` retargets a stacked card's PR to `stack.base` (`gh pr edit --base`) when the PR targets another branch and origin has `stack.base` (never under `--lane-bump`), and then merges that as its base, so the fixer, which merges the PR's base, merges the branch the update merges; its conflict error names the ref that conflicted. Suites: `tests/test-stack-plan.sh`, `test-review-drift.sh`,
  `test-worktree.sh`, `test-gate.sh`, `driver_cases.py`.
- **Stack bridge** (`scripts/stack-bridge.sh tree|commit`, pure git, never pushes). `tree <repo>
  <parent-head> <ours> <theirs>` prints the `git merge-tree --write-tree --merge-base` tree;
  `commit <worktree> <parent-head> <squash-sha>` builds a merge commit (parents HEAD, squash;
  `git commit-tree`) and moves the branch with `git merge --ff-only`, printing the new head. Exit 0 ok,
  3 conflict (paths on stdout), 4 git older than 2.40, 1 other failure (parent head not an
  ancestor of HEAD, changes to tracked files), 2 usage; on 3 or 4 nothing changes. A squash already in
  HEAD prints HEAD and adds no commit. `stack-land.sh` calls it.
- **Stack landing** (`scripts/stack-land.sh <n> <pr-or-dash> <branch> <worktree>`; never rebases, never
  force-pushes). Exit 0 landed (or nothing to do: no `stack` in the note), 3 wait (nothing changed), 4 attention
  (nothing pushed, `stack.attention` set, one comment on the card), 1 failure, 2 usage. Steps: the parent's PR
  (`gh pr view --json state,headRefOid,mergeCommit`) not MERGED, or the squash not an ancestor of the default branch
  (`origin/HEAD`, else `origin/main`) after `git fetch origin` and a fetch of `refs/pull/<parent pr>/head`: 3; a merge
  commit on the first-parent chain down to `stack.start` whose second parent is neither an ancestor of the parent's
  final head nor on the default branch: 4 (`the child followed commits of #<parent> that never merged`); the final
  head not in HEAD: `git merge --no-edit` it (a conflict aborts it: 4, `merging the final head of #<parent> conflicts
  in <files>`); `stack-bridge.sh commit` (its 3: 4 `landing on <default> conflicts in <files>`, its 4: 4 `stacking
  needs git 2.40 or later`, the branch put back); a plain push, a fetch and a check that origin has the head (a
  rejected push resets the branch with `git reset --keep` to the head before the merge: 1); with a PR `gh pr edit <pr>
  --repo <repo> --base <default>`; the note gets `stack` null and `landed` `{parent, parent_head, squash, sha}`
  (`sha` the bridge commit); with a PR `update-branch.sh` with the same four arguments, whose code is the exit.
  The plan row `land` (reason `#<parent> merged; land on <default>`) is planned, with `stacking.enabled`, for an
  in_progress or review-state card whose note has `stack` with no `attention` when the parent card's state is done,
  before the conflict, fix, update_branch, start_review and review rows (a stale `conflicted_files` does not stop it).
  `land` is a script action that takes a slot, reserves no scope and is never run synchronously in the driver
  (`scheduler`, `driver.SCRIPT_ACTIONS`, `loop._begin`, as `update_branch`): the driver runs `worktree.sh create`
  then `stack-land.sh`; exits 3 and 4 are not action failures, any other non-zero exit counts one. A landing (exit 0) and a clean `update_branch` clear the note's `conflicted_files`, since the branch then holds every merge. Suite:
  `tests/test-stack-land.sh`.
- **Stacking display** (no new note field). `status.sh` appends ` · stacked on #<stack.parent>` to a card's
  line when its note has `stack`, then ` · landing needs attention: <stack.attention>` when that is a string; a
  card without `stack` prints as before. The board server's card summary and detail carry `stacked_on` (the
  parent number or null) and `stack_attention` (string or null) from the note's `stack`; the drawer's
  `dr-stack` line shows `stacked on #<parent>` and the attention text, hidden when `stacked_on` is null.
  README "Stacked pull requests" documents the feature and the three stops (checked by
  `tests/test-readme-claims.sh`).
- **Version files** (`supervisor.version_files`, default `[]`, `scripts/versions.jq`,
  `scripts/version-lib.sh`). Off when empty. `update-branch.sh` resolves conflicts in
  matching JSON files whose hunks hold only pairwise-identical `"version"` lines, each
  line from its own sides; after any merge it raises keys the branch bumped (changed by
  its own non-merge commits with full history, and differing from the fork point, `vl_changes`) that are not above the base to base + 1 patch.
  `tick-plan.sh` uses the same rule against the PR's `baseRefName`: `update_branch`
  ("version not above base"), or `wait` ("version check needs <ref>") when a ref cannot
  be read; its `git fetch origin <bases>` runs at most once per 60 s. `update-branch.sh`
  refuses a worktree not on the branch, pushes whenever local differs from
  `origin/<branch>` and verifies the push; after the merge starts and until the push is
  verified, any non-zero exit aborts or resets (`git reset --keep`) to the pre-run head,
  never past a head origin already has.
- **Built-in review stages** (`builtin_stages` in `scripts/config-defaults.json`, merged by
  `scripts/config.sh`). Every project gets `documentation` and `blast_radius` (agent stages)
  after its own `review.stages`. A project stage of the same name replaces the built-in; a
  stage entry `{name: <built-in>, enabled: false}` removes it and is itself dropped. `enabled`
  must be boolean. With a provider `models.reviewer` the built-ins carry model `sonnet`.
- **Required passes, fixer pass, round limits.** A stage with `required_passes: N` is met at N clean
  reports at the current head, planned and run side by side. One pass with findings sends the card to the
  fixer. One fixer pass gets every reviewer's findings once every routed reviewer has reported, then every
  routed reviewer reviews the new head. Each reviewer's `max_rounds` limits its own `finding_rounds`; a
  clean reviewer never blocks.
- **Review stages** (`scripts/review-stages.sh route|match|next|setup`). `route <n> <pr>` adds
  each stage's routing label (path glob match or the label already on the card; never
  removes one) and prints the routed stage names; exit 1 on a failed read. The driver runs
  it BEFORE the move to in_review, so a route failure leaves the card in
  in_progress and the next plan retries. `match <pr>` is read-only: it prints the stages
  whose `paths` match the PR's current files (a truncated file list matches every stage
  with non-empty `paths`), adds no label; exit 1 on a failed read. At every clean,
  current review in in_review or a stage column, `tick-plan.sh` runs `match` and then
  `next` with the card's labels plus the matched stages' labels, `--after in_review` and
  `--done` = `reviewed_stages` plus the column's stage; so a stage whose paths a later
  push touches cannot be skipped by removing its label, even one before the current
  column, while a label-only stage (empty `paths`) still can. A failed `match` is
  `lookup failed: review-stages.sh match <pr>`. `next` prints the next stage after `--after` that the card's labels route to and
  `--done` does not list. `setup` has nothing to create on the local store (exit 0). Tick plan:
  stages review in parallel with the evidence reviewer while the card is In Review. A card found in a
  retired stage column is planned `move_to_review`, and `advance_stage` applies only to such leftovers; an advisory stage's findings count as clean. The plan
  card's `stage` is the config's stage object whole. Reports use
  `parse-report.sh --role stage-reviewer` (Status clean|findings, Findings, For the
  card, one VERIFIED line; no Acceptance map, Mutation or Claim check).
- **Checker report** (`parse-report.sh --role checker --mode check|draft`). The role of the
  premise check and of follow-up drafting. Mode `check` allows Status go|needs|built|stale; mode `draft`
  duplicate|fixed|drafted; no `--mode` is a usage error (exit 2). Role sections by status: `## Card`
  (needs, duplicate; one `#<n>`), `## Evidence` (built, fixed), `## What changed` with optional
  `## Proposed scope` and `## Proposed acceptance` (stale; both or neither), `## Why`,
  `## Proposed scope`, `## Proposed acceptance` and optional `## Repro` (drafted). The JSON adds `card`,
  `evidence`, `summary`, `proposal`, `why` and `repro`.
- **Architect record report** (`parse-report.sh --role architect --mode record`). The record session's report
  after a child of an epic merges; no `--mode`, or another mode, is a usage error (exit 2). Status recorded|no_change
  (`architect status <s> is not allowed in mode record`). Role sections, all required, an empty one counting as
  missing (`architect report needs ## <section>`): `## Built` (a paragraph), `## Decisions` and `## Departures` (`- `
  bullets, or `none` / `- none` alone, else `## <section> must be bullets or none`), `## Design` (`revised` or
  `unchanged`), `## Intent` (`holds`, any case, an optional closing full stop; or a paragraph) and `## Affects` (`C<n>` or `#<n>` refs separated by spaces or
  commas, or `none`). `no_change` carries no decision, departure, revised design or affected card. The JSON adds
  `built`, `decisions`, `departures`, `design`, `intent` (null for `holds`) and `affects` (sorted, distinct card numbers).
- **Provider stages** (`scripts/stage-review.sh <n> <pr> --stage <name> --round <r>
  [--prev-sha] [--findings] [--impl-report] [--card-file] [--diff-file] [--no-post]`).
  Run by the supervisor's driver in place of a role session. It builds the prompt
  from `providers/stage-review-prompt.md`, calls the stage's provider through
  `providers/chat.sh`, checks the reply with `parse-report.sh --role stage-reviewer`,
  re-asks once on a rejection, posts the report with `board-comment.sh` and prints
  `{status, report_file, parsed, provider, model, input_tokens, output_tokens, attempts}`. Exit codes: 0 posted (or checked, with `--no-post`); 1 provider failure,
  empty or truncated reply, a reply holding any `<!-- fleet-board:` marker, or a failed post; 2 usage, unknown
  stage or an agent stage; 3 the key variable is unset or holds a control character (no call); 6 the reply was
  rejected twice; 7 the diff exceeds `max_diff_bytes` or has no text hunks (no call; the
  driver blocks the card). The driver counts 1, 3 and 6 as report errors and records
  `last_review.provider` and `last_review.model`; its `last_review.sha` is the PR head read
  just before the call. Ledger: one line per run that got a reply (exits 0, 1 after a
  reply, and 6) appended to `${FLEET_BOARD_LOG_DIR:-$HOME/.fleet-board}/provider-spend.jsonl`
  with token counts (null when unknown) and `FLEET_BOARD_RUN_ID`. Tokens only: nothing is priced.
- **Provider adapter** (`scripts/providers/chat.sh --base-url --key-env --model --max-tokens
  --max-tokens-param --timeout`; request JSON on stdin, `{text, finish_reason,
  input_tokens, output_tokens, model}` on stdout). OpenAI-compatible Chat Completions
  only. The key comes from the environment variable named by `--key-env` (`-` sends no
  Authorization header, loopback only) and reaches curl through a mode-600 header file,
  never argv; provider text on stderr has the key replaced by `[redacted]` and is cut to
  300 characters. Retries HTTP 429 and 5xx twice. Exit 0 reply; 1 HTTP or transport
  failure; 2 usage, or a `--base-url` with userinfo, a control character or a non-loopback
  plain-http host (the same rule `config.sh` applies; no curl call); 3 key variable unset or holding
  a control character (no file written, no curl call). curl runs with `-q` first (no
  `~/.curlrc`) and `--max-filesize 20971520`; `usage` token counts must be non-negative
  integers, else exit 1 `provider: reply has no usage`. Config: `providers` (name ->
  `base_url`, `api_key_env`, `max_tokens_param`) merged over `providers/presets.json`
  (`openai`, `gemini`, `openrouter`, `ollama`); config never holds a key value. A stage
  sets exactly one of `agent` and `provider`; a provider stage needs `model`. An old `price` key (on a stage or
  `models.reviewer`) is ignored.
  A provider entry with `command` (the `codex` preset) runs `chat.sh --command` instead of curl: prompt on stdin, repo root as cwd, stdout is the reply, tokens `null` (unknown); `base_url` and `api_key_env` must be null with it. `tick-plan.sh` warns when a provider stage's key variable is unset and holds
  `review_stage` in that stage as `wait` (`stage <name>: <ENV> is not set`).
- **Provider guard** (`scripts/providers/guard/`; tests `tests/test-provider-guard.sh`). Holds a provider session (such as
  Codex) to a Claude role's limits outside the model. `start.sh <card> <root> <worktree> <branch> <tmpdir> -- <command>` runs
  `sandbox-flags.sh` (`--sandbox workspace-write -C <worktree> --add-dir <tmpdir>`; a `{flags}` word in the command is replaced by
  them), `install.sh` (shims `gh`, `git`, `curl`, `board-move`, `board-move.sh`, `premise-settle.sh` in `<tmpdir>/guard-shims`)
  and `post-run.sh snapshot`, then runs the command with the shims first on ITS PATH only (nothing else gets that PATH; no Claude
  role is started through it) and `post-run.sh check`. Each shim builds a PreToolUse payload and runs `hooks/gate.sh` (the hook
  needed no change), then applies the implementor's rules: no card move, no premise decision, no `gh pr merge` or `gh pr ready`,
  no `git push` except of the card's branch and never forced, no git command with a `-C` or cwd outside the worktree or with
  `--git-dir`/`--work-tree`, no git write to `.fleet-board.yml` or `.fleet-board/`, no write request by `curl` to a loopback host.
  A block is exit 2 with the gate's line. Fails closed: when flags, shims or the snapshot cannot be made, the command does not run,
  the card gets one comment, stdout is `{"attention": ..., "differences": []}`, exit 2. `post-run.sh check` compares
  `.fleet-board.yml`, files under `.fleet-board/` other than board runtime data, the card state, origin's branch heads and files
  changed in the root outside the worktree; a difference is exit 3 with that JSON (`start.sh` posts the comment). A script called
  by absolute path does not pass a shim; the sandbox and the post-run check are the backstop. Its caller is `implementor-run.sh`.
- **Provider implementor** (`scripts/implementor-run.sh [--epic-file <file>] <card> <worktree> <branch> [<model>]`; tests
  `tests/test-implementor-run.sh`, `tests/test-supervisor-implementor-provider.sh`). With `implementor.provider` (from the
  card's repo) not `claude`, `resolver.py` resolves `start` and `continue_implementor` to the runner
  `provider-implementor`, and the driver runs the script in the card repo's checkout instead of a `claude` session. Its
  exit codes: 0 posted (the driver parses `report_file` and applies it as any implementor report); 3 attention
  (`note.role_guard`, which a person clears, plus the supervisor's attention; the post-run check ran); 4
  `provider_failure` (no `action_failures`, the attempt is given back, the provider backs off from
  `supervisor.retry_backoff_seconds`); 6 two rejected reports (`report_errors`); 1 a failed action; 2 a driver bug.
  The session has no progress timeout, and its attempt timeout is the runner's own timeout plus 300 s, so a slow
  provider ends inside the runner. Escalation (`models.escalate_after_rounds`) takes the entry after
  `implementor.model` in the list `providers.<name>.models` (weakest first) and passes it as `<model>`; with no such
  entry the card gets that attention and nothing runs. It never changes provider. The ledger line carries the provider
  and model; its token counts are null. The note records `models.implementor` as `<provider>:<model>` (what `status`
  shows), and later reviewer or fixer actions keep it. `supervisor.provider_concurrency.<name>` caps these runs
  together with that provider's reviews.
- **Dependency gate** (`scripts/deps.sh parse|check`). `parse-card` reads a card's `blocked_by`
  card numbers (`parse` still reads a body file's `## Depends on` bullets); `check` looks
  each up in the local store and prints `{unmet, warnings}`; a failed lookup exits 1 and names its command on stderr as
  `deps-lookup-failed: <command>`. `tick-plan.sh` plans `wait` (with `waiting_on`) for a
  Ready card with an unmet dependency; the supervisor records the refs it last commented on
  in the note's `deps_commented`. Only Ready cards are gated.
- **Gate hook** (`hooks/gate.sh`, lexer `hooks/gate-lex.awk`). PreToolUse(Bash); exit 2
  blocks; inert without `.fleet-board.yml` in the command's effective cwd. G1: nothing
  moves a card out of human_qa. G2: `gh pr merge` blocked under `merge.policy: human`;
  under `auto` only explicit, non-draft, green, non-`--admin`, and, for a `fleet/<n>-*`
  branch, a head whose commits after the note's `last_review.sha` are all clean merges of
  main (`review-drift.sh`, given `--landing` from the note's `landed` when set; otherwise blocked as unreviewed), and, for a `fleet/<n>-*` branch, no
  closing keyword before an issue reference in the title, body or a commit message
  (`pr-closing-check.sh --json`, also run by `merge-reviewed.sh` before every merge, keyed
  form after `pending_merge` so the lane classifies it `refused`), and a PR base that is
  the default branch (`origin/HEAD` without the prefix, else main; `merge-reviewed.sh`
  refuses the same with `PR #<pr> targets <base>, not <default>; not merged`; an unreadable
  base is a refusal in both). G3: moving to ready needs a non-empty
  `acceptance` field on the card. G4: `premise-settle.sh approve`, `confirm` and `reject` are blocked
  (`propose` is allowed). G5: `epic.sh` with a verb other than `read`, `list`, `pending`, `relations` or `report` is blocked
  (`only a person or the supervisor changes an epic; use the board page or a terminal`); every word whose basename is
  `epic.sh` is a candidate, and one is allowed without a verb only as an argument of a reader (`seg_reader`: cat, sed
  without `-f` or `e`, grep, rg without `--pre`, git diff/log/show/blame/status/grep/ls-files with no `-c` or `-O`,
  head, tail, wc, diff, ls, bash -n alone); with a reader printing it, a call with a pipe or substitution must hold only
  readers and inert commands (echo, printf, true, :); a `*.sh`-style pattern counts where a command runs it; `< epic.sh` is blocked.
  Fails closed on anything it cannot resolve. It is a text check:
  documented residual bypasses (scripts run from files, other HTTP clients, push-merges,
  obfuscation) and false positives are listed in the plan's `rehearsal-notes.md`
  (Phase 4). Policy: add a residual to that list, do not claim the hook covers it.
- **Command-line supervisor** (`scripts/supervisor/`, `scripts/supervisor.sh`; design:
  `docs/specs/2026-11-11-cli-supervisor-design.md`). A process you start yourself that
  dispatches the board's work: it plans with `tick-plan.sh`, admits actions (`scheduler.py`), runs
  role sessions (`roles.py`, `driver.py`) and the one-merge lane (`merging.py`). `status`, `pause`,
  `resume`, `stop [--drain|--cancel]`, `usage` and `stuck` talk to it or to the board. It keeps
  everything in memory (`state.py`, `scopes.py`): no database, no journal, no restart recovery, no
  OS service or boot registration, no sandbox.
  - `start [--detach] [--ignore-stuck]`: runs in the foreground until Ctrl-C, SIGTERM or `stop`;
    `--detach` starts it in the background (`launcher.py`, output to `<log dir>/supervisor.log`)
    and returns once the child itself reports `startup: "done"` (its own pid in `status`), within
    30 s (`READY_TIMEOUT`). `status.startup` is `checking` while the startup check runs (the socket
    already answers) and `done` once the loop runs. A `FLEET_BOARD_SUPERVISOR_SOCKET` that does not
    point where `start` binds fails fast instead of waiting out the timeout. Exit 4: the startup
    check found stuck items; each is printed (`#<n> <kind>: <detail>`) and noted on the card
    (`stuck {kind, detail, at}`), and nothing is started. `--ignore-stuck` starts anyway and keeps
    those cards out of admission until a fresh check no longer reports them.
  - Active markers: the supervisor owns `<board.dir>/active/<n>` while a role session or merge
    child runs, writing `{pgid, supervisor_pid}` atomically (`markers.py`). Every action, script-only
    ones included, removes the marker when it ends (finish, cancel, reap, `State.end`) unless it
    names another process group: while the supervisor owns the card, a marker naming no pgid (the
    empty one a board script made) is its own. Board scripts still create an empty marker (`fb_mark_active`, which never
    truncates one) and remove it when a role posts its report (`comment.sh`).
  - `stuck [--json] [--release N [--force]]` (`stuck.py`) reads the board itself, asking a running
    supervisor only for the cards it owns (never reported). Kinds: `in_flight` (in_progress with no
    owning session, or merging with `pending_merge` and no record of how it ended), `live_orphan` (a
    marker naming a process group that still runs), `marker` (a marker whose pgid is dead or absent),
    `dirty_worktree` (uncommitted changes to tracked files; `git --no-optional-locks status
    --porcelain --untracked-files=no`), `unreadable_worktree` (that status failed or timed out:
    never taken as clean), `dead_lock` (a card lock whose holder is gone, or pid-less past
    `LOCK_GRACE`, the same grace as board-lib.sh's `FB_LOCK_PIDLESS_GRACE`), `unreadable_note`. Every non-terminal state is checked (all but backlog, done,
    wont_do; review stages included). A live process holding the repository run lock that did not
    answer `status` as the supervisor makes `--release` refuse ("a supervisor of another checkout holds the
    repository run lock (pid N)") and the plain list print a one-line notice; the board page shows the
    same text and keeps Start disabled. Token budget: `limits.max_tokens` and `max_tokens_per_card`
    count input + output + cache_write (`State.run_budget`, `card_tokens`); `cache_read` is recorded
    and shown but not counted (0.27.0). The status carries `run_budget` (`tokens`, `partial` over the
    counted keys only, `cap`, `label`), shown by `supervisor status` and the board's token strip.
  - Release rules: refused for a card with no current finding unless `--force`, for a
    `live_orphan` (stop that process group first) and for a card locked by a running process.
    in_progress -> ready without a PR, else in_review. merging: PR merged -> stays in merging,
    recording `merge_operation` (and `merged_pr`) from `pending_merge`; open or closed -> the merge
    records are cleared and it goes to in_review; an unreadable PR state changes nothing. A dirty or
    unreadable worktree gets a `stuck_released` exemption, which the driver clears (with any stale
    `stuck` note) on its first note read for the card. Release clears the card's marker, a dead lock
    and the `stuck` note; it never touches git (no branch, worktree or PR is changed).
  - The socket is a 0600 file in a 0700 directory under `/tmp/fleet-board-<uid>/` (or
    `FLEET_BOARD_SOCKET_DIR`; never `$TMPDIR`), location from `supervisor/paths.py`, the one
    definition shared by service, CLI and board server; domain ids are a pure hash. The actor comes
    from peer credentials (never a request body), every mutation carries `request_id` +
    `expected_revision` (stale => 409 with current state; request-id replay returns the original
    outcome), typed error codes in `supervisor/errors.py`. One supervisor per repository: besides the socket's
    per-checkout owner lock, the service takes the repository run lock `<log dir>/<owner>-<name>.lock`
    (`claim-run-lock.py --kind service`; path `service.default_run_lock_path`), so a supervisor of another
    checkout of the same repository cannot run beside it. The board server has no config switch. `GET /api/supervisor` answers the v2 status (plus
    `running: true`) while a supervisor socket answers `status` within 1 s (`supervisor_running()`),
    else `{running: false, run: null, all_time, planner, columns}` (ledger totals); `pause|resume|stop` with
    none running is 409 `not_running`; Start launches one, treats a stopping supervisor as not
    running (waits for it to go), sends `resume` to a paused one, and when a CLI start won the run
    lock first reports that supervisor. `GET /api/cards/<n>` carries `proposal` (null when absent or malformed) and `premise`, and the `/api/board` card summary carries `proposal_kind` (`rewrite`, `close` or null). `POST /api/cards/<n>/premise/approve|confirm|reject` runs `premise-settle.sh <verb> <n>` through `board_write`; a non-zero exit is a 409 carrying its stderr. The drawer of a Blocked card with a proposal shows it at the top: `Approve rewrite` / `Reject`, or `Close as built` / `Build it anyway` (a move to Ready); the tile shows `Rewrite proposed` or `Already built?`. `GET /api/usage` and `/api/cards/<n>/usage` read the ledger
    here (no supervisor needed; unknown counts stay `unknown`). `GET /api/stuck` and the `stuck`
    and `activity` fields of `/api/board` run `stuck.find` in the board server only while no
    supervisor answers (never in the supervisor loop; while one runs no card is stuck, because the
    loop's `stuck` command computes find() on demand and keeps no cached list), answered at once
    from a cache that one background refresher fills (`{findings, checked_at, error, checking,
    known, suppressed}`, and `run.stuck_*` on the board). A refresh starts only from a poll without
    `refresh_stuck=0` (a hidden tab sends it), never while a page Start is launching, and only when
    due: no result yet, older than max(30 s, 2 x the last scan), or the mtime of `<board.dir>/cards`
    or `<board.dir>/active` changed. `usage.view` is cached on the ledger's (size, mtime). Both `/api/usage` and that not-running `/api/supervisor` reply carry `columns`:
    a `{<board state key>: totals}` map of all-time card tokens (planner and null-column lines left
    out), built by `usage.by_column` from the same cached read. A missing key means the column has no
    ledger line, which is not 0; `columns` is absent when the ledger is unreadable. The page shows each
    column's total in its header, the remainder (`all_time` minus the shown columns) on the Unknown
    state header or the All time tooltip, and never a 0 for unreadable usage. There is no `/api/run` route,
    no tick-stop file and no marker clearing: Start always launches (or resumes) the supervisor, and
    `/api/board`'s `run` is `{state, supervisor}` plus the `stuck_*` fields. Each `/api/board` card summary
    carries `hold` (`{reason, source, until}` or `null`) taken from the one status read `get_board` makes, and
    the tile shows it as "Held: <reason>".
    `GET /api/cards/<n>/transcripts` lists the card's sessions as `[{id, action, role, attempt, ended_at, running}]`:
    the supervisor's running ones first (`running: true`, `ended_at: null`), then this repo's usage-ledger entries
    newest first; a log outside the sessions directory is left out. `GET /api/cards/<n>/transcripts/<id>` answers
    the session's rendered log as plain text (`<id>` is the log's file stem). It is 404 `no such session for card <n>: <id>`
    when neither a ledger line of that card nor a running action of that card has that stem, and 404 `the log file is missing for session <id>` when
    the line or running action exists but its file does not. A running session's text is a snapshot of the log as read at that request: `get_transcript` looks in the ledger first, and only when it has no such session for the card asks the supervisor status for a running action of that card whose `log` has that stem inside the sessions directory. The supervisor status carries `log` on each running action (`active[]`), the
    path of that session's log, or null when it has none; the list reads it to find running sessions. Status is
    `Service.status_view()`; `tests/test-supervisor-ui.sh` feeds real service output
    (`fixtures/supervisor/dump_real_shapes.py`) to the DOM harness so UI and service cannot drift.
- **Merging and the merger** (Phase 4; spec section 6). `merging` is a fixed state between the
  review stages and human_qa: a card goes stages -> merging -> done and never through human_qa
  (a PR needing human QA is never merged from merging). Only `merge.policy: auto` merges.
  - One-merge lane (`supervisor/merging.py`): one card at a time; `MergeLane.start` moves the card
    to merging and spawns `merge-reviewed.sh --no-finish --card <n> --operation-key <key> --pr <pr>
    --head <sha>` in its own process group; nothing ever kills it (`stop --cancel` and a second
    Ctrl-C wait). A card entering from another column first drops `merge_refusal`, `merge_retry`,
    `pending_merge` and `merger` left from an earlier stay.
  - `merge-reviewed.sh`: the keyed form writes `pending_merge {operation_key, pr, head_sha}` before
    `gh pr merge` and `merge_operation` (plus `main_check`) after it; `--no-finish` stops after
    verification. A card in merging is never moved to done by the script, in any form (the
    no-argument one included). `--inspect` prints `observed` (marker matches), `unmatched`
    (another operation's marker) or `absent` (no marker, with the PR's state and head).
  - Outcomes: `merged` (exit 0, observed `main_check.ok == true`), `refused` (exit 1, PR open at
    the planned head: `merge_refusal {pr, head, reason, at, required_check?}` noted),
    `verify_failed` and `unclear` (both pause the board), `not_attempted` (exit 0, no marker, PR
    open at the planned head: the script's fresh plan skipped the card; event `merge not
    attempted: planner skipped`, no pause, the card stays in merging and is planned again).
  - Planner (merging row): merges only a clean review covering the head (or a head moved only by
    clean merges of main), with no routed stage left (`next_stage` computed as in the review
    columns, `--done` = `reviewed_stages` plus the last review's stage) and the last review from
    the card's last routed or visited stage (stage-less when routed to none); human QA asked and
    `false`; non-draft; green. Stages are routed per card, never "the last configured stage".
  - Merger gate: after the lane merges or is refused, the merger (`agents/merger.md`) runs as
    `after_merge` or `merge_refusal` (deferred while stopping or paused: the planner plans it when
    the board runs again); a merging card plans `finish` only after
    `note.merger {mode: after_merge, status: done}` for its head. A refusal merger's `retry` sets
    `merge_retry {pr, head, after}`; the next merge row carries `retry_after` and the supervisor
    holds it until then; a second refusal after a retry is attention. A merger `attention` moves
    the card from merging to blocked with `blocked_from: merging` in the note, `pending_merge` cleared and one
    comment starting "Waiting for a person:" that names the reason and the next step; the planner skips such a
    card ("blocked, waiting for a person") and never unblocks it on its own. The way out is a person moving the
    card: a refused merge (PR open) to in_review, where the planner merges it when the review at that head is
    clean and checks are green; a failed after-merge step (PR merged) to merging, to run the steps again, or to
    done. `adapters/local/move.sh` clears `merger`, `merge_refusal` and `merge_retry` in the note when a card
    leaves blocked.
  - Persona: `merge.persona` null (the default) -> `.fleet-board/merger.md` when present, else the
    plugin default; a set path that is missing, or a tracked persona this PR changed, is attention.
  - Checks: one rule, `scripts/ignore-checks.jq`, shared by the planner and the gate: an unexpired
    `merge.ignore_checks` entry ignores the red checks its glob matches (a `*` entry ignores every
    red check); a pending check is green only when an unexpired entry with `pending: true` matches it
    (merge without waiting for that check). config.sh refuses a non-boolean `pending`. Passed, red
    and pending are explicit sets of check-run conclusions/statuses and status-context states; any
    other state is never green, and a check with no name is never ignored.

## Invariants

- Fixer test rule: the fixer may edit a test file that the PR adds or modifies against the merge base to resolve a finding, including a CI finding, with no weakening of what the test checks. It still may not edit a test file unchanged relative to the base branch (a failure there is fixed in the code), and its report names each test file it edited and why. The reviewer's weakened-test check still runs every round.
- Headless merges happen only in `scripts/merge-reviewed.sh`, a plain shell step outside any
  Claude session that the supervisor's merge lane runs. It merges only under
  `merge.policy: auto`, for a clean-reviewed, non-draft, green PR that needs no Human QA (it asks
  `tick-plan.sh --settle-merge`); under `human` it makes no call. It binds each merge to its
  planned head and requires literal `main_check.ok == true`. No role session merges, and nothing
  adds permission rules or `--dangerously-skip-permissions`. Worktree removal runs in
  `cleanup-done.sh`, by hand, outside any Claude session, and in the supervisor's driver for one checkout only:
  the premise check's `<n>-premise_check` and the epic record's `<n>-epic_record` (`worktree.sh remove <n> <path>`,
  the path form, which leaves the card's own worktree). It reads a done card's note only when
  the worktrees base holds a `<n>-*` entry (a local prefilter), so its cost scales with the local
  dirs, not the Done column; keep any new per-card network call behind that prefilter.
- `ROLE_ISOLATION: none` (decided Phase 5); nothing reads `FLEET_BOARD_ISOLATE`.
- **Clean-room primitives.** Every `agents/*.md` and
  `skills/{reporting,status}/SKILL.md` was authored by an isolated
  `claude -p --bare` process with a fresh empty `CLAUDE_CONFIG_DIR`, from a behavior spec
  in the plan's `specs/` (audit trail in `specs/README.md`), except the named exceptions in
  `clean-room-manifest.txt` (`agents/merger.md`, `agents/reviewer.md`, `skills/status/SKILL.md`).
  Never hand-edit them: change the spec or brief and re-author, or record a named exception. `skills/init` is not clean-room. No file under this
  plugin may contain the forbidden plugin name, a URL, or an attribution phrase in a
  clean-room file.
- API-key spend for clean-room authoring and isolated runs has a ceiling; the rule and the
  running total live in the plan's `HANDOFF.md` and `rehearsal-notes.md`. Check before any
  API-key run.
- Scripts run under `/bin/bash` 3.2 and both BSD and GNU tools: `sed -i.bak` (never bare
  `sed -i` or `sed -i ""`), no bash 4 features, `unset CDPATH` before `cd`, and
  `LC_ALL=C awk` for any decimal.
- Runtime data goes under `$HOME/.fleet-board/` (override `FLEET_BOARD_LOG_DIR`); the board page's state is its `web/<owner>-<name>/` subdirectory.

## Tests

- Offline suites: `bash plugins/fleet-board/tests/test-<name>.sh` (fakes: `fake-gh.sh`,
  `fake-claude.sh`, fixtures under `fixtures/`). `test-no-tick-system.sh` pins that the tick system stays
  gone. Run only the suite you touched.
- The planner (`scripts/tick-plan.sh`) is tested by several suites that share one helper file,
  `tests/tick-plan-lib.sh` (`setup_case`, `plan`, `splan`, `settle`, the assertions, the fake-gh
  setup and the scenario builders). Each scenario lives in exactly one suite; run only the one for
  the rule you changed:
  `test-tick-plan-ready.sh` (Ready start, in-progress, dependency gate),
  `test-tick-plan-review.sh` (in_review: review, fix, escalation, human QA, drift, re-review),
  `test-tick-plan-merging.sh` (merging, update_branch, settle mode, merge only reviewed heads),
  `test-tick-plan-followups.sh` (blocked, pending follow-ups, lookup and action failures),
  `test-tick-plan-blocked-no-pr.sh` (a Blocked card with no PR going back to Ready, and when that stops),
  `test-tick-plan-scope.sh` (scope overlap, version bumps, base fetch, the candidates cost pass),
  `test-tick-plan-stages.sh` (review stages and their gates),
  `test-tick-plan-repos.sh` (a card of another repo: PR lookups and review stages come from that repo).
  `test-tick-plan-split.sh` pins that shape; add a new scenario to the suite for its area and a
  new helper to the lib, never a copy into a suite. `test-tick-plan.sh` holds no scenario: it
  runs them all and prints their combined total, for the whole planner or a card that names it.
  Its second line marks it as an aggregate runner, so CI's `.github/scripts/run-suites.sh`
  skips it and no suite runs twice.
- `test-supervisor-allowlist.sh` reads every literal `*.sh` name the supervisor package passes to
  `run`, `soft`, `step`, `spawn` or the script helpers and fails for any name missing from
  `scripts.ALLOWED`. Driver tests stub scripts by name, so they never run the real allowlist: add a
  new script to `ALLOWED` when the supervisor first calls it, and raise the `ALLOWED` count that
  `fixtures/supervisor/candidates_cases.py` pins.
- After any change under this directory: `bash plugins/fleet-board/tests/test-clean-room.sh`
  must pass.
- `behavioral-*.sh` are live: they run real headless sessions against `SANDBOX_REPO` and
  cost plan usage or API spend. Run one scenario at a time, only when asked.
