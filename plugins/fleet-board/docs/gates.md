# Gates and other plugins

## The gates

`hooks/gate.sh` is a `PreToolUse` hook on Bash. It reads every Bash command a role agent (or any Claude session in the repo) is about to run, and blocks it with exit 2 and a one-line reason:

1. **Human QA.** Nothing moves a card out of `human_qa`: not `board-move.sh` or an adapter's `move.sh`, and `import-github.sh --force` keeps a card that is in `human_qa` instead of overwriting it. Cards live in files under `board.dir`, so there are no GitHub label or Status writes to gate; see the raw-write residual below.
2. **Merges.** Under `merge.policy: human`, every `gh pr merge` is blocked. Under `auto`, a merge is blocked when it uses `--admin`, names no PR, targets a draft, or the PR's checks are not green. For a fleet PR (head branch `fleet/<n>-*`) it is also blocked when the title, the body or any commit message holds a GitHub closing keyword before an issue reference (`scripts/pr-closing-check.sh`), since card numbers on the local board are not GitHub numbers and the merge would close an unrelated issue or PR. `merge-reviewed.sh` runs the same check before every headless merge, for every PR it would merge. A merge is also blocked when the PR's base branch is not the default branch (`origin/HEAD` without the `origin/` prefix, else `main`), with `fleet-board gate: PR #<pr> targets <base>, not the default branch`: a child PR must never land in its parent's branch after the parent was reviewed. `merge-reviewed.sh` refuses the same way (`PR #<pr> targets <base>, not <default>; not merged`, exit 1). When the base cannot be read, both refuse. Raw merges through the API are blocked.
3. **Ready.** `board-move.sh N ready` is blocked when the card's `acceptance` field is empty, whatever its body says.
4. **Epics (G5).** Only a person or the supervisor changes an epic. A command that runs `epic.sh` with a verb other than `read`, `list`, `pending`, `relations` or `report` is blocked with `fleet-board gate: only a person or the supervisor changes an epic; use the board page or a terminal`. Every word whose file name is `epic.sh` is checked, and so is a pattern that may expand to it (`epi?.sh`, and `*.sh` or `????.sh` where a command runs it: as the command, or the script a shell or wrapper runs, never as a plain argument such as `rm build/*`), so a wrapper (`timeout`, `env`, `nohup`, `sudo`, `xargs`, `find -exec`, `.`, `source`, `bash -x`, `git bisect run`) does not hide a call, and a verb the hook cannot read (a variable, words from `xargs`) is blocked. The script may be named by a reader that never runs its arguments: `cat`, `grep`, `head`, `tail`, `wc`, `diff`, `ls`, `rg` without `--pre`, `sed` without `-f` or an `e` command or flag, `git diff`, `log`, `show`, `blame`, `status`, `grep` or `ls-files` with no `-c` and no `-O`, and `bash -n` with no other option. When a reader prints the script and the call has a pipe or a substitution, every command in the call must be a reader or inert (`echo`, `printf`, `true`, `:`), so its text cannot reach a shell (`cat epic.sh | bash -s ...`, `bash -c "$(cat epic.sh)"`, in a group or subshell too). Input redirected from the script or a pattern that may expand to it (`bash < epic.sh`, `< epi?.sh`, `<> epic.sh`) is blocked. The bare word `epic` is never matched.

The gate is inert in a directory without `.fleet-board.yml`, so it does nothing in other repos. With an invalid config, it fails closed and blocks board and merge commands until the file is fixed. A command with no gated keyword passes after one `jq` call, without reading the config or the network. When it can't tell what a gated command would do (a variable where a card, PR, state or directory belongs) or can't look up the board or PR in time, it blocks.

`FLEET_BOARD_GATE_TIMEOUT` caps the lookups in one call, in seconds: 45 by default, at most 50. The hook's own timeout is 60 seconds, after which Claude Code lets the call through. Without `jq`, the hook exits 0 silently, but every fleet-board script needs `jq` too, so board commands fail anyway.

## A commit and a PR in one call

A single call such as `cd sub && git commit -F- <<'EOF' ... EOF` followed by `gh pr create --draft ...` is allowed. None of its commands is gated (`git commit` and `gh pr create` are not, and the heredoc body is read as text), so the gate exits 0 without reading the config or the board, and does not need to know where the `cd` goes. This holds for the heredoc piped to `git commit -F-`, for `cat > msg.txt <<'EOF'` followed by `git commit -F msg.txt`, and for `git commit -m "$(cat <<'EOF' ... EOF)"`. The decision is per command, not per call: adding a gated command to the same call (`... && gh pr merge 3`) is judged as before, in the directory the `cd` leads to, and a `cd` the gate cannot resolve before a gated command still blocks it. `tests/test-gate.sh` (the `compound-commit-pr` cases) pins both. If a call like this was blocked, the gated word was in it (a commit message that quotes `gh pr merge`, say): see the false positives below.

## Limits

The gate reads command text before it runs. A string check cannot see:

- commands written to a script file and then run (`bash x.sh`), including `cat > x.sh <<'EOF'` or `tee x.sh <<'EOF'` with the script as a quoted here-document body, which is not read, even when `. x.sh` follows in the same call, and the same body written to a named pipe, `/dev/fd/N` or `/dev/tcp/...` that a shell started earlier in the call is reading (`mkfifo p; bash < p & cat > p <<'EOF'`);
- `gh api graphql -F query=@file` (a merge through GraphQL), and `-f query="$(cat q.graphql)"`;
- gh aliases (`gh alias set`) and gh extensions;
- HTTP clients other than `curl` and `gh api`: `wget`, `httpie`, `python -c`, `node -e` and so on;
- `git push origin :main` and other pushes: merges by push are not gated;
- obfuscation beyond what the hook decodes: `$'gh'`, `eval "$(printf ...)"`, a variable holding a whole command (`C="gh pr merge 5"; $C`), `alias` with `shopt -s expand_aliases`, `env -C dir` or `sudo -D dir`, and shell functions defined in an earlier Bash call;
- `gh ... -R owner/board` or `GH_REPO=owner/board` from a directory without a config, which is inert by design;
- `parallel board-move.sh ::: 14 ::: done`;
- for G5: `epic.sh` reached through a word the hook cannot read (`$E set-intent 1 f`, `for f in *.sh; do bash "$f" ...; done`), the script's text reaching a shell another way (a file, a here-document, a fifo written in the background, a variable set in an earlier call), a file name built at run time (`ls scripts/*.sh | xargs cat | bash -s ...`, `ls | grep ep`), a pattern for any script after a wrapper option that takes a value or a wrapper the hook does not know (`sudo -u root scripts/[!a-d]???.sh ...`, `bash -o pipefail ...`, `stdbuf -oL ...`), and the files under `board.dir/epics/` written directly;
- for the closing-keyword check: a PR on a branch other than `fleet/<n>-*`, `gh pr merge --subject` or `--body` text (which becomes the squash commit message), a body edited between the check and the merge, a merge in the GitHub UI, and keyword forms GitHub accepts beyond the ones `pr-body-check.sh` lists;
- `cd -P link/..`, which the hook resolves logically and the shell physically;
- raw writes into `board.dir` (`jq ... > .fleet-board/cards/3.json`, `mv`, `sed -i`), which are not board commands. This is a residual, not covered;
- with the board page running, `curl` against the page's API (`curl -X POST -H 'X-Fleet-Board: 1' http://127.0.0.1:<port>/api/cards/<n>/move`), which can move a card out of Human QA: the gate classifies `curl` only against the GitHub API. This is a residual, not covered.

It also blocks some harmless commands, because it prefers a block to a miss:

- commands that only mention a gated command, such as `git commit -m "fix gh pr merge docs"` or `grep -rn "gh pr merge" docs/` (quoted text is checked too, since `bash -c "..."` runs it);
- comments, and here-documents containing a gated command, apart from one shape: the body of `cat` or `tee`, with no `-` option and a delimiter written `'WORD'` or `"WORD"` (letters, digits, `_`) (`cat > f <<'EOF'`), nothing after the delimiter on its line, plain words before it, a delimiter line that exists, and only plain assignments or `mkdir`, `ls`, `echo`, `cat`, `tee`, `true`, `pwd`, `cd`, `rm` or `touch` as the command word of every earlier segment in the call (any other command, such as `gh`, a loop or a group, turns the skip off for the rest of the call), is treated as text and not read. Every other here-document (an unquoted delimiter, `VAR=1 cat <<'EOF'`, `cat <<'EOF' | bash`, `bash <<'EOF'`, one inside `$( )`) is still read as commands;
- `cd <dir>; gh pr merge N` after `true &&`, in a pipeline, or after `||`;
- `cd "$VAR" && ...`, `source env.sh && ...` and `popd && ...` before a gated command, since the directory is unknown;
- for G5: a command that names `epic.sh` outside a reader, quoted text included (`git commit -m "fix epic.sh"`, `grep -rn "epic.sh" plugins/`, `find . -name epic.sh`), a reader of the script in a call with a pipe or substitution and any other command (`cat epic.sh | sort`, `grep -n x epic.sh; npm test | tail`), a pattern for every script that a command runs (`bash tests/*.sh`), and input redirected from it (`grep x < epic.sh`, `while read l; do :; done < epic.sh`);
- a fleet PR that legitimately closes a GitHub issue: reword the reference (`See #12`) and close the issue by hand;
- calls over 64 KiB with a gated keyword, more than 32 gated commands in one call, or nesting deeper than 24.

To get past a false positive, put the text in a file (`git commit -F msg.txt`), phrase it differently, `cd` to a literal path, or split the call.

The gates stop agents that use the documented commands. Branch protection on GitHub remains the backstop for merges.

## Provider sessions

A provider session (Codex, say) runs without the PreToolUse hook, so `scripts/providers/guard/` replicates the limits outside the model.
Command shims for `gh`, `git`, `curl`, `board-move` and the premise-check script sit first on the provider's `PATH`; each runs `hooks/gate.sh`
on a payload built for the command, so the same rules block it, then adds the implementor's own: no card move, no `gh pr merge` or
`gh pr ready`, no push except to the card's own branch (never forced), no git command outside the card's worktree, no git write to
`.fleet-board.yml` or `.fleet-board/`, no write request to the board server. `post-run.sh check` compares `.fleet-board.yml`, the files
under `.fleet-board/`, the card state, origin's branches and files changed outside the worktree with the start, and a difference is an
attention. Residual: a script run by absolute path skips the shims; the provider's filesystem sandbox is the backstop. The Claude roles'
`PATH` is not touched.

## Other plugins

Role sessions load the other installed plugins and the user's `~/.claude/CLAUDE.md`, like any Claude Code session. A global instruction such as "open the PR in the browser" or a plugin hook that injects a skill mandate could, in principle, pull a role off its spec.

This was measured before release, on a setup with 16 other plugins (several with `SessionStart` and `UserPromptSubmit` hooks) and a global `CLAUDE.md` with branch, PR, TDD and browser directives. Across every role transcript, no role invoked a foreign skill or agent, asked the user a question, opened a browser, or created a PR beyond the implementor's one required draft PR. Isolated runs of the implementor and reviewer, with no user plugins or `CLAUDE.md`, gave the same counts and results. So fleet-board ships no isolation (`ROLE_ISOLATION: none`), and nothing reads `FLEET_BOARD_ISOLATE`.

Other setups weren't measured. A plugin with its own `PreToolUse` hook can still block a role's commands; a rule-based hook plugin with rules that match `gh` or `git`, for example. If a role's report or log shows commands denied by something other than `fleet-board gate:`, look there first.

Names and gates can't conflict otherwise: plugin skills and agents are namespaced (`fleet-board:status`, `fleet-board:implementor`), and the gate is the only `PreToolUse` hook fleet-board adds.
