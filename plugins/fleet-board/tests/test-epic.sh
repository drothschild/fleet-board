#!/usr/bin/env bash
#
# Plain-bash tests for the epic record (epic.sh, adapters/local/epic-lib.sh).
#
# Usage: bash plugins/fleet-board/tests/test-epic.sh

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

# mkrepo <name>: a git repo with a config and an empty local store (no epics/ dir).
mkrepo() {
  local repo="$WORK/$1"
  git init -q -b main "$repo"
  git -C "$repo" -c user.email=t@t -c user.name=t commit -q --allow-empty -m one
  printf 'board:\n  repo: "o/r"\n' > "$repo/.fleet-board.yml"
  mkdir -p "$repo/.fleet-board/cards"
  printf '2\n' > "$repo/.fleet-board/next"
  printf '%s\n' "$repo"
}

# run <repo> <args...>: runs epic.sh with the repo as cwd; sets OUT, ERR and RC.
run() {
  local repo="$1"; shift
  ( cd "$repo" && FLEET_BOARD_CONFIG="$repo/.fleet-board.yml" bash "$SCRIPTS/epic.sh" "$@" ) >"$WORK/out" 2>"$WORK/err"
  RC=$?
  OUT="$(cat "$WORK/out")"; ERR="$(cat "$WORK/err")"
}

# card <repo> <n> <state> <epic|null> [blocked_by-json] [pr_url-json]: writes a card file.
card() {
  jq -n --argjson n "$2" --arg s "$3" --argjson e "$4" --argjson b "${5:-[]}" --argjson p "${6:-null}" \
    '{number: $n, title: ("card " + ($n | tostring)), state: $s, epic: $e, blocked_by: $b, pr_url: $p,
      labels: [], acceptance: [], body: "", created_at: "2020-01-01T00:00:00Z", updated_at: "2020-01-01T00:00:00Z"}' \
    > "$1/.fleet-board/cards/$2.json"
}
ej() { jq -c "$2" "$1/.fleet-board/epics/$3/epic.json"; }
title() { printf '%s' "${2:-An epic}" > "$WORK/title.txt"; printf '%s' "$WORK/title.txt"; }

# --- create ------------------------------------------------------------------
R="$(mkrepo r1)"
[ ! -e "$R/.fleet-board/epics" ] && pass "no epics dir before the first create" || fail "no epics dir before the first create" "exists"
run "$R" create --title-file "$(title)"
eq "create makes the store: rc" "$RC" "0"
eq "create makes the store: prints id" "$(jq -c . <<<"$OUT")" '{"id":1}'
eq "create makes the store: next" "$(tr -d '[:space:]' < "$R/.fleet-board/epics/next")" "2"
eq "create: state open" "$(ej "$R" .state 1)" '"open"'
eq "create: design_rev 0" "$(ej "$R" .design_rev 1)" "0"
eq "create: attention []" "$(ej "$R" .attention 1)" "[]"
eq "create: exported null" "$(ej "$R" .exported 1)" "null"
eq "create: title" "$(ej "$R" .title 1)" '"An epic"'
eq "create: id" "$(ej "$R" .id 1)" "1"
eq "create: repo null" "$(ej "$R" .repo 1)" "null"
eq "create: conversation null" "$(ej "$R" .conversation 1)" "null"
eq "create: intent string" "$(ej "$R" '.intent|type' 1)" '"string"'

printf 'the design\nsecond line\n' > "$WORK/design.md"
run "$R" create --title-file "$(title x Two)" --design-file "$WORK/design.md"
eq "second create prints 2" "$(jq -c . <<<"$OUT")" '{"id":2}'
eq "create with a design: design.md" "$(cat "$R/.fleet-board/epics/2/design.md")" "$(cat "$WORK/design.md")"
eq "create with a design: design_rev 1" "$(ej "$R" .design_rev 2)" "1"

: > "$WORK/empty.md"
run "$R" create --title-file "$(title)" --design-file "$WORK/empty.md"
eq "create with an empty design: no design.md" "$([ -e "$R/.fleet-board/epics/3/design.md" ] && echo yes || echo no)" "no"
eq "create with an empty design: design_rev 0" "$(ej "$R" .design_rev 3)" "0"

printf 'why we do it\n' > "$WORK/intent.md"
run "$R" create --title-file "$(title)" --intent-file "$WORK/intent.md" --repo o/r
eq "create with intent and repo: rc" "$RC" "0"
eq "create with intent: intent" "$(ej "$R" .intent 4)" "$(jq -Rs . < "$WORK/intent.md")"
eq "create with repo: repo" "$(ej "$R" .repo 4)" '"o/r"'

NEXT_BEFORE="$(cat "$R/.fleet-board/epics/next")"
run "$R" create --title-file "$(title)" --repo nobody/nothing
eq "create bad repo: exit 2" "$RC" "2"
eq "create bad repo: no folder" "$([ -e "$R/.fleet-board/epics/5" ] && echo yes || echo no)" "no"
eq "create bad repo: next unchanged" "$(cat "$R/.fleet-board/epics/next")" "$NEXT_BEFORE"

# --- read --------------------------------------------------------------------
run "$R" read 9
eq "read missing: exit 3" "$RC" "3"
eq "read missing: stderr" "$ERR" "fleet-board: epic E9 does not exist"
printf '"x"\n' > "$R/.fleet-board/epics/1/epic.json"
run "$R" read 1
eq "read malformed: exit 3" "$RC" "3"
printf '{"id": 7, "title": "x"}\n' > "$R/.fleet-board/epics/1/epic.json"
run "$R" read 1
eq "read wrong id: exit 3" "$RC" "3"

# --- children and progress ---------------------------------------------------
R="$(mkrepo r2)"
run "$R" create --title-file "$(title)"; run "$R" create --title-file "$(title)"
card "$R" 4 backlog 1; card "$R" 7 backlog 1; card "$R" 5 backlog 2
run "$R" read 1
eq "read children: numbers" "$(jq -c '[.children[].number]' <<<"$OUT")" "[4,7]"
eq "read children: shape" "$(jq -c '.children[0] | keys' <<<"$OUT")" '["blocked_by","number","pr_url","progress","repo","state","title"]'
eq "progress backlog" "$(jq -r '.children[0].progress' <<<"$OUT")" "waiting"
eq "read: design empty" "$(jq -c .design <<<"$OUT")" '""'
eq "read: log empty" "$(jq -c .log <<<"$OUT")" "[]"

R="$(mkrepo r3)"
run "$R" create --title-file "$(title)"
card "$R" 4 in_review null; card "$R" 5 ready 1 '[4]'
run "$R" read 1
eq "progress ready, dep unmet" "$(jq -r '.children[0].progress' <<<"$OUT")" "waiting"
card "$R" 4 done null
run "$R" read 1
eq "progress ready, dep met" "$(jq -r '.children[0].progress' <<<"$OUT")" "ready"

R="$(mkrepo r4)"
run "$R" create --title-file "$(title)"
card "$R" 1 in_progress 1; card "$R" 2 in_review 1; card "$R" 3 merging 1; card "$R" 4 human_qa 1
card "$R" 5 review_documentation 1; card "$R" 6 blocked 1; card "$R" 7 wont_do 1; card "$R" 8 done 1
run "$R" read 1
eq "progress in flight" "$(jq -c '[.children[0:5][].progress] | unique' <<<"$OUT")" '["in_flight"]'
eq "progress blocked" "$(jq -r '.children[5].progress' <<<"$OUT")" "blocked"
eq "progress dropped" "$(jq -r '.children[6].progress' <<<"$OUT")" "dropped"
eq "progress done" "$(jq -r '.children[7].progress' <<<"$OUT")" "done"
eq "progress counts" "$(jq -c '.progress' <<<"$OUT")" '{"waiting":0,"ready":0,"in_flight":5,"blocked":1,"done":1,"dropped":1}'
eq "progress counts sum to children" "$(jq '(.children | length) as $c | [.progress[]] | add == $c' <<<"$OUT")" "true"

# --- effective_state ---------------------------------------------------------
R="$(mkrepo r5)"
run "$R" create --title-file "$(title)"
run "$R" read 1
eq "effective open, no children" "$(jq -r .effective_state <<<"$OUT")" "open"
card "$R" 4 done 1; card "$R" 5 wont_do 1
run "$R" read 1
eq "effective complete" "$(jq -r .effective_state <<<"$OUT")" "complete"
card "$R" 4 done 1 '[]' '"https://example.com/o/r/pull/9"'
run "$R" read 1
eq "effective not complete: no log line" "$(jq -r .effective_state <<<"$OUT")" "open"
printf '{"card": 4, "pr_url": "x"}\n' > "$R/.fleet-board/epics/1/log.jsonl"
run "$R" read 1
eq "effective complete with log" "$(jq -r .effective_state <<<"$OUT")" "complete"
eq "read: log lines" "$(jq -c '[.log[].card]' <<<"$OUT")" "[4]"
card "$R" 6 in_progress 1
run "$R" read 1
eq "effective open with a live child" "$(jq -r .effective_state <<<"$OUT")" "open"

run "$R" list
eq "list: open epic present" "$(jq -c '[.[].id]' <<<"$OUT")" "[1]"
run "$R" set-state 1 closed
eq "set-state closed: rc" "$RC" "0"
run "$R" read 1
eq "closed wins" "$(jq -r .effective_state <<<"$OUT")" "closed"
run "$R" list
eq "list omits closed" "$OUT" "[]"
run "$R" list --all
eq "list --all has it" "$(jq -c '[.[] | [.id, .effective_state]]' <<<"$OUT")" '[[1,"closed"]]'
eq "list shape" "$(jq -c '.[0] | keys' <<<"$OUT")" '["attention","effective_state","id","progress","title"]'
run "$R" set-state 1 open
eq "set-state reopen" "$(ej "$R" .state 1)" '"open"'

# --- set-intent, clear-attention ---------------------------------------------
R="$(mkrepo r6)"
printf 'D\n' > "$WORK/d.md"
run "$R" create --title-file "$(title)" --design-file "$WORK/d.md"
OLD_UPD="$(ej "$R" .updated_at 1)"
sleep 1
printf 'new intent\n' > "$WORK/i.md"
run "$R" set-intent 1 "$WORK/i.md"
eq "set-intent: rc" "$RC" "0"
eq "set-intent: intent" "$(ej "$R" .intent 1)" "$(jq -Rs . < "$WORK/i.md")"
[ "$(ej "$R" .updated_at 1)" != "$OLD_UPD" ] && pass "set-intent: updated_at changes" || fail "set-intent: updated_at changes" "unchanged $OLD_UPD"
eq "set-intent: design untouched" "$(cat "$R/.fleet-board/epics/1/design.md")" "D"
run "$R" set-intent 9 "$WORK/i.md"
eq "set-intent missing epic: exit 3" "$RC" "3"

jq '.attention = [{reason: "a", card: 4, at: "2020-01-01T00:00:00Z"}, {reason: "b", card: null, at: "2020-01-02T00:00:00Z"}]' \
  "$R/.fleet-board/epics/1/epic.json" > "$WORK/e.json" && mv "$WORK/e.json" "$R/.fleet-board/epics/1/epic.json"
run "$R" list
eq "list: attention count" "$(jq -c '.[0].attention' <<<"$OUT")" "2"
run "$R" clear-attention 1 0
eq "clear-attention: rc" "$RC" "0"
eq "clear-attention: second left" "$(ej "$R" '[.attention[].reason]' 1)" '["b"]'
run "$R" clear-attention 1 5
eq "clear-attention out of range: exit 1" "$RC" "1"
run "$R" clear-attention 1 x
eq "clear-attention bad index: exit 2" "$RC" "2"

# --- unparsable card file ----------------------------------------------------
R="$(mkrepo r7)"
run "$R" create --title-file "$(title)"
printf '{not json' > "$R/.fleet-board/cards/9.json"
run "$R" read 1
eq "read with an unparsable card: exit 1" "$RC" "1"
run "$R" list
eq "list with an unparsable card: exit 1" "$RC" "1"
eq "list with an unparsable card: no output" "$OUT" ""

# --- review round 1 ----------------------------------------------------------
R="$(mkrepo r9)"
run "$R" create --title-file "$(title)"
run "$R" read 1
eq "read a new epic: rc" "$RC" "0"
eq "read a new epic: stderr empty" "$ERR" ""
run "$R" list
eq "list a new epic: stderr empty" "$ERR" ""

# a file holding several JSON values, or the wrong shape, is read as absent
run "$R" create --title-file "$(title)"
E2="$R/.fleet-board/epics/2/epic.json"
GOOD="$(cat "$E2")"
printf '"junk"\n%s\n' "$GOOD" > "$E2"
run "$R" read 2
eq "read two values: exit 3" "$RC" "3"
run "$R" list
eq "list skips two values: rc" "$RC" "0"
eq "list skips two values: ids" "$(jq -c 'map(.id)' <<<"$OUT")" "[1]"
printf '%s\n%s\n' "$GOOD" "$GOOD" > "$E2"
run "$R" set-intent 2 "$WORK/title.txt"
eq "set-intent on two objects: exit 3" "$RC" "3"
for bad in '.state = "bogus"' '.attention = 7' '.id = "2"' '.design_rev = "x"'; do
  jq -c "$bad" <<<"$GOOD" > "$E2"
  run "$R" read 2
  eq "read bad shape ($bad): exit 3" "$RC" "3"
done
printf '%s\n' "$GOOD" > "$E2"

# fl_write_epic refuses content that is not one object of the epic's shape
wr() {
  ( cd "$R" && FLEET_BOARD_CONFIG="$R/.fleet-board.yml" bash -c '
      . "$1/board-lib.sh"; fb_load_config; . "$1/adapters/local/local-lib.sh"; . "$1/adapters/local/epic-lib.sh"
      fl_write_epic 2 "$2"' _ "$SCRIPTS" "$1" ) >/dev/null 2>&1
}
printf '%s\n%s\n' "$GOOD" "$GOOD" > "$WORK/two.json"
wr "$WORK/two.json"; eq "fl_write_epic two objects: refused" "$?" "1"
eq "fl_write_epic two objects: stored unchanged" "$(jq -c . "$E2")" "$(jq -c . <<<"$GOOD")"
jq -c '.state = "bogus"' <<<"$GOOD" > "$WORK/bad.json"
wr "$WORK/bad.json"; eq "fl_write_epic bad state: refused" "$?" "1"
jq -c '.title = "new"' <<<"$GOOD" > "$WORK/ok.json"
wr "$WORK/ok.json"; eq "fl_write_epic good: written" "$(ej "$R" .title 2)" '"new"'

# a large design and log are read
awk 'BEGIN { for (i = 0; i < 30000; i++) print "a line of the design, long enough " i }' > "$WORK/big.md"
run "$R" create --title-file "$(title)" --design-file "$WORK/big.md"
awk 'BEGIN { for (i = 0; i < 5000; i++) printf "{\"card\": %d, \"built\": \"a long line of what the card built\"}\n", i }' \
  > "$R/.fleet-board/epics/3/log.jsonl"
run "$R" read 3
eq "read a large design: rc" "$RC" "0"
eq "read a large design: design" "$(jq -j .design <<<"$OUT" | cmp -s - "$WORK/big.md" && echo same)" "same"
eq "read a large log: entries" "$(jq '.log | length' <<<"$OUT")" "5000"
run "$R" list
eq "list with a large design: rc" "$RC" "0"

# a ready card waits while its blocker is in any state but done
R="$(mkrepo r10)"
run "$R" create --title-file "$(title)"
for s in backlog ready blocked in_progress wont_do; do
  card "$R" 4 "$s" null; card "$R" 5 ready 1 '[4]'
  run "$R" read 1
  eq "progress ready, blocker $s" "$(jq -r '.children[0].progress' <<<"$OUT")" "waiting"
done

# a blocked child keeps the epic from complete; list shows a complete epic
rm -f "$R/.fleet-board/cards/"*.json
card "$R" 5 done 1; card "$R" 6 blocked 1
run "$R" read 1
eq "blocked child: not complete" "$(jq -r .effective_state <<<"$OUT")" "open"
card "$R" 6 wont_do 1
run "$R" list
eq "list shows a complete epic" "$(jq -c 'map([.id, .effective_state])' <<<"$OUT")" '[[1,"complete"]]'

# concurrent creates take distinct ids
R="$(mkrepo r11)"
for i in 1 2 3 4 5 6; do
  ( cd "$R" && FLEET_BOARD_CONFIG="$R/.fleet-board.yml" bash "$SCRIPTS/epic.sh" create --title-file "$(title)" ) \
    > "$WORK/c$i" 2>/dev/null &
done
wait
eq "concurrent creates: distinct ids" "$(cat "$WORK"/c[1-6] | jq -s -c 'map(.id) | sort')" "[1,2,3,4,5,6]"
eq "concurrent creates: next" "$(tr -d '[:space:]' < "$R/.fleet-board/epics/next")" "7"

# a title's trailing newlines are dropped
printf 'Titled\n\n' > "$WORK/nl.txt"
run "$R" create --title-file "$WORK/nl.txt"
eq "create: trailing newlines dropped" "$(ej "$R" .title 7)" '"Titled"'


# --- record ------------------------------------------------------------------
# rec_file <name> <json>: writes a record file and prints its path
rec_file() { printf '%s' "$2" > "$WORK/$1"; printf '%s' "$WORK/$1"; }
first() {
  rec_file first.json "{\"pr\": 41, \"merge_commit\": \"$(printf 'a%.0s' $(seq 40))\", \"built\": \"the record\", \"decisions\": [\"d1\"], \"departures\": [\"p1\"], \"intent\": ${1:-null}}"
}
logn() { if [ -f "$1/.fleet-board/epics/$2/log.jsonl" ]; then grep -c . "$1/.fleet-board/epics/$2/log.jsonl"; else echo 0; fi; }
lastlog() { tail -n 1 "$1/.fleet-board/epics/$2/log.jsonl" | jq -c "$3"; }

R="$(mkrepo rec)"
run "$R" create --title-file "$(title)"
card "$R" 7 done 1 '[]' '"https://github.com/o/r/pull/41"'
card "$R" 5 done 2 '[]' '"https://github.com/o/r/pull/40"'
run "$R" record 1 7 "$(first)"
eq "record appends: rc" "$RC" "0"
eq "record appends: one line" "$(logn "$R" 1)" "1"
eq "record appends: fields" "$(lastlog "$R" 1 '{card, pr, merge_commit: (.merge_commit | length), built, decisions, departures, design_rev}')" \
  '{"card":7,"pr":41,"merge_commit":40,"built":"the record","decisions":["d1"],"departures":["p1"],"design_rev":0}'
eq "record appends: at is a timestamp" "$(lastlog "$R" 1 '.at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T")')" "true"
eq "record, intent null: attention unchanged" "$(ej "$R" .attention 1)" "[]"

run "$R" record 1 7 "$(first)"
eq "record twice: rc" "$RC" "1"
eq "record twice: message" "$ERR" "fleet-board: card C7 is already recorded in E1"
eq "record twice: still one line" "$(logn "$R" 1)" "1"

run "$R" create --title-file "$(title)"
run "$R" record 1 5 "$(first)"
eq "record, wrong epic: rc" "$RC" "1"
eq "record, wrong epic: no log" "$(logn "$R" 1)" "1"
run "$R" record 9 5 "$(first)"
eq "record, missing epic: rc 3" "$RC" "3"

# designs
R="$(mkrepo recd)"
printf 'design one\n' > "$WORK/d1.md"; printf 'design two\n' > "$WORK/d2.md"; printf 'design three\n' > "$WORK/d3.md"
run "$R" create --title-file "$(title)" --design-file "$WORK/d1.md"
run "$R" create --title-file "$(title)"
for n in 7 8 9 10 11 12 13; do card "$R" "$n" done 1 '[]' "\"https://github.com/o/r/pull/$n\""; done
card "$R" 20 done 2 '[]' '"https://github.com/o/r/pull/20"'
E1="$R/.fleet-board/epics/1"
run "$R" record 1 7 "$(first)" --design-file "$WORK/d2.md"
eq "record with a design: rc" "$RC" "0"
eq "record with a design: revisions/1.md holds the old text" "$(cat "$E1/revisions/1.md")" "design one"
eq "record with a design: design.md is new" "$(cat "$E1/design.md")" "design two"
eq "record with a design: design_rev 2" "$(ej "$R" .design_rev 1)" "2"
eq "record with a design: log line design_rev 2" "$(lastlog "$R" 1 .design_rev)" "2"

run "$R" record 2 20 "$(first)" --design-file "$WORK/d2.md"
eq "record, first design: rc" "$RC" "0"
eq "record, first design: no revisions/0.md" "$([ -e "$R/.fleet-board/epics/2/revisions/0.md" ] && echo yes || echo no)" "no"
eq "record, first design: design_rev 1" "$(ej "$R" .design_rev 2)" "1"

: > "$WORK/empty.md"
run "$R" record 1 8 "$(first)" --design-file "$WORK/empty.md"
eq "record, empty design file: rc" "$RC" "1"
eq "record, empty design file: no log line" "$(logn "$R" 1)" "1"
eq "record, empty design file: design.md unchanged" "$(cat "$E1/design.md")" "design two"
eq "record, empty design file: design_rev unchanged" "$(ej "$R" .design_rev 1)" "2"
run "$R" record 1 8 "$(first)" --design-file /nonexistent
eq "record, missing design: rc" "$RC" "1"
eq "record, missing design: no log line" "$(logn "$R" 1)" "1"

run "$R" record 1 8 "$(first)" --design-file "$WORK/d3.md" --expect-rev 1
eq "record, stale rev: rc 4" "$RC" "4"
eq "record, stale rev: message" "$ERR" "fleet-board: E1 is at design revision 2, not 1"
eq "record, stale rev: no log line" "$(logn "$R" 1)" "1"
eq "record, stale rev: design unchanged" "$(cat "$E1/design.md")" "design two"
run "$R" record 1 8 "$(first)" --expect-rev 2
eq "record, matching rev: rc" "$RC" "0"
eq "record, matching rev: design_rev kept" "$(lastlog "$R" 1 .design_rev)" "2"

run "$R" record 1 9 "$(first '"x"')"
eq "record, intent paragraph: rc" "$RC" "0"
eq "record, intent paragraph: attention" "$(ej "$R" '.attention | map({reason, card})' 1)" '[{"reason":"contradicts the intent: x","card":9}]'
eq "record, intent paragraph: attention at" "$(ej "$R" '.attention[0].at | type' 1)" '"string"'

run "$R" record 1 10 "$(rec_file un.json '{"unrecorded": true, "pr": 10}')"
eq "record unrecorded: rc" "$RC" "0"
eq "record unrecorded: log line" "$(lastlog "$R" 1 '{card, pr, unrecorded}')" '{"card":10,"pr":10,"unrecorded":true}'
eq "record unrecorded: attention" "$(ej "$R" '.attention[-1] | {reason, card}' 1)" '{"reason":"not recorded: the record session failed 3 times","card":10}'

A_BEFORE="$(ej "$R" .attention 1)"
run "$R" record 1 11 "$(rec_file sk.json '{"skipped": "pull request was closed without merging", "pr": 11}')"
eq "record skipped: rc" "$RC" "0"
eq "record skipped: log line" "$(lastlog "$R" 1 '{card, pr, skipped}')" '{"card":11,"pr":11,"skipped":"pull request was closed without merging"}'
eq "record skipped: attention unchanged" "$(ej "$R" .attention 1)" "$A_BEFORE"

N_BEFORE="$(logn "$R" 1)"
for bad in '{"x":1}' '[]' 'not json' '{"unrecorded": false, "pr": 1}' '{"skipped": "", "pr": 1}' \
           '{"pr": 1, "merge_commit": null, "built": "b", "decisions": [1], "departures": [], "intent": null}' \
           '{"pr": 1, "merge_commit": "abc", "built": "b", "decisions": [], "departures": [], "intent": null}' \
           '{"pr": "1", "merge_commit": null, "built": "b", "decisions": [], "departures": [], "intent": null}' \
           '{"pr": 1, "merge_commit": null, "built": "b", "decisions": [], "departures": [], "intent": null} {"pr": 2}'; do
  run "$R" record 1 12 "$(rec_file bad.json "$bad")"
  eq "record, bad file $bad: rc 2" "$RC" "2"
done
eq "record, bad files: nothing written" "$(logn "$R" 1)" "$N_BEFORE"
run "$R" record 1 12 "$(rec_file un2.json '{"unrecorded": true, "pr": 12}')" --design-file "$WORK/d3.md"
eq "record, a design with the unrecorded shape: rc 2" "$RC" "2"

# --- approve-design ----------------------------------------------------------
N_BEFORE="$(logn "$R" 1)"
run "$R" approve-design 1 "$WORK/d3.md"
eq "approve-design: rc" "$RC" "0"
eq "approve-design: revisions/2.md" "$(cat "$E1/revisions/2.md")" "design two"
eq "approve-design: design.md" "$(cat "$E1/design.md")" "design three"
eq "approve-design: design_rev 3" "$(ej "$R" .design_rev 1)" "3"
eq "approve-design: log untouched" "$(logn "$R" 1)" "$N_BEFORE"
run "$R" approve-design 1 "$WORK/empty.md"
eq "approve-design, empty file: rc" "$RC" "1"
eq "approve-design, empty file: design_rev unchanged" "$(ej "$R" .design_rev 1)" "3"
run "$R" approve-design 9 "$WORK/d3.md"
eq "approve-design, missing epic: rc 3" "$RC" "3"

# --- fail --------------------------------------------------------------------
run "$R" fail 1 13
eq "fail counts: first" "$OUT" "1"
run "$R" fail 1 13
eq "fail counts: second" "$OUT" "2"
run "$R" record 1 13 "$(first)"
eq "fail counts: record clears the count" "$(jq -c 'has("13")' "$E1/failures.json")" "false"
run "$R" fail 9 13
eq "fail, missing epic: rc 3" "$RC" "3"

# --- pending -----------------------------------------------------------------
R="$(mkrepo pend)"
run "$R" pending
eq "pending, no epics dir: rc" "$RC" "0"
eq "pending, no epics dir: []" "$OUT" "[]"
run "$R" create --title-file "$(title)"
card "$R" 7 done 1 '[]' '"https://github.com/o/r/pull/7"'
card "$R" 3 done 1 '[]' '"https://github.com/o/r/pull/3"'
card "$R" 4 done 1 '[]' 'null'
card "$R" 5 in_review 1 '[]' '"https://github.com/o/r/pull/5"'
card "$R" 6 done null '[]' '"https://github.com/o/r/pull/6"'
run "$R" pending
eq "pending lists: rc" "$RC" "0"
eq "pending lists: by card number" "$(jq -c . <<<"$OUT")" \
  '[{"epic":1,"card":3,"pr_url":"https://github.com/o/r/pull/3","failures":0},{"epic":1,"card":7,"pr_url":"https://github.com/o/r/pull/7","failures":0}]'
run "$R" record 1 3 "$(first)"
run "$R" pending
eq "pending, recorded: gone" "$(jq -c 'map(.card)' <<<"$OUT")" "[7]"
run "$R" fail 1 7; run "$R" fail 1 7
run "$R" pending
eq "pending carries failures" "$(jq -c 'map(.failures)' <<<"$OUT")" "[2]"
card "$R" 8 done 9 '[]' '"https://github.com/o/r/pull/8"'
run "$R" pending
eq "pending, missing epic: rc" "$RC" "0"
eq "pending, missing epic: not listed" "$(jq -c 'map(.card)' <<<"$OUT")" "[7]"
eq "pending, missing epic: warning" "$ERR" "fleet-board: warning: card C8 names epic E9, which cannot be read"
printf 'not json' > "$R/.fleet-board/epics/1/epic.json"
run "$R" pending
eq "pending, malformed epic: not listed" "$OUT" "[]"
eq "pending, malformed epic: a warning per card of E1 and E9" "$(printf '%s\n' "$ERR" | grep -o 'card C[0-9]* names epic E[0-9]*' | tr '\n' ' ')" \
  "card C3 names epic E1 card C7 names epic E1 card C8 names epic E9 "
if [ "$(id -u)" != 0 ]; then
  chmod 000 "$R/.fleet-board/epics"
  run "$R" pending
  chmod 755 "$R/.fleet-board/epics"
  eq "pending, epics unreadable: rc 1" "$RC" "1"
  eq "pending, epics unreadable: nothing on stdout" "$OUT" ""
fi


# --- review round 1 ----------------------------------------------------------
R="$(mkrepo r1rev)"
printf 'design one\n' > "$WORK/d1.md"; printf 'design two\n' > "$WORK/d2.md"; : > "$WORK/empty.md"
run "$R" create --title-file "$(title)" --design-file "$WORK/d1.md"
for n in 7 8 9 10; do card "$R" "$n" done 1 '[]' "\"https://github.com/o/r/pull/$n\""; done
E1="$R/.fleet-board/epics/1"
run "$R" record 1 7 "$(first)" --design-file "$WORK/empty.md"
eq "refused record (empty design): no revisions dir" "$([ -e "$E1/revisions" ] && echo yes || echo no)" "no"
run "$R" record 1 7 "$(first)" --design-file "$WORK/d2.md" --expect-rev 5
eq "refused record (stale rev): no revisions dir" "$([ -e "$E1/revisions" ] && echo yes || echo no)" "no"
run "$R" record 1 7 "$(first)" --expect-rev 01
eq "record, --expect-rev 01 matches rev 1: rc" "$RC" "0"
for bad in '{"pr": 1, "merge_commit": null, "built": "b", "decisions": [], "departures": [], "intent": 5}' \
           '{"pr": 0, "merge_commit": null, "built": "b", "decisions": [], "departures": [], "intent": null}' \
           '{"pr": 1.5, "merge_commit": null, "built": "b", "decisions": [], "departures": [], "intent": null}'; do
  run "$R" record 1 8 "$(rec_file bad.json "$bad")"
  eq "record, bad file $bad: rc 2" "$RC" "2"
done
# a log without a trailing newline still gets one line per record
printf '%s' "$(tail -n 1 "$E1/log.jsonl")" > "$E1/log.tmp" && mv "$E1/log.tmp" "$E1/log.jsonl"
run "$R" record 1 8 "$(first)"
eq "record after a log without a final newline: two valid lines" "$(jq -c .card "$E1/log.jsonl" 2>/dev/null | tr '\n' ' ')" "7 8 "
# a failures.json count that is not a number restarts at 1
printf '{"9": "x"}\n' > "$E1/failures.json"
run "$R" fail 1 9
eq "fail, a non-number count: 1" "$OUT" "1"
# a card whose epic is the string "1" is not a child
jq '.epic = "1"' "$R/.fleet-board/cards/10.json" > "$WORK/c10" && mv "$WORK/c10" "$R/.fleet-board/cards/10.json"
run "$R" record 1 10 "$(first)"
eq "record, epic held as a string: rc 1" "$RC" "1"
# an epic written 1.0 is epic 1
card "$R" 11 done 1 '[]' '"https://github.com/o/r/pull/11"'
jq '.epic = 1.0' "$R/.fleet-board/cards/11.json" > "$WORK/c11" && mv "$WORK/c11" "$R/.fleet-board/cards/11.json"
printf '{"epic": 1.0}' > /dev/null
run "$R" pending
eq "pending, epic 1.0 is E1 with no warning" "$ERR" ""
eq "pending, numeric order (9 before 11)" "$(jq -c 'map(.card)' <<<"$OUT")" "[9,11]"
# one malformed card file does not stop pending
printf 'garbage' > "$R/.fleet-board/cards/99.json"
run "$R" pending
eq "pending, a malformed card: rc 0" "$RC" "0"
eq "pending, a malformed card: others listed" "$(jq -c 'map(.card)' <<<"$OUT")" "[9,11]"
eq "pending, a malformed card: warning" "$(printf '%s\n' "$ERR" | grep -c '99.json')" "1"

# --- usage -------------------------------------------------------------------
run "$R"
eq "usage: no verb" "$RC" "2"
run "$R" frobnicate
eq "usage: unknown verb" "$RC" "2"
run "$R" read
eq "usage: read with no id" "$RC" "2"
run "$R" set-state 1 nonsense
eq "usage: set-state nonsense" "$RC" "2"
run "$R" create
eq "usage: create with no title" "$RC" "2"

printf '\npassed: %s\nfailed: %s\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
