---
name: import-plan
description: Use when the user has a spec and one or more implementation plans and wants them turned into fleet-board cards - groups plan tasks into PR-sized cards, infers dependencies across repos, shows a dry-run table, and after confirmation creates the cards in dependency order on the local board. Invoke as /fleet-board:import-plan <spec> <plan...> [--status ready] [--epic <id>] [--preview <file>].
user-invocable: true
---

# fleet-board: import-plan

Turns a spec plus per-repo plans into board cards. You do the reading and grouping;
`import-plan.sh` does the mechanical part (dependency order, real card numbers, state). It
writes each card's acceptance and blockers into the card's `acceptance` and `blocked_by`
fields. Never create cards yourself, with `gh` or by writing files.

## Locating the script

```
<this skill's base directory>/../../scripts/import-plan.sh
```

Substitute the real base directory announced when the skill loaded.

## Step 1: Read the inputs

Read the spec and every plan named in the arguments. Note each plan's repo (`owner/repo`).
`--status ready` in the arguments is passed through; the default is Backlog. `--preview <file>`
in the arguments makes the run stop after the dry run (see Step 3).
`--epic <id>` in the arguments names an existing epic: put that id in the `epic` field of every card.
The dry run refuses an id that has no epic and creates nothing, so relay that and stop. This skill never
creates an epic: a session is not allowed to. When the owner wants a new epic, tell them to make it on the
board page or in a terminal and to run the import again with its id.

Read each plan whatever its shape. `import-plan.sh parse` is an optional shortcut, not a
requirement: it applies only to plans with `## Task N: <title>` headings and `Files:` /
`Test steps:` blocks. For any other plan layout, group the tasks yourself and copy the
test steps verbatim as acceptance.

## Step 2: Group tasks into cards

Group plan tasks into PR-sized cards (one reviewable PR each). For each card write:

- `key`: a short unique id, `title`, `repo`, `labels`.
- `why`: the problem, from the spec.
- `scope`: bullets from the tasks' Interfaces and files.
- `acceptance`: one testable behavior per bullet, from the tasks' test steps and exact
  values. Give plain text; the script adds the `- `.
- `produces` and `consumes`: the interface names from the tasks' Interfaces
  (Produces/Consumes). Use identical spelling for the same interface in both places, also
  across repos. The script infers each card's blockers (`blocked_by`) from them. Use `depends_on` (card keys or
  `owner/repo#N`) only for a dependency no interface shows.

A check no agent can run (on a device, on an iPhone, Human QA, simulator, by hand) stays out of `acceptance`:
card lint refuses it (`manual-check`). Put those checks in `why`, after the problem, under a
`## Human QA` heading with one `- ` bullet each (the card has no separate Human QA field), with no file paths
or `.md` names in the bullets, and add the `needs-human-qa` label to the card: without it the card never enters Human QA.

Write `{"cards": [...]}` to a cards file. With `--preview`, and when the file holds two or more cards and no
`--epic` was given, add a top-level `epic` object `{"title", "intent", "design"}`, each a non-empty string written
from the spec or the conversation: the title names the whole change, the intent says why it is made, the design
says how it is built. Drafting is not creating: the board server makes the epic when the owner creates the cards,
and neither this skill nor `import-plan.sh` does. A file with one card has no `epic` object, and neither does one
run with `--epic`.

Without `--preview`, the cards file is a file in the system temp
directory (create it with `mktemp`). With `--preview <file>`, write it with the Write tool to
`cards.draft.json` in the directory of `<file>`, and use that file as the cards file below.

## Step 3: Dry run

```bash
bash <scripts>/import-plan.sh <cards file> --dry-run
```

Show the user the table (title, repo, depends on, labels). Fix the cards file and rerun
if a dependency or title is wrong. Nothing is created in this step.

A `--preview` session runs with only the commands in this skill pre-approved: the dry run above
and the final `cp`. Run them exactly as written. Any other command (`git`, `ls`, `grep`) may be
denied; a denied command is not a reason to skip the dry run, so use Read, Grep and Glob instead and
run the dry run anyway. If the dry run itself is denied, report that and stop; do not claim a clean run.

With `--preview <file>`, dry-run `cards.draft.json` in the directory of `<file>`, then copy it to `<file>` after a clean dry run, print the table,
and stop: do not run Step 4, do not ask.

## Step 4: Confirm and create

Ask the user whether to create the cards. Only on a yes, run:

```bash
echo y | bash <scripts>/import-plan.sh <cards file> [--status ready]
```

On no, run nothing. Report the `Created #N: <title>` lines the script prints. Before the table the script lints every card (the same rules as `/fleet-board:lint`) and
creates nothing while one fails: fix the card in the cards file and rerun. A failure
(cycle, unknown dependency, lint) exits 1 with the reason; relay it.


If a card's Why or Acceptance names a `.md` doc that is missing on the default branch,
the script lists the docs and asks: `[m]` commit and merge the docs first, or `[e]` embed
the section into the card. Ask the user which, then pipe both answers
(`printf 'y\ne\n' | ...`). `m` (or no answer) creates nothing and exits 1; `e` replaces the
reference with the section text from the working tree. Role worktrees branch from the
default branch, so a card must never point at a file that is not there.
