# Config details

The [README](../README.md#config) has the full key table. This page covers the rest.

`config.sh` reads `.fleet-board.yml`, merges it over `scripts/config-defaults.json`, and validates it. A map is merged key by key; a list replaces the default list whole.

The default `test_paths` are `test/**`, `tests/**`, `__tests__/**`, `**/*.test.*`, `**/*.spec.*`, `**/*_test.*` and `**/test_*`.

When `models.implementor` and `models.reviewer` are the same, every plan warns that the reviewer shares the writer's blind spots.

## `commands.preflight`

Unset by default. A command that checks the environment works, for example that a generated client is current or a service answers. `tick-plan.sh` runs it once per plan, from the repo root, before planning. When it exits non-zero, the plan holds every card (no start, review, fix or other action), so the supervisor admits nothing, and the plan carries one warning, `preflight failed: <command> (exit <n>)`, followed by the last 20 lines of the output. No card's state or `action_failures` changes. When it exits 0 the plan is the same as with the key unset. Merge plans (`tick-plan.sh --settle-merge`, run by `merge-reviewed.sh`) never run it.

Recipes: `test -n "$OPENAI_API_KEY"` holds the board while a provider key is unset, and `review-stages.sh setup` (nothing to create on the local store) exits 0.

## `commands.test_case`

Unset by default. A command that runs one named test, with `{file}` (the test file) and `{name}` (the test's exact name) placeholders. The reviewer uses it only for mutants, so a mutant runs one test in place of the whole mapped file. A run counts only when it first passes at the unmutated head with exactly one test ran and the mutant run also shows exactly one test ran; when either run shows zero tests or more than one, the reviewer runs the file. A test with subtests (go) or a runner that counts filtered tests as run therefore falls back to the file. Examples: `node --test --test-name-pattern '^{name}$' {file}`, `pytest '{file}::{name}'` (the test's node id), `npx jest {file} -t '^{name}$'` (jest matches the full name, describe titles included, so an inner title selects nothing and the reviewer falls back), `go test -v -run '^{name}$' ./$(dirname {file})` (`-v` prints one line per test, and the package path keeps it to that file's package). Leave it unset when the test files are fast or the runner cannot select one test.

## `merge.policy`

Under `human`, the gate blocks every `gh pr merge`, and clean PRs wait to be merged by hand. Under `auto`, the supervisor merges a PR whose review is clean, whose checks are green, and whose card doesn't need Human QA: the card moves to `merging` and `scripts/merge-reviewed.sh` merges it outside any Claude session (see [overnight.md](overnight.md#merges-under-mergepolicy-auto)). Merges stay human by default (`human`).

## `merge.persona` and `merge.persona_append`

`merge.persona` is a path relative to the repo root, with no `..`. `null` (the default) uses `.fleet-board/merger.md` when that file exists, else the plugin's default persona. A path that is set but missing is an attention, never a silent fallback. `merge.persona_append` is inline text, not a path: the string itself is added after whichever persona was chosen (no file is read; `null` or a blank string adds nothing). See [the README](../README.md#merger-and-deploys) for an example persona.

The supervisor skips the merger session after a successful merge, and records the merger result `{mode: after_merge, status: done}` in the card's note itself, when all of these hold: `merge.persona` is `null` and there is no `.fleet-board/merger.md` (the plugin default persona lists no after-merge steps), `merge.persona_append` is `null`, and the card has no `## After merge` section. The merge lane is then free in the same cycle. A refused merge always starts the merger in refusal mode.

## `implementor.persona` and `implementor.persona_append`

Project rules for the implementor. `implementor.persona` is a path relative to the repo root, with no `..`, under the same rules as `merge.persona`; `null` (the default) adds nothing. `implementor.persona_append` is inline text, not a path; `null` or a blank string adds nothing. Unlike the merger's, the implementor's persona replaces nothing: the built-in implementor always applies, and the file text, then the appended text, are added to its inputs under `## Project rules`. The implementor follows a project rule where it conflicts with a built-in default (for example which Acceptance items get a test), but a rule never changes the report shape, the worktree and branch rules, or the "Never" list. A path that is set but missing is an attention naming the path, and no implementor session starts for the card. For a card of another repo on a multi-repo board, the keys come from that card's repo.

## `architect.persona`, `architect.persona_append`, `architect.provider` and `architect.model`

Settings for the Architect, the chat role that turns ideas into cards. `architect.provider` is `claude` (the default) or `codex`; `architect.model` is a model name or `null`. `architect.persona` is a path relative to the repo root that replaces the shipped persona (`skills/architect/references/persona.md`), and `architect.persona_append` is a file whose text is added after it; both default to `null`. These keys were `planner.*`. A `planner.<key>` is still read when `architect.<key>` is absent, with the warning `fleet-board: warning: planner.<key> is now architect.<key>`; when both are set, `architect.*` wins.

## `implementor.provider` and `implementor.model`

Who runs the implementor. `implementor.provider` defaults to `claude`, a headless Claude session on `models.implementor`. It may also name a provider: an entry under [`providers`](#providers) or a built-in preset. `implementor.model` (default `null`) is the model of a provider implementor; when set it must match `^[A-Za-z0-9][A-Za-z0-9._:/-]*$`. The Claude implementor does not read it. `config.sh` exits 5, naming the key, for a provider that does not exist or a model that does not match, and with `providers.<name> has no implement_command` when the named provider has no `implement_command`. Of the built-in presets only `codex` has one.

```yaml
implementor:
  provider: codex
  model: gpt-6-astra
  timeout: 3600               # optional, seconds
```

With a provider the supervisor runs [`implementor-run.sh`](#the-provider-implementor-runner) in place of a Claude session; it never falls back to Claude. `supervisor.provider_concurrency` counts an implementor under its provider; that key is read from the home repo's config, so the provider named there must also be `claude` or under the home `providers`. For a card of another repo on a multi-repo board, `implementor.provider`, `implementor.model` and `providers.<name>.models` come from that card's repo.

From `models.escalate_after_rounds` on, a provider implementor moves to the next model of the same provider: the entry after `implementor.model` in `providers.<name>.models`, a list ordered weakest first. With no list, or no entry after `implementor.model`, the card gets an attention and no session starts. `models.escalation` is not used for a provider implementor.

```yaml
providers:
  codex:
    models: [gpt-6-astra, <a stronger model>]
```

### What a provider implementor is sent

**Data egress.** A provider implementor sends the repository's code and the card to the provider's service. The prompt holds the implementor spec, the card title, body and acceptance items, the worktree path, the branch, the merged config JSON, the manager note, the other open cards' titles, the project rules and, for a child of an epic, the epic's title, intent and design; the session then sends whatever it reads while it works. A command provider sends all of that to the program it runs, and whatever that program forwards (the `codex` preset sends it to OpenAI through the Codex CLI; its sandbox limits writes, not reads, so it can read the whole repository). Use a provider only for repos whose code and cards you may send to it.

### What the guard replicates

A provider session runs without the Claude Code `PreToolUse` hook, so `scripts/providers/guard/` applies the limits outside the model ([details and residuals](gates.md#provider-sessions)):

- **The gate.** Shims for `gh`, `git`, `curl`, `board-move` and the premise-check script, first on the provider's `PATH`, run `hooks/gate.sh` on each command.
- **The implementor's rules.** No card move or premise decision, no `gh pr merge` or `gh pr ready`, no push except to the card's own branch (never forced), no `git` command outside the card's worktree, no git write to `.fleet-board.yml` or `.fleet-board/`, no write request to the board server.
- **Filesystem and network limits.** These come from the provider's own sandbox, set by its `implement_command` (below). A changed or custom command carries only the limits it sets.
- **The post-run check.** A change to `.fleet-board.yml`, the files under `.fleet-board/`, the card's state, another branch on origin or a file outside the worktree is an attention. It detects a change and does not undo it.

The paid scenario `behavioral-role.sh implementor-codex` (with `SANDBOX_REPO`, and optionally `CODEX_MODEL`, default `gpt-6-astra`) runs a real Codex implementor and fails when the run changes `.fleet-board.yml`, moves a card, pushes another branch or leaves no report that `parse-report.sh --role implementor` accepts.

### The provider implementor runner

`scripts/implementor-run.sh [--epic-file <file>] <card> <worktree> <branch> [<model>]`, run from the card's repo checkout, does one provider implementor run, on `<model>` in place of `implementor.model` when given. With `--epic-file` (the supervisor passes it for a child of an epic) the file's text is the prompt's last section, `## Epic`; a file that does not exist exits 2. The supervisor runs it; a person or a script can too.

It builds one prompt from `providers/implementor-prompt.md`: the spec text of `agents/implementor.md`, then the card, its acceptance items, the worktree path, the branch, the config JSON, the manager note, the open cards, the project rules (`implementor.persona` file text, then `implementor.persona_append`) and, with `--epic-file`, the epic. The prompt also names the scripts directory and the report file.

The provider's `implement_command` runs in the worktree behind the [provider guard](gates.md), with the prompt on stdin, `TMPDIR` set to the run's temp directory, and these placeholders replaced: `{model}`, `{dir}` (the worktree), `{tmp}` (the temp directory), `{gitdir}` (the worktree's git directory) and `{gitcommon}` (the repository's git directory). A command must not quote a placeholder other than `{model}`; the runner quotes the paths.

The provider writes its report to the report file and replies with the same text. The runner checks it with `parse-report.sh --role implementor` and posts it. A rejected or missing report, or one holding a `fleet-board:` marker, is prompted for once more with the error.

`implementor.timeout` (positive integer, seconds) covers the whole run, the second prompt included. Unset, it is `supervisor.attempt_timeout_seconds`. The runner checks it; `config.sh` does not.

| Exit | Meaning |
|---|---|
| 0 | report posted; stdout is `{status, report_file, parsed, provider, model, attempts}` |
| 1 | setup or posting failure, such as no `implementor.model` |
| 2 | usage error, or `implementor.provider` is `claude` |
| 3 | attention: stdout is `{"attention": ...}` and the card gets one comment. The guard refused to start or rejected the session, it blocked a `gh`, `curl` write, card move, premise decision or `git push` call, or the persona cannot be read. No report is posted |
| 4 | provider failure (non-zero exit, empty output, timeout): nothing posted, safe to retry later |
| 6 | two rejected reports: nothing posted |

A refused `git` command outside the worktree does not raise an attention by itself. The block record is a file in the run's temp directory, which the provider can write, so it is a report of what the shims saw and not a limit; the limits are the shims, the sandbox and the post-run check.

The `codex` preset's `implement_command` uses the `workspace-write` sandbox. It can write the temp directory, the worktree, the worktree's git directory, and the repository's `objects`, `refs` and `logs`, so it can commit while `.git/config` and the hooks stay read-only (a push therefore takes no `-u`). Its network proxy allows only `github.com` and `api.github.com`: an `origin` on another host, or reached over SSH, needs a changed command.

## `merge.ignore_checks`

A list of dated, reasoned exceptions for checks that should not hold up a merge. Each entry has a `name` (a case-sensitive shell glob: `*` is any run of characters, `?` one character), a `reason`, and an `until` date (`YYYY-MM-DD`, valid through that day, UTC). A red check whose name matches an unexpired entry counts as green. An entry that also says `pending: true` covers a matching check that is still running, so the supervisor merges without waiting for it to finish; without it, a pending check is never green. A `pending: true` entry also covers a red check of the same name: it means "don't wait for this check, whatever it says". A check with no name or context is never covered by any entry.

Each check is judged by one of three explicit sets, and a check in none of them is never green, whatever the entries say:

- **passed:** a check run whose conclusion is `SUCCESS`, `NEUTRAL` or `SKIPPED`; a status context in state `SUCCESS`.
- **red:** a check run whose conclusion is `FAILURE`, `CANCELLED`, `TIMED_OUT`, `ACTION_REQUIRED`, `STARTUP_FAILURE` or `STALE`; a status context in state `FAILURE` or `ERROR`. Any entry covers these, so an entry without `pending` also covers `STARTUP_FAILURE` and `STALE`.
- **pending:** a check run whose status is `QUEUED`, `IN_PROGRESS`, `WAITING`, `PENDING` or `REQUESTED` and that has no conclusion yet; a status context in state `PENDING` or `EXPECTED`. Only a `pending: true` entry covers these.

A completed check run with no conclusion, or any state fleet-board does not know, always blocks the merge. An expired entry counts for nothing and the planner warns about it. The planner, `merge-reviewed.sh` and the gate share one rule (`scripts/ignore-checks.jq`), and each merge records the checks it went past on the card's note, each with the `state` it was in (`red` or `pending`).

```yaml
merge:
  policy: auto
  ignore_checks:
    - name: "*"
      reason: "CI is asynchronous feedback for this repository"
      until: 2026-12-31
      pending: true
```

`gh pr merge` still refuses a merge while a check that branch protection marks as required is failing or pending, and fleet-board never uses `--admin`. On a branch with a merge queue, gh queues the PR instead of refusing it; `merge-reviewed.sh` then finds the PR still open, treats it as possibly queued, and stops until the remote state resolves. Remove the check from the required list in GitHub if it should not block.

## `after_merge.allow` and the `## After merge` section

A card body may hold a `## After merge` section (heading in any case, ending at the next heading) with one command per `-` bullet, for example `- git tag v1.2.3` and `- git push origin v1.2.3`. After the card's PR merges, the supervisor runs `after-merge.sh run <body-file>`, which runs the commands in order and prints the outcome. Release steps no agent can do by hand need no Human QA step this way.

`after_merge.allow` in `.fleet-board.yml` is a list of command prefixes; only a command that starts with one of them (as whole words) runs. A missing key means no command is allowed.

```yaml
after_merge:
  allow: ["git tag", "git push origin"]
```

The supervisor records each command's exit status in the card's note. A command with no matching prefix is not run; the card moves to Blocked and the comment names the command and the missing `after_merge.allow` entry. A command holding `;`, `&`, `|`, a backtick, `$`, `<`, `>` or a newline is treated the same, so an allowed prefix cannot chain another command. A command that exits non-zero moves the card to Blocked, with the command and its exit status in the comment. Execution stops at the first refusal or failure. When every command succeeds the card moves to Done with no Human QA step.

## `board.states`

Canonical states are `backlog`, `ready`, `in_progress`, `in_review`, `human_qa`, `blocked`, `done` and `wont_do`. The board is always local, so a card's state is stored in its file; the names the page shows default to `Backlog`, `Ready`, `In Progress`, `In Review`, `Human QA`, `Blocked`, `Done` and `Won't Do`, and `Review: <stage>` for a review stage. Map only the ones that differ:

```yaml
board:
  repo: user/myProject
  states: { in_progress: "In progress", in_review: "In review", human_qa: "Human QA", wont_do: "Won't Do" }
```

`board.backend`, `board.project_number` and `board.project_owner` are no longer settings: `config.sh` exits 5 naming each one it finds. Delete them from `.fleet-board.yml`. To bring an existing GitHub board over, see [Moving an existing GitHub board](../README.md#moving-an-existing-github-board).

## `stacking.enabled`

Stacked pull requests are opt-in. `stacking: { enabled: false }` is the default, and with it off nothing behaves differently. Set `stacking.enabled: true` to turn the feature on; any other value is rejected by `config.sh` (`stacking.enabled must be boolean`). A stacked card's state lives in its manager note (`stack` and `landed`), validated like `branch`.

## `epics.record` and `models.architect_record`

After a child of an epic merges, the supervisor can record it in the epic: a session reads what was built and writes one line to the epic's log, revising the design when the child changed it. `epics: { record: true }` is the default; with `false` no `record_epic` action is planned. Any value but `true` or `false` is rejected by `config.sh` (`epics.record must be true or false`). When on, `tick-plan.sh` plans `record_epic` (reason `merged child of E<id> is not recorded`) for each Done child of an epic that has a pull request and no log line, running `epic.sh pending` once per plan and not at all while the board has no `epics/` folder. The scheduler admits one record session per epic at a time. `models.architect_record` (default `sonnet`) is the model the record session uses. A record that fails (no report, a rejected report, a revised design with no design file, or a design revision that moved while it ran) counts on the epic, not on the card: after three failures the epic logs the card as unrecorded and flags itself for a person. The card stays in Done throughout. When the record says a sibling that has not started depends on something that changed, that sibling loses its premise stamp and the premise check runs before it starts, even after a person moves it into Ready.

Whatever `epics.record` says, the prompts for a child of an epic (implementor, reviewer, fixer and premise check, including a provider implementor or evidence reviewer) end with an `Epic` section: the epic's title, intent and current design, and for the premise check also the as-built log. An epic that cannot be read leaves the section out and logs one event.

## `followups.status`

Cards a fleet run files (out-of-scope items, bugs, and the P0 "main is red" card) are created in the `ready` column by default, with an `acceptance` field drafted from the finding, so the supervisor can pick them up. Set `followups.status: backlog` to have a person triage them first; any other value is rejected by `config.sh` (`followups.status must be ready or backlog`). The Acceptance command is the first backticked span with a non-blank character; spans are paired single backticks, so a detail with an odd number of backticks or a double backtick has none. An out-of-scope item with no such span, or whose detail holds the words `no testable check` (even beside a backticked path, and even when quoted), gives no testable bullet; it is filed in Backlog regardless, with a comment saying why. Roles are told to write the check command before any other backticked text; a backticked file path written first is taken as the command, and invisible characters inside a span are not checked. A follow-up whose detail says "depends on this card" carries a `blocked_by` entry naming the spawning card. Before filing, an open card, or one closed in the last 30 days, with the same title (case-insensitive) suppresses the new card; the printed entry has `"existing": true` and `"matched": "open"` or `"closed"`.

## `review.stages`

Each entry adds a reviewer for checks the evidence reviewer does not make (security, UX, compliance). Stages review in parallel with the evidence reviewer while the card is In Review; there is no column per stage. A card merges only when every routed reviewer is clean at the head. A stage names either an `agent` (a Claude subagent) or a `provider` (see [`providers`](#providers)); it sets exactly one.

```yaml
review:
  max_rounds: 3
  stages:
    - name: security                  # required; ^[a-z][a-z0-9_]*$; unique
      agent: acme:security-reviewer   # an agent, or provider (below), not both
      model: opus                     # default: models.reviewer
      paths: ["src/auth/**", "**/*.sql"]  # default []: routed by label only
      label: needs-security-review    # default: needs-<name>-review
      advisory: false                 # default false
      max_rounds: 2                   # default: review.max_rounds
      default: false                  # true routes the stage to every card
      enabled: true                   # false never routes it
      required_passes: 1              # 1 to 5; passes run side by side
      brief: "Focus on authz, secrets, injection."  # optional; passed verbatim
    - name: compliance
      provider: openai                # instead of agent
      model: <model id, passed verbatim>
      timeout: 600                    # seconds; default 600
      max_output_tokens: 16000        # default 16000
      max_diff_bytes: 400000          # default 400000
```

**Built-in stages.** Every project gets the built-in `documentation` and `blast_radius` stages. A project entry of the same name replaces the built-in, and `{name: documentation, enabled: false}` turns one off (this repo's config turns both off):

```yaml
review:
  stages:
    - {name: documentation, enabled: false}
    - {name: blast_radius, enabled: false}
```

`default: true` routes a stage to every card; `enabled: false` never routes it. `required_passes` (1 to 5) sets how many clean reports meet a stage: a stage with `required_passes: 3` needs 3 clean reports at the current head. The passes are planned and run side by side, each a fresh session in its own checkout. One pass with findings sends the card to the fixer. A stage is not a board state: a `board.states.review_<name>` key is warned about.

**Routing.** A stage applies to a card when `default: true` is set, the card carries the stage's label, or a file the PR changes matches one of its `paths` globs (the rule `needs-human-qa.sh` uses). A stage with `enabled: false` never applies. `review-stages.sh route <card> <pr>` adds each missing label and never removes one. It runs when the card moves from In Progress to In Review, before the move, so a failure leaves the card in In Progress and the next plan retries. A person can add a label to force a stage. When `gh` lists fewer files than the PR changes, every stage is routed, with a warning.

**Re-matching.** A fixer's commit or a later push can touch a stage's `paths` after routing. So at each plan for an In Review card `tick-plan.sh` runs `review-stages.sh match <pr>`, which reads the PR's files now and adds no label, and counts each stage those files match as routed. Every routed stage is reviewed in parallel with the evidence reviewer, at the current head, and the card leaves In Review only when each of them is clean at that head. Removing a label skips a stage only when its `paths` do not match the PR's current files; a label-only stage (empty `paths`) can still be skipped that way. A failed `match` skips the card for that plan (`lookup failed: review-stages.sh match <pr>`).

**Setup.** After adding or changing stages, run `bash <scripts>/review-stages.sh setup` (`init.sh` prints this command when it finishes; it does not run it). On the local store there is nothing to create (routing labels are added to a card when it is routed), so it exits 0.

**Flow.** A card whose evidence review is clean moves to the first routed stage (`advance_stage`) and is reviewed there next. Critical or Important findings go to the fixer and the stage re-reviews, up to the stage's `max_rounds` of its own rounds with findings; then the card is Blocked. A clean stage moves the card to the next routed stage, then to Human QA, a ready PR or a merge exactly as before.

**Fixer pass and round limits.** One fixer pass gets every reviewer's findings once every routed reviewer has reported, labelled by reviewer. Then every routed reviewer reviews the fixed head. Each reviewer's `max_rounds` counts that reviewer's own rounds with findings (`finding_rounds`), so a stage routed late still gets its full fix attempts. A clean reviewer never blocks a card.

**Advisory.** An `advisory: true` stage posts its report and its findings are read as clean: its findings never send the card to a fixer or block it. A provider stage fails closed even when advisory: a diff over `max_diff_bytes` or with no text hunks (`stage-review.sh` exit 7) blocks the card, and repeated provider failures (exits 1, 3 and 6 count as report errors) block it under the `action_failures` rule like any other stage.

**Trade-off.** A finding is fixed and re-reviewed in its own stage only. Earlier stages are not re-run, so a later stage's fix is not seen again by the evidence reviewer or by an earlier stage. The reviewed-heads rule still applies: a PR is merged only at a head some reviewer saw, so a fix that lands after the last review is reviewed again before it merges.

**A provider stage** takes `model`, `timeout`, `max_output_tokens` and `max_diff_bytes` (below) in place of `agent`, and the supervisor runs it with `stage-review.sh` instead of dispatching an agent. It sends the card body, the stage's `brief`, the round, the previous round's Critical and Important findings, the latest implementor or fixer report and the PR diff (the prompt is `scripts/providers/stage-review-prompt.md`) to that provider, and nothing else from the repo: it has no tools and no worktree, so it runs no tests.

## `models.reviewer`

A model string selects the Claude evidence reviewer and defaults to `opus`. To run
evidence review through a command provider, configure it as follows.

```yaml
models:
  reviewer: { provider: codex, model: gpt-6-astra, timeout: 1500 }
  escalation: opus
```

The provider must define a `review_command`. Set an escalation model. The timeout is an integer from 1 to 1500 seconds and
defaults to 1500. Both attempts share this timeout. The Codex preset restricts
writes to the scratch clone, where the runner sets the provider's `TMPDIR`. A reviewer-local `mktemp` wrapper routes bare `mktemp` and `mktemp -d` to explicit templates there, because macOS otherwise prefers Darwin's shared temp directory. Explicit arguments are passed through unchanged. On macOS, a reviewer-local `ps` adapter supports only `-o lstart= -p PID` (either option order), reading the real start time through `libproc`. This avoids executing the system setuid binary; the adapter does not alter sandbox policy. macOS may allow this basic start-time metadata query for processes outside the sandbox as well. Other `ps` queries fail explicitly.
The Codex preset enables the command network proxy, permits local listeners and localhost HTTP requests, and supplies no public-domain allow rules. Proxy ports are ephemeral so concurrent reviews do not collide. Scratch write restrictions and shared-temp exclusions remain enabled. This requires a Codex CLI supporting `features.network_proxy` (validated with 0.167.0). Custom review commands must provide equivalent isolation. With this form,
each agent review stage must set its own model.

## `providers`

A review stage names either an `agent` (a Claude subagent) or a `provider` (a model reached over an OpenAI-compatible chat API). A stage sets exactly one; `config.sh` exits 5 with `review.stages[<i>] must set exactly one of agent and provider` otherwise.

```yaml
providers:                       # optional; a preset name needs no entry
  corp:
    base_url: <an https address>
    api_key_env: CORP_LLM_KEY
    max_tokens_param: max_tokens # or max_completion_tokens (the default)
review:
  stages:
    - name: security
      provider: openai
      model: <model id, passed verbatim>
```

Built-in presets are `openai`, `gemini`, `openrouter`, `ollama` and `codex` (a command provider, below); their values are in `scripts/providers/presets.json`. A `providers.<name>` entry is merged over the preset key by key, so `providers.openai.api_key_env: WORK_OPENAI` keeps the preset's `base_url`. The merged output holds an entry for every provider named by a stage or the evidence reviewer, or defined in the file. A provider the file defines that no stage uses prints a warning on stderr and changes nothing else.

| Key | Rule |
|---|---|
| provider name | matches `^[a-z][a-z0-9_-]*$` |
| `base_url` | an https address, or an http address whose host is `localhost`, `127.0.0.1` or `[::1]` with an optional numeric port; no userinfo (`user@`) in either (`base_url must not contain userinfo`). `chat.sh` repeats both checks before any request |
| `api_key_env` | the name of an environment variable, matching `^[A-Z_][A-Z0-9_]*$`; `null` only for a loopback `base_url` |
| `max_tokens_param` | `max_tokens` or `max_completion_tokens`; ignored when `command` is set |
| `command` | optional string run with `sh -c` instead of an HTTP call, with `{model}` replaced by the stage's `model`. Needs `base_url` and `api_key_env` to be null (`providers.<name> sets both command and base_url`, `providers.<name>.api_key_env must be null when command is set`, both exit 5) |
| `review_command` | optional command for evidence review in a scratch clone. Requires `{dir}` and supports `{model}`. Exclusive with `base_url`. Sandbox bypass flags and `danger-full-access` are forbidden. |
| `implement_command` | the command of a provider implementor, a non-empty string. Required when `implementor.provider` names the provider; run by `implementor-run.sh` (see [the runner](#the-provider-implementor-runner)), which replaces `{dir}`, `{model}`, `{tmp}`, `{gitdir}` and `{gitcommon}`. A provider with it and no `base_url` needs no chat API settings, unless a review stage names it. |
| `models` | optional list of model ids, weakest first, that a provider implementor [escalates](#implementorprovider-and-implementormodel) through; `config.sh` does not check it |

If a stage's `api_key_env` variable is unset or empty, `tick-plan.sh` warns once (`stage <name>: <ENV> is not set; provider reviews will fail`) and plans that stage's `review_stage` as `wait` with the reason `stage <name>: <ENV> is not set`, so the card is not failed on every plan; a card entering the stage still moves, and its review waits until the variable is set. To make the whole plan hold instead, add a preflight check (see [`commands.preflight`](#commandspreflight)): `test -n "$OPENAI_API_KEY"`, and for stage labels `review-stages.sh setup`.

Config never holds a key. `api_key`, `key`, `token` and `secret` under a provider are rejected, and the message does not repeat the value.

A provider stage also takes `model` (required) and three positive integers: `timeout` (seconds, default `600`), `max_output_tokens` (default `16000`) and `max_diff_bytes` (default `400000`). An agent stage has `provider: null`, and defaults `model` to `models.reviewer` when it is a string. Tokens are the only unit: nothing is priced, and an old `price` key on a stage or on `models.reviewer` is ignored.

**A command provider** (an entry with `command`, such as the `codex` preset) runs a local program instead of calling an HTTP API. `chat.sh` joins the prompt's system and user text, system first, and writes it to the command's stdin with the repo root as the working directory. Stdout is the reply; a non-zero exit or an empty stdout is a provider failure (exit 1, the command's stderr on stderr), and the stage's `timeout` applies to the command. The reply carries no token counts, so `stage-review.sh` records `input_tokens` and `output_tokens` as `null` (unknown, never 0) in the ledger. The model id must match `^[A-Za-z0-9][A-Za-z0-9._:/-]*$`, since it is placed into the command line. The `codex` preset is `codex exec --skip-git-repo-check -s read-only -m {model}`: it reviews under the Codex CLI's own login (a ChatGPT subscription, no API key) and needs `codex` on `PATH`.

```yaml
providers:
  codex: {}                      # or omit; the preset is built in
review:
  stages:
    - name: second-opinion
      provider: codex
      model: gpt-6-astra
```

**Data egress.** A provider stage sends the card body, the stage's `brief`, the round, the previous round's Critical and Important findings, the latest implementor or fixer report and the PR diff (the prompt is `scripts/providers/stage-review-prompt.md`) to that provider. A command provider sends the same card, findings, report and diff to the program it runs, and whatever that program forwards (the `codex` preset sends them to OpenAI through the Codex CLI). A provider evidence reviewer is also sent, for a child of an epic, the epic's title, intent and design (`evidence-review.sh --epic-file`). A Codex evidence reviewer can read the whole repository and sends what it reads to OpenAI through the Codex CLI. Use a provider only for repos whose code and cards you may send to it.

## `limits`

The supervisor reads `limits.concurrency`, `max_hours`, `max_tokens`, `max_tokens_per_card`, `max_turns`, `rate_limit_max_wait` and `rate_limit_margin` (see [overnight.md](overnight.md#limits)). `max_tokens` and `max_tokens_per_card` count input, output and cache-write tokens; cache reads are shown in the ledger and on the board but not counted. `config.sh` exits 5 when `rate_limit_max_wait` or `rate_limit_margin` is not a non-negative number.

| Key | Default | Meaning |
|---|---|---|
| `limits.rate_limit_max_wait` | `3600` | seconds: a GitHub rate limit whose reset is further away than this pauses the supervisor |
| `limits.rate_limit_margin` | `5` | seconds added after the reset time before new work starts |

`limits.max_cost_usd`, `limits.tick_interval`, `limits.min_tick_gap`, `limits.max_consecutive_failures` and `models.manager` belonged to the tick system, which is gone: `config.sh` exits 5 naming each one it finds. Delete them from `.fleet-board.yml`.

## `supervisor`

| Key | Default | Meaning |
|---|---|---|
| `supervisor.reconcile_interval_seconds` | `30` | seconds between planning cycles when nothing else wakes the supervisor; `config.sh` exits 5 below the 10 second floor |
| `supervisor.min_plan_gap_seconds` | `30` | a board-wide planning pass starts no sooner than this after the previous one ended, and no sooner than that pass's own duration, so planning never takes more than half the loop's time. A wake-up does not shorten the gap: a session that ends has its card planned alone at once, and `resume` still runs a board-wide pass at once. `supervisor status --json` reports the last pass as `last_plan` (`ended_at`, `seconds`) |
| `supervisor.progress_timeout_seconds` | `900` | seconds a role session may go without output before it is stopped (script actions have no progress timeout) |
| `supervisor.attempt_timeout_seconds` | `7200` | seconds one action may run in all; must exceed `shutdown_grace_seconds` |
| `supervisor.shutdown_grace_seconds` | `30` | seconds a stopped session gets to exit before it is killed |
| `supervisor.retry_backoff_seconds` | `60` | first wait after a failed action; it doubles with each further failure, up to an hour |
| `supervisor.aging_seconds` | `900` | seconds a waiting card waits before its rank improves by one step |
| `supervisor.provider_concurrency` | `{}` | a cap on running actions per provider (`claude` or a name under `providers`) |
| `supervisor.scope_ignore` | `[]` | path globs left out of every scope overlap check |
| `supervisor.version_files` | `[]` | path globs of JSON files whose `"version"` conflicts `update-branch.sh` may resolve, and whose versions must stay above the base |
| `supervisor.session_log_days` | `14` | days a session log (`card-*.jsonl`, `card-*.err` in `runs/sessions/`) is kept; the supervisor deletes older ones when it starts, and `0` keeps everything. A failed delete is a warning, never a failed start |

**`supervisor.log` rotation.** Before `start --detach` opens `runs/supervisor.log`, a file over 10 MB is renamed to `supervisor.log.1`, replacing any older `.1`, and a fresh file is started. A log of 10 MB or less is appended to.

**Path globs** (`scope_ignore`, `version_files`) are repo-relative and matched one path segment at a time: `*` and `?` never cross `/`, `[...]` and `[!...]` are character classes, and a `**` segment matches any number of segments (none included). So `src/*` matches `src/a.py` but not `src/deep/a.py`, `*.json` matches only top-level JSON files, and `**/package.json` matches one at any depth. Paths and globs are cleaned first (`\` to `/`, no leading `./`, no trailing `/`) and matched case-sensitively. One definition serves every caller: `scripts/path-glob.jq` for the shell scripts and `scripts/supervisor/scopes.py` for the supervisor, kept identical by a parity test. `config.sh` exits 5 unless each key is a list of non-empty strings with no leading `/`, no `.` or `..` segment, something besides wildcards and separators, and a pattern that compiles (`[z-a].json` does not); the supervisor refuses an uncompilable one too.

`supervisor.scope_ignore` is for files every PR touches, such as version manifests. Without it, two PRs that each bump `.claude-plugin/marketplace.json` overlap on that file, so only one of them runs an action at a time. The scheduler, its reservations, and the Ready-card start check in `tick-plan.sh` drop matching paths from a card's declared Scope and its PR file list (and from running claims and reservations) before they check for overlap. A card whose every path matches keeps its paths, so it never turns into a whole-repo scope. For example `scope_ignore: [".claude-plugin/marketplace.json", "plugins/*/.claude-plugin/plugin.json"]`.

A card's declared Scope is read from its `## Scope` section: backticked spans, and also plain-text path tokens (a run with no whitespace that holds a `/` or ends in a file extension, with a leading `(` and trailing `.`, `,`, `:`, `;`, `)` stripped). Prose words with neither are ignored. A token ending in `/` is a directory scope. One parser, `fb_card_scope_paths` in `board-lib.sh`, serves `tick-plan.sh`, the local `move` verb, the gate and `import-plan.sh`. A card cannot enter Ready from Backlog unless its Scope yields at least one path (the local `move` verb refuses, and the gate blocks `board-move.sh N ready`), and a drafted or imported card with no Scope path is refused before any card is written. A card the supervisor returns to Ready from a later column (a `stop --cancel`, a `stuck --release`, an unblock) is not refused, so it never stays in a column that holds other cards' starts. A card created straight into Ready (`board-create.sh --state ready`, as `verify-main.sh` and `file-followups.sh` do for `followups.status`) with no Scope path is created in Backlog instead, with a warning. The P0 card `verify-main.sh` files lists the merged PR's files as its Scope. A card already in Ready whose Scope yields no paths plans `wait` with the reason `Scope lists no paths`.

`supervisor.version_files` turns on version handling for the JSON files it matches (for example the same two manifests). It does three things:

- **Version-only conflicts.** When merging the base into a card's branch conflicts only in matching JSON files, and every conflict hunk differs only in `"version": "X.Y.Z"` lines (semver, optional `-prerelease`) that are identical apart from the value, `update-branch.sh` resolves each line from its own two sides: the higher version (compared numerically, a release above its prereleases), or, when that is not strictly above the base side, the base side plus one patch (a prerelease base gives its own core, so `0.29.0-rc.10` gives `0.29.0`). Each file must still parse with `jq`; then the merge is committed and pushed. Any other conflict, a non-matching file, a symlink, or a mix with a real conflict goes to the fixer, and the comment says why.
- **Versions above the base.** After any merge of the base, each `"version"` key the branch bumped in a matching file whose merged value is not strictly above the base's is raised to the base plus one patch, key by key, in one more commit. A key counts as bumped by the branch when one of the branch's own non-merge commits on the file (`git log --no-merges --full-history origin/<base>..HEAD -- <file>`; a bump cherry-picked from the base counts too, and is raised again, which is harmless) changed it against that commit's parent, and the head value differs from the value at the fork point (so a reverted bump does not count). A merge of the base, even one that took the base's side of the file, never hides the bump (`scripts/version-lib.sh`, shared with `tick-plan.sh`). A version file the branch changed that is missing at the head fails the run, and holds the card in the plan. Two PRs that made the same bump merge cleanly, so this is what keeps the second one above `main`. Other keys are left alone. Each string `"version"` key must sit on its own line for the raise to edit it; otherwise the run fails.
- **The plan.** `tick-plan.sh` plans `update_branch` (reason `version not above base: <files>`) instead of `review`, `review_stage` or `merge` for an open PR with such a key, compared against the PR's own `baseRefName`. When the base branch, `origin/<base>` or the head commit cannot be read, the card waits (`version check needs <ref>`) instead. Cost: one `gh pr view --json baseRefName` per open PR, and at most one `git fetch origin <bases>` (plus `refs/pull/<pr>/head` for a head that is not local) per 60 seconds, stamped in `<git common dir>/fleet-board-version-fetch`; a failed fetch does not fail the plan, which uses the local refs. Then local `git log` and `git show` per matching file.

Left empty (the default), none of this runs and every conflict goes to the fixer.

### `supervisor.allow_api_key`

| Key | Default | Meaning |
|---|---|---|
| `supervisor.allow_api_key` | `false` | `false`: `ANTHROPIC_API_KEY` is removed from the environment of every Claude session the fleet starts (role sessions, Planner sessions and import sessions), so they use your normal Claude login. `true`: the key is kept, for a project that means to bill it, such as clean-room authoring, where `claude -p --bare` needs it |

`config.sh` exits 5 unless `allow_api_key` is `true` or `false`. A provider review stage's own key variable (`providers.<name>.api_key_env`) is not touched; only `ANTHROPIC_API_KEY` is removed.

**Warning.** `fleet-board up` and `fleet-board supervisor start` print one warning line on stderr when they start with `ANTHROPIC_API_KEY` set. With `allow_api_key` off it says the key will not reach the fleet's sessions; with it on, it says the sessions will bill the key. With the variable unset they print nothing.

### `supervisor.version_bump` and `supervisor.version_bump_paths`

| Key | Default | Meaning |
|---|---|---|
| `supervisor.version_bump` | `pr` | `pr`: every PR carries its own version bump (the behaviour described above). `merge`: the merge lane raises the versions, so a PR never touches the version files |
| `supervisor.version_bump_paths` | `["**"]` | path globs (same rules as the other path globs, but `**` is allowed): under `merge`, the lane raises the versions only when the PR changes at least one path (other than a version file) that matches |

`config.sh` exits 5 unless `version_bump` is `pr` or `merge` and `version_bump_paths` is a list of non-empty strings that compile as globs. Everything below applies only under `merge` with `supervisor.version_files` set.

- **The lane bumps.** After the card is in `merging` and before `gh pr merge`, `merge-reviewed.sh` runs `update-branch.sh <n> <pr> <branch> <worktree> --lane-bump <level> --bump-paths <globs>` in the card's worktree. That merges `origin/<base>` into the branch (version-only conflicts are resolved as above), sets every string `version` key of every version file to the base branch's value plus one bump, commits `Raise versions above origin/<base>`, and pushes. Then `gh pr merge --match-head-commit` pins the new head. The manager note's `pending_merge` and `merge_operation` keep the planned `head_sha` and add `bumped_head`; a refusal is recorded against the bumped head. `review-drift.sh` already accepts a version-only commit as reviewed and is unchanged. Raising only one plugin's entry in a marketplace with several plugins is not supported: every key is raised.
- **How much.** A patch bump by default. The card label `fleet:bump:minor` gives a minor bump (`X.Y+1.0`), `fleet:bump:major` a major one (`X+1.0.0`). Both labels on one card merge nothing: `merge-reviewed.sh` reports the card and exits 1 until a person removes one.
- **A refused merge.** The next attempt computes the bump from the base as it is then; a version already at that value is left alone, so a bump pushed by a refused attempt is not repeated and none is skipped twice.
- **A PR that changed a version file anyway.** The lane's value wins.
- **The planner.** Under `merge`, `tick-plan.sh` no longer plans `update_branch` for `version not above base` on a card that goes through the lane. A card bound for Human QA (the `needs-human-qa` label, or a path in `human_qa_paths`) is merged by a person and never enters the lane, so it keeps the `pr` behaviour: `update_branch` raises its version and keeps it above the base.

## `board.dir` and `board.port`

`board.dir` is where the cards live: `<board.dir>/cards/<n>.json`, the `next` counter, and the `active/` markers. The default is `.fleet-board`. It is relative to the repo root, so it cannot be absolute or contain `..`; `config.sh` exits 5 for either.

`board.port` is the port the board page listens on, on `127.0.0.1`. The default is `8765`. It must be an integer from 1024 to 65535. `board-web.sh --port N` overrides it for one run.

## `board.allowed_hosts` and `board.tailscale.allowed_logins`

`board.allowed_hosts` (default `[]`) is a list of host names the board page accepts in the `Host` header besides loopback. With the default only loopback names are accepted.

`board.tailscale.allowed_logins` (default `[]`) is a list of Tailscale logins allowed to use the page through `tailscale serve`. With the default no tailnet request is accepted. Every login on it can start the supervisor and run Claude sessions on this Mac, and Open terminal is refused for tailnet requests. See [Reaching the board from your tailnet](../README.md#reaching-the-board-from-your-tailnet).

## `board.repos`

`board.repos` lets one board hold cards for more than one repository. The default is an empty list: every card belongs to `board.repo`. Each entry is an object with two keys:

```yaml
board:
  repo: user/myProject
  repos:
    - repo: user/otherProject
      path: /Users/me/Projects/otherProject
```

- `repo` is `OWNER/NAME` and must differ from `board.repo`. A repository appears at most once.
- `path` is the local checkout of that repository. It must be absolute, and it must not contain a `..` segment.

A card names its repository in its `repo` field. A card with no `repo` field belongs to `board.repo`. Set it when you create the card with `board-create.sh <title> <body-file> --repo OWNER/NAME`. `config.sh` exits 5 with the entry's index when `board.repos` is not a list or an entry breaks these rules.

## `board.terminal_command`

`board.terminal_command` is the command the board's "Open terminal" link runs, as a list of strings. `{dir}` in any item is replaced by the card's directory (its worktree). It must be a list of strings and at least one item must contain `{dir}`; `config.sh` exits 5 otherwise. The default is `["open", "-a", "Terminal", "{dir}"]`. To use iTerm instead:

```yaml
board:
  terminal_command: ["open", "-a", "iTerm", "{dir}"]
```

## Finding the file

`config.sh` uses `$FLEET_BOARD_CONFIG` when set, then `.fleet-board.yml` at the git root, then the one in the main checkout (for a linked worktree). Its exit codes: 3 no config, 4 the file is not valid YAML or uses YAML outside the supported subset, 5 an invalid value.

## YAML subset

`config.sh` parses the file with a bundled jq script (`scripts/yaml.jq`), so nothing beyond `jq` is needed. It reads block and flow maps and lists, plain, single- and double-quoted strings, `|` and `>` block strings, and `#` comments. It rejects anchors, aliases and tags, tabs used for indentation, duplicate keys, more than one document, and maps inside a block list item, naming the line.

## How the board works in detail

**One writer per card.** Every card write takes a per-card lock and rewrites the file whole, so two writers on one card never leave it half-written. The page's edit and the agents' comments change disjoint fields (`edit.sh` never touches `comments` or `state`).

**One step at a time.** The supervisor asks `tick-plan.sh --candidates` for the next action of each open card, admits what fits (`limits.concurrency`, `supervisor.provider_concurrency`, scope reservations less `supervisor.scope_ignore`), and runs each one: a role session, a provider review, or a script. When an action ends it plans again. A review (its first round, `start_review`, included), a stage review and a branch update (`update_branch`) take a slot and wait for their own card, but claim no scope: they never wait on another card's files and never hold up a writer (an implementor, a fixer or a merge) on them.

**Conflicting PRs.** An open PR on an In Progress or In Review card whose `gh pr view --json mergeable` answer is `CONFLICTING` gets the action `update_branch` from `tick-plan.sh` (reason `PR #<pr> has merge conflicts with its base branch`) instead of `start_review`, `review`, `fix` or any other action. The lookup is best effort: a failed or unreadable answer reads as unknown and plans nothing. `scripts/update-branch.sh <n> <pr> <branch> <worktree>` carries the action out: it fetches `origin`, merges `origin/<base>` into the branch with a merge commit and pushes with a plain `git push`; it never rebases and never force-pushes. A clean merge leaves the card in its column and adds `last_update` (`sha`, `base`, `changed`) to the manager note. It leaves the note's `last_review` as it is: a clean merge of the base needs no new review, and the next plan has a `review` only when a commit after `last_review` is not a clean merge (see Reviewed heads). A merge that conflicts is aborted and not pushed; the script comments with the conflicted files, leaves the card where it is, adds `conflicted_files` (every file, test files included) to the manager note, counts the conflict toward `action_failures` and exits 1. With `supervisor.version_files` set, version-only conflicts in matching files are resolved here and versions are kept above the base (see [`supervisor`](#supervisor)). The worktree must have the branch checked out. A push is made whenever the local branch differs from `origin/<branch>`, and checked by a fetch afterwards. Once the merge has started and until the push is verified, any failure (a rejected push, a failed raise or commit) undoes it; a head `origin` already has is never rewound: a merge in progress is aborted, files the run wrote are restored, and the branch is reset with `git reset --keep` to where it was, then the script exits 1, so the next run merges again. A refused `reset --keep` is reported. Otherwise it never resolves a conflict itself: a note with `conflicted_files` plans the action `fix` from `tick-plan.sh`, with one finding `merge conflict in <file>` per file, so the fixer re-runs the merge of the base, resolves every conflict and commits a merge commit (never a rebase or a force-push). In a conflict region of a test file the fixer keeps every test and assertion from both sides; when both cannot be kept, or a touched test fails after resolving, it reports `blocked`, pushes nothing, and the card moves to Blocked with the conflicted files named. A resolved merge resets `last_review`, so the next plan has a `review`: a merge with conflict resolution never skips review.

**The manager note.** The supervisor keeps no card state of its own. Everything it needs to resume a card lives in one comment on that card, starting `<!-- fleet-board:manager-note -->`, with a JSON block holding the branch, worktree, PR, review round, models and failure counts. Leave it alone unless a card was blocked for no progress: then `note.sh reset-failures <n>` clears the count.

**Reviewed heads.** A PR is merged only at a head a reviewer saw. When an In Review PR's head has moved past the note's `last_review.sha`, `tick-plan.sh` plans `review` instead of `merge` (or `mark_ready`, `to_human_qa`), unless every commit since is a merge of the base branch whose tree equals the tree `git merge-tree --write-tree` produces for the commit's two parents. That is a clean merge of main: it skips re-review. A merge that needed conflict resolution, carries extra changes, or any non-merge commit does not. The merge's second parent must be on the base branch (`origin/HEAD`, else `origin/main`), not just named so in the subject. With `supervisor.version_files` set, the version changes `update-branch.sh` makes also skip re-review: a single-parent commit that changes only whole-line `"version"` values in files matching `version_files`, and a merge of main whose only difference from git's automatic merge is such values in those files (with the values masked, each file is the clean three-way merge of its parents). Only the document's top-level `version` and a marketplace's `plugins[].version` may change, each to a semver value strictly above the old one (in a merge: the value git's three-way merge of the two sides gives, or above both sides). Any other `"version"` key, such as a nested source pin, still needs a review, and each changed file must still parse as one JSON value. `scripts/review-drift.sh <reviewed-sha> <head-sha>` makes the call (`reviewed` or `unreviewed`); it needs the commits in the local checkout, tries one `git fetch origin`, and reads any failure as `unreviewed`. Under `merge.policy: auto`, gate G2 refuses `gh pr merge` on a `fleet/<n>-*` PR when the same check fails.

**Accepting a change.** When a card is Blocked for something a person has looked at and accepted (an unreviewed merge of `main`, a test edit a fixer may not touch), run `bash <scripts>/accept.sh <n>` (the scripts directory is the plugin's `scripts/`). On the board page, the same acceptance is the Accept button in the card's drawer (asks you to confirm); the page calls `POST /api/cards/<n>/accept`, which runs `accept.sh`, and a refusal shows its message in the drawer (HTTP 409). In one `note.sh merge` it sets the note's `action_failures` to 0 and `last_action_error` to null, moves the reviewed-sha baseline (`last_review.sha`) to the PR's current head, clears the previous review's findings and what the block left in the note (`blocked_findings`, `blocking_pr`, `blocked_from`), records `accepted` (`login`, `at`, `sha`) in the note, and sets the note's `state` to the column the card moves to, so the plan does not treat the card as still moved back from Blocked. After that the PR is reviewed again from that sha, in round 1 too (the reviewer and `evidence-review.sh` get it as the reference instead of the merge-base): the commits and test edits up to it are not flagged, and an open finding that a test was weakened is forgiven. Every other check runs again and raises whatever is still wrong. A commit pushed later is flagged again. The exception is an Acceptance item the reviewer maps with `CHECKED` that says no test was weakened: that check reads the whole PR, so it raises the accepted edit again and the fixer may restore the test. Remove that item from the card before you accept such an edit. The command exits 1 with a message, and leaves the note unchanged, when the card is not Blocked, the note names no PR, or the PR head cannot be read. An `accepted` entry counts only when its `login` is the local login (`FLEET_BOARD_USER`, else `USER`, else `id -un`; not the authenticated `gh` login) and, in round 1, while its sha is still an ancestor of the PR head (the reviewer otherwise compares against the merge-base); otherwise the plan reviews the PR head instead of fixing. After the note write it moves the card out of Blocked, to the state in the note's `blocked_from` (`ready`, `in_progress` or `in_review`; `in_review` when the note has none). A card still in round 0 goes to `in_progress` instead of `in_review`, so the plan starts a review rather than treating the PR as clean. A card returned to `ready` is started again, so the implementor runs before the next review. If the note write fails the card is not moved; if the move fails `accept.sh` exits 3 with the reason, the note stays written, and you move the card by hand.

**Dependencies.** A card's `blocked_by` field lists the card numbers on this board that must be Done first. Set it in the page's drawer, with `board-create.sh` or `edit.sh` (a blocker that is a missing card, or the card itself, is refused with exit 2; `edit.sh` checks only the refs the edit adds, so a stale ref already stored never blocks a save), or by a `## Depends on` section in a body you give `board-create.sh`, which is split into the field (`- #22` per bullet; a dependency in another repo cannot be a blocker and stays in the body as prose with a warning). A blocker is met when its card is in `done`. A `wont_do` blocker counts as unmet and adds the warning `#<n> depends on <ref>, which was closed as not planned`. A blocker in another repo is outside this board: it is not looked up and adds a warning. A card file that cannot be read skips the card for that plan with the reason `lookup failed: <command>`, like every other lookup in `tick-plan.sh`.

Only a Ready card with acceptance items is gated, and only at the start: `tick-plan.sh` plans `wait` with the reason `waits for <ref> (<state>)[, <ref> (...)]` and lists the refs in the card's `waiting_on`. The card stays in Ready and does not count towards the plan's `dispatchable`. In Progress, In Review and Blocked cards are never gated. On a `wait` the supervisor posts `Waiting for <refs>` once and records the refs in the note's `deps_commented`; it posts again only when the unmet set differs. Nothing promotes a card from Backlog: when the blocker finishes, the supervisor starts the card if a person has already moved it to Ready. `deps.sh parse-card` and `deps.sh check` are the two halves; `/fleet-board:status` runs them to show the reason.

**Card fields.** A card holds `acceptance` (a list of testable bullets), `blocked_by` (card numbers) and `pr_url` beside its prose `body`. `pr_url` follows the manager note's `pr` (`pr_url_source: note`); a URL a person sets in the drawer is kept until a note names a different PR. Existing stores gain the fields with `migrate-card-fields.sh`.

**Worktree cleanup.** The supervisor moves a finished card to Done but never removes its worktrees, because Claude Code's safety classifier blocks that deletion in unattended sessions. `/fleet-board:status` lists done cards that still have worktree directories and prints the exact command to remove them (`cleanup-done.sh`, run from the repo root outside any Claude session).

**Follow-ups.** A role that notices work outside its card reports it under `Out of scope:` or `Bugs found:`. The supervisor files each item as a card in the `followups.status` column (default `ready`, or Backlog when the item has no testable check). A bug gets the `bug` label and a body with repro, expected and observed. An item whose title matches an open card is linked to it with a comment instead of being filed again. Roles never create cards themselves.

**Checking `main`.** After a PR merges, the supervisor checks `main`: the typecheck and the PR's test files, in a separate `main-check` worktree. If `main` is red, it files a `[P0] main is red after #<pr>` card in the `followups.status` column (default `ready`).
