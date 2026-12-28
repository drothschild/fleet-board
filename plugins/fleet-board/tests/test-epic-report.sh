#!/usr/bin/env bash
#
# Plain-bash tests for epic.sh relations and epic.sh report (card 573).
#
# Usage: bash plugins/fleet-board/tests/test-epic-report.sh

set -uo pipefail
unset CDPATH
unset FLEET_BOARD_ACTOR FLEET_BOARD_CONFIG FLEET_BOARD_LOCK_WAIT FB_CFG_FOR || true

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
SCRIPTS="$SCRIPT_DIR/../scripts"
USER="${USER:-$(id -un)}"
export USER FLEET_BOARD_USER="${FLEET_BOARD_USER:-$USER}"

PASS=0
FAIL=0
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

pass() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; printf '       %s\n' "$2"; }
eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected '$3', got '$2'"; fi; }

# mkrepo <name>: a git repo with a config (one extra repository, one ignored path) and three
# open epics: E1 Billing, E2 Search, E3 Login.
mkrepo() {
  local repo="$WORK/$1" t
  git init -q -b main "$repo"
  git -C "$repo" -c user.email=t@t -c user.name=t commit -q --allow-empty -m one
  printf 'board:\n  repo: "o/r"\nsupervisor:\n  scope_ignore: ["CHANGELOG.md", "gen/**"]\n' > "$repo/.fleet-board.yml"
  mkdir -p "$repo/.fleet-board/cards"
  printf '2\n' > "$repo/.fleet-board/next"
  for t in Billing Search Login; do
    printf '%s' "$t" > "$WORK/title.txt"
    printf 'Ship %s\nto customers.\n\nSecond paragraph.\n' "$t" > "$WORK/intent.txt"
    run "$repo" create --title-file "$WORK/title.txt" --intent-file "$WORK/intent.txt"
  done
  R="$repo"
}

# run <repo> <args...>: runs epic.sh with the repo as cwd; sets OUT, ERR and RC.
run() {
  local repo="$1"; shift
  ( cd "$repo" && FLEET_BOARD_CONFIG="$repo/.fleet-board.yml" bash "$SCRIPTS/epic.sh" "$@" ) >"$WORK/out" 2>"$WORK/err"
  RC=$?
  OUT="$(cat "$WORK/out")"; ERR="$(cat "$WORK/err")"
}

# card <n> <state> <epic|null> <scope path, or ""> [<jq object with more fields>]
card() {
  jq -n --argjson n "$1" --arg s "$2" --argjson e "$3" --arg p "$4" --argjson x "${5:-"{}"}" '
    {number: $n, title: ("card " + ($n | tostring)), state: $s, epic: $e, blocked_by: [], pr_url: null,
     labels: [], acceptance: [], body: (if $p == "" then "" else "## Scope\n- `" + $p + "`\n" end)} + $x' \
    > "$R/.fleet-board/cards/$1.json"
}
rel() { jq -c "$1" <<<"$OUT" 2>/dev/null; }
# section <heading>: the lines of the report under "## <heading>", without blank lines
section() { awk -v h="## $1" '$0 == h { on = 1; next } /^## / { on = 0 } on && NF' <<<"$OUT"; }
touches() { # touches <name> <expected json>: relations 1, then its touches
  run "$R" relations 1
  eq "$1" "$RC $(rel .touches)" "0 $2"
}

# --- relations: touches --------------------------------------------------------
mkrepo touch
card 11 ready 1 src/a.js
card 21 ready 2 src/a.js
touches "two epics naming the same path touch" '[{"epic":2,"paths":["src/a.js"]}]'
run "$R" relations 2
eq "the touch is seen from the other side" "$(rel .touches)" '[{"epic":1,"paths":["src/a.js"]}]'
run "$R" relations 3
eq "an epic with no children has no relations" "$RC $OUT" '0 {"touches":[],"waits_on":[],"waited_on_by":[]}'

card 11 ready 1 src/
card 21 ready 2 src/deep/b.js
touches "a directory covers its descendants" '[{"epic":2,"paths":["src/deep/b.js"]}]'
card 11 ready 1 src/deep
card 21 ready 2 src/deeper/b.js
touches "a directory does not cover a path that only shares its prefix" '[]'

card 11 ready 1 src/a.js
card 21 ready 2 src/a.js '{"repo":"o/other"}'
touches "the same path in different repositories does not touch" '[]'
card 21 ready 2 src/a.js '{"repo":"O/R"}'
touches "a card naming board.repo touches a card with no repo" '[{"epic":2,"paths":["src/a.js"]}]'

card 11 ready 1 CHANGELOG.md
card 21 ready 2 CHANGELOG.md
touches "children that name only an ignored path do not touch" '[]'
card 11 ready 1 gen/x/y.js
card 21 ready 2 gen/x/y.js
touches "a scope_ignore glob is honoured" '[]'

card 11 ready 1 src/a.js
for s in done wont_do; do
  card 21 "$s" 2 src/a.js
  touches "a $s child is left out" '[]'
done
card 21 ready 2 ""
touches "a child that names no path touches nothing" '[]'
card 21 ready 2 src/a.js
card 22 blocked 2 src/a.js
card 31 in_progress 3 src/a.js
touches "each touching epic is listed once with each path once" \
  '[{"epic":2,"paths":["src/a.js"]},{"epic":3,"paths":["src/a.js"]}]'
run "$R" set-state 2 closed
touches "a closed epic is left out" '[{"epic":3,"paths":["src/a.js"]}]'
run "$R" relations 2
eq "a closed epic has no relations" "$RC $OUT" '0 {"touches":[],"waits_on":[],"waited_on_by":[]}'

# --- relations: a Scope of the whole repository ---------------------------------
mkrepo whole
card 11 ready 1 ./
card 21 ready 2 src/a.js
touches "a Scope of ./ alone is the whole repository" '[{"epic":2,"paths":["src/a.js"]}]'
run "$R" relations 2
eq "the whole repository is seen from the other side" "$(rel .touches)" '[{"epic":1,"paths":["src/a.js"]}]'
card 21 ready 2 ./
touches "two Scopes of the whole repository touch at ./" '[{"epic":2,"paths":["./"]}]'
card 21 ready 2 src/a.js '{"repo":"o/other"}'
touches "the whole repository does not touch another repository" '[]'
card 21 ready 2 ""
touches "the whole repository does not touch a child that names no path" '[]'
card 11 ready 1 "" '{"body":"## Scope\n- `./`\n- `src/b.js`\n"}'
card 21 ready 2 src/a.js
touches "./ beside a real path is dropped, as the scheduler drops it" '[]'

# --- relations: a corrupted card ------------------------------------------------
mkrepo corrupt
card 11 ready 1 src/a.js
card 21 ready 2 src/a.js
for x in '{"body":5}' '{"body":{"a":1}}' '{"body":["## Scope"]}' '{"blocked_by":"11"}' '{"repo":7}'; do
  card 22 blocked 2 "" "$x"
  touches "a card with $x does not hide the other cards' relations" '[{"epic":2,"paths":["src/a.js"]}]'
  run "$R" report 1
  eq "report still works beside a card with $x" "$RC $ERR" "0 "
done

# --- relations: many paths ------------------------------------------------------
# 10 epics with 600 paths each: comparing every pair of paths takes most of a minute, a lookup a second
mkrepo many
for i in 4 5 6 7 8 9 10; do run "$R" create --title-file "$WORK/title.txt"; done
for i in 1 2 3 4 5 6 7 8 9 10; do
  jq -n --argjson i "$i" '{number: (100 + $i), title: "many", state: "ready", epic: $i, blocked_by: [],
    body: ("## Scope\n- `src/shared.js`\n" + ([range(599) | "- `src/e\($i)/d\(. % 20)/f\(.).js`\n"] | add))}' \
    > "$R/.fleet-board/cards/$((100 + i)).json"
done
START=$SECONDS
run "$R" relations --all
TOOK=$((SECONDS - START))
eq "each of ten epics touches the nine others at the shared path" \
  "$RC $(jq -c '[.[] | .touches | length] | unique' <<<"$OUT") $(jq -c '[.[] | .touches[].paths] | unique' <<<"$OUT")" \
  '0 [9] [["src/shared.js"]]'
if [ "$TOOK" -lt 15 ]; then pass "relations over 6000 paths takes under 15s"
else fail "relations over 6000 paths takes under 15s" "took ${TOOK}s"; fi

# --- relations: waits_on, waited_on_by -----------------------------------------
mkrepo wait
card 11 ready 1 "" '{"blocked_by":[12,21,40]}'
card 12 ready 1 ""
card 21 ready 2 ""
card 40 ready null ""
run "$R" relations 1
eq "a card of another epic that is not done is waited on" "$(rel .waits_on)" '[{"epic":2,"child":11,"on":21}]'
eq "waiting is not touching" "$(rel .touches)" '[]'
run "$R" relations 2
eq "the other epic is waited on by the child" "$(rel .waited_on_by)" '[{"epic":1,"child":11,"on":21}]'
eq "the other epic waits on nothing" "$(rel .waits_on)" '[]'
run "$R" relations --all
eq "--all gives each open epic its relations" "$RC $(jq -c 'map_values(.waits_on | length)' <<<"$OUT")" '0 {"1":1,"2":0,"3":0}'
card 21 done 2 ""
run "$R" relations 1
eq "a done card is no longer waited on" "$(rel .waits_on)" '[]'
card 21 ready 2 ""
card 11 done 1 "" '{"blocked_by":[21]}'
run "$R" relations 1
eq "a done child waits on nothing" "$(rel .waits_on)" '[]'

run "$R" relations 9
eq "relations of an epic that does not exist exits 3" "$RC" "3"
run "$R" relations
eq "relations with no id is a usage error" "$RC" "2"
run "$R" relations x
eq "relations with a malformed id is a usage error" "$RC" "2"

# --- report --------------------------------------------------------------------
mkrepo report
card 11 done 1 "" '{"pr_url":"https://github.com/o/other/pull/30","repo":"o/other"}'
card 12 blocked 1 "" '{"title":"a | b","comments":[
  {"author":"x","body":"Waiting for a person: the old reason"},
  {"author":"x","body":"Waiting for a person: approve this rewrite?\n\nDetails"},
  {"author":"x","body":"It said \"Waiting for a person: quoted\""}]}'
card 13 ready 1 src/a.js '{"blocked_by":[11,12,21]}'
card 14 backlog 1 ""
card 15 blocked 1 ""
card 21 ready 2 src/a.js '{"blocked_by":[13]}'
printf '{"pr":30,"merge_commit":null,"built":"b","decisions":[],"departures":["Left out\\nthe cache","Used a file"],"intent":null}' > "$WORK/rec.json"
run "$R" record 1 11 "$WORK/rec.json"
eq "the fixture's child is recorded" "$RC $ERR" "0 "
run "$R" report 1
eq "report exits 0 and prints no warning" "$RC $ERR" "0 "
eq "report opens with the title" "$(sed -n 1p <<<"$OUT")" "# E1: Billing"
eq "report prints the effective state" "$(grep -c '^State: open$' <<<"$OUT")" "1"
eq "report prints the first paragraph of the intent, and only that" "$(section Intent)" "Ship Billing
to customers."
WANT="$(cd "$R" && FLEET_BOARD_CONFIG="$R/.fleet-board.yml" bash "$SCRIPTS/epic.sh" read 1 \
  | jq -r '.progress | "Progress: \(.done) done, \(.in_flight) in flight, \(.ready) ready, \(.blocked) blocked, \(.waiting) waiting, \(.dropped) dropped"')"
eq "the count line equals the epic's progress" "$(grep '^Progress: ' <<<"$OUT")" "$WANT"
eq "the count line counts the fixture" "$WANT" "Progress: 1 done, 0 in flight, 0 ready, 2 blocked, 2 waiting, 0 dropped"
eq "the cards table has a row for each child" "$(section Cards)" '| Card | Title | State | Pull request |
| --- | --- | --- | --- |
| C11 | card 11 | Done | [#30](https://github.com/o/other/pull/30) |
| C12 | a \| b | Blocked | none |
| C13 | card 13 | Ready | none |
| C14 | card 14 | Backlog | none |
| C15 | card 15 | Blocked | none |'
eq "a blocked child has its latest waiting line" "$(section Blocked)" "- C12 a | b: approve this rewrite?
- C15 card 15: no reason recorded"
eq "a waiting child lists the unfinished cards it waits on" "$(section Waiting)" "- C13 card 13: waits on C12, C21
- C14 card 14: waits on no card"
eq "departures are listed under their card" "$(section Departures)" "- C11 card 11
  - Left out the cache
  - Used a file"
eq "other epics come from relations" "$(section 'Other epics')" '- Touches E2 Search: `src/a.js`
- C13 waits on C21 of E2 Search
- C21 of E2 Search waits on C13'

printf 'board:\n  repo: "o/r"\n  states: { ready: "To do" }\n' > "$R/.fleet-board.yml"
run "$R" report 1
eq "a renamed column shows the board's name" "$(section Cards | grep -c '| C13 | card 13 | To do |')" "1"

run "$R" report 3
eq "report of an epic with no children exits 0" "$RC" "0"
for h in Cards Blocked Waiting Departures "Other epics"; do
  eq "report of an epic with no children: $h" "$(section "$h")" "None."
done
printf '' > "$WORK/empty.txt"
run "$R" set-intent 3 "$WORK/empty.txt"
run "$R" report 3
eq "an empty intent prints None." "$(section Intent)" "None."

run "$R" report 9
eq "report of an epic that does not exist exits 3" "$RC $ERR" "3 fleet-board: epic E9 does not exist"
run "$R" report
eq "report with no id is a usage error" "$RC" "2"

printf '\npassed: %s\nfailed: %s\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
