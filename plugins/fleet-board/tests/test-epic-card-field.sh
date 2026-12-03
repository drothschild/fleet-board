#!/usr/bin/env bash
#
# Plain-bash tests for the card's epic field: board-create.sh --epic,
# adapters/local/edit.sh --epic, board-read.sh / board-list.sh, import-plan.sh.
#
# Usage: bash plugins/fleet-board/tests/test-epic-card-field.sh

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

# a gh that answers nothing, so no test reaches the network
mkdir -p "$WORK/stubs"
printf '#!/usr/bin/env bash\nexit 0\n' > "$WORK/stubs/gh"; chmod +x "$WORK/stubs/gh"

# mkrepo <name>: a git repo with a config and an empty local store.
mkrepo() {
  local repo="$WORK/$1"
  git init -q -b main "$repo"
  git -C "$repo" -c user.email=t@t -c user.name=t commit -q --allow-empty -m one
  printf 'board:\n  repo: "o/r"\n' > "$repo/.fleet-board.yml"
  mkdir -p "$repo/.fleet-board/cards"
  printf '1\n' > "$repo/.fleet-board/next"
  printf '%s\n' "$repo"
}

# run <repo> <script> <args...>: runs a script under scripts/ with the repo as cwd; sets OUT, ERR, RC.
run() {
  local repo="$1" s="$2"; shift 2
  ( cd "$repo" && FLEET_BOARD_CONFIG="$repo/.fleet-board.yml" PATH="$WORK/stubs:$PATH" bash "$SCRIPTS/$s" "$@" ) \
    >"$WORK/out" 2>"$WORK/err" </dev/null
  RC=$?
  OUT="$(cat "$WORK/out")"; ERR="$(cat "$WORK/err")"
}
# run_in <repo> <stdin-text> <script> <args...>: as run, with stdin.
run_in() {
  local repo="$1" in="$2" s="$3"; shift 3
  ( cd "$repo" && printf '%s\n' "$in" | FLEET_BOARD_CONFIG="$repo/.fleet-board.yml" PATH="$WORK/stubs:$PATH" bash "$SCRIPTS/$s" "$@" ) \
    >"$WORK/out" 2>"$WORK/err"
  RC=$?
  OUT="$(cat "$WORK/out")"; ERR="$(cat "$WORK/err")"
}
cf() { jq -c "$2" "$1/.fleet-board/cards/$3.json"; }
next_of() { tr -d '[:space:]' < "$1/.fleet-board/next"; }

printf '## Why\nA card.\n\n## Scope\n- `src/a.js`\n' > "$WORK/body.md"
printf 'An epic' > "$WORK/title.txt"

R="$(mkrepo r1)"
run "$R" epic.sh create --title-file "$WORK/title.txt"
eq "setup: epic 1 exists" "$RC" "0"

# --- create ------------------------------------------------------------------
run "$R" board-create.sh "With epic" "$WORK/body.md" --epic 1
eq "create with an epic: rc" "$RC" "0"
eq "create with an epic: stderr empty" "$ERR" ""
eq "create with an epic: card file" "$(cf "$R" .epic 1)" "1"
run "$R" board-read.sh 1
eq "create with an epic: read" "$(jq -c .epic <<<"$OUT")" "1"
eq "read: stderr empty" "$ERR" ""

run "$R" board-create.sh "Without" "$WORK/body.md"
eq "create without: rc" "$RC" "0"
eq "create without: no epic key" "$(cf "$R" 'has("epic")' 2)" "false"
run "$R" board-read.sh 2
eq "create without: read null" "$(jq -c 'has("epic") and .epic == null' <<<"$OUT")" "true"

N0="$(next_of "$R")"
run "$R" board-create.sh "Unknown" "$WORK/body.md" --epic 9
eq "create, unknown epic: exit 2" "$RC" "2"
case "$ERR" in *"epic E9 does not exist"*) pass "create, unknown epic: message" ;; *) fail "create, unknown epic: message" "$ERR" ;; esac
[ ! -e "$R/.fleet-board/cards/$N0.json" ] && pass "create, unknown epic: no card file" || fail "create, unknown epic: no card file" "made"
eq "create, unknown epic: next unchanged" "$(next_of "$R")" "$N0"

for bad in abc 0 -1 1.5 ""; do
  run "$R" board-create.sh "Bad" "$WORK/body.md" --epic "$bad"
  eq "create, bad value '$bad': exit 2" "$RC" "2"
  case "$ERR" in *"epic must be a positive integer, got: $bad"*) pass "create, bad value '$bad': message" ;; *) fail "create, bad value '$bad': message" "$ERR" ;; esac
done
eq "create, bad values: next unchanged" "$(next_of "$R")" "$N0"

# an epic folder whose epic.json does not have the epic shape is no epic
mkdir -p "$R/.fleet-board/epics/2"; printf '{"id":2}\n' > "$R/.fleet-board/epics/2/epic.json"
N0="$(next_of "$R")"
run "$R" board-create.sh "Malformed" "$WORK/body.md" --epic 2
eq "create, malformed epic folder: exit 2" "$RC" "2"
case "$ERR" in *"epic E2 does not exist"*) pass "create, malformed epic folder: message" ;; *) fail "create, malformed epic folder: message" "$ERR" ;; esac
eq "create, malformed epic folder: next unchanged" "$(next_of "$R")" "$N0"
run "$R" adapters/local/edit.sh 2 --epic 2
eq "edit, malformed epic folder: exit 2" "$RC" "2"
case "$ERR" in *"epic E2 does not exist"*) pass "edit, malformed epic folder: message" ;; *) fail "edit, malformed epic folder: message" "$ERR" ;; esac
run "$R" board-create.sh "Leading zero" "$WORK/body.md" --epic 01
case "$ERR" in *"epic must be a positive integer, got: 01"*) pass "create, leading zero: message" ;; *) fail "create, leading zero: message" "$ERR" ;; esac

# --- edit --------------------------------------------------------------------
run "$R" adapters/local/edit.sh 2 --epic 1
eq "edit sets it: rc" "$RC" "0"
eq "edit sets it: stderr empty" "$ERR" ""
eq "edit sets it" "$(cf "$R" .epic 2)" "1"
run "$R" adapters/local/edit.sh 2 --epic ""
eq "edit clears it: rc" "$RC" "0"
eq "edit clears it: no epic key" "$(cf "$R" 'has("epic")' 2)" "false"
run "$R" adapters/local/edit.sh 2 --epic 9
eq "edit, unknown epic: exit 2" "$RC" "2"
case "$ERR" in *"epic E9 does not exist"*) pass "edit, unknown epic: message" ;; *) fail "edit, unknown epic: message" "$ERR" ;; esac
run "$R" adapters/local/edit.sh 2 --epic abc
eq "edit, bad value: exit 2" "$RC" "2"
case "$ERR" in *"epic must be a positive integer, got: abc"*) pass "edit, bad value: message" ;; *) fail "edit, bad value: message" "$ERR" ;; esac
eq "edit, bad value: card unchanged" "$(cf "$R" 'has("epic")' 2)" "false"

STAMP='{"sha":"0123456789abcdef0123456789abcdef01234567","at":"2020-01-01T00:00:00Z","by":"create"}'
jq --argjson p "$STAMP" '.premise = $p' "$R/.fleet-board/cards/2.json" > "$WORK/c.json" && mv "$WORK/c.json" "$R/.fleet-board/cards/2.json"
run "$R" adapters/local/edit.sh 2 --epic 1
eq "edit does not stamp: set" "$(cf "$R" .premise 2)" "$(jq -c . <<<"$STAMP")"
run "$R" adapters/local/edit.sh 2 --epic ""
eq "edit does not stamp: clear" "$(cf "$R" .premise 2)" "$(jq -c . <<<"$STAMP")"
run "$R" adapters/local/edit.sh 2 --epic 1

# --- read and list -----------------------------------------------------------
for v in '"x"' '0' '-3' '1.5' 'true' '[1]'; do
  jq --argjson v "$v" '.epic = $v' "$R/.fleet-board/cards/1.json" > "$WORK/c.json" && cp "$WORK/c.json" "$WORK/m.json"
  cp "$R/.fleet-board/cards/1.json" "$WORK/keep.json"; cp "$WORK/m.json" "$R/.fleet-board/cards/1.json"
  run "$R" board-read.sh 1
  eq "malformed stored value $v: read null" "$(jq -c 'has("epic") and .epic == null' <<<"$OUT")" "true"
  run "$R" board-list.sh backlog
  eq "malformed stored value $v: list null" "$(jq -c '.[] | select(.number == 1) | has("epic") and .epic == null' <<<"$OUT")" "true"
  cp "$WORK/keep.json" "$R/.fleet-board/cards/1.json"
done

jq '.epic = 1.0' "$R/.fleet-board/cards/1.json" > "$WORK/c.json"; cp "$R/.fleet-board/cards/1.json" "$WORK/keep.json"
printf '%s\n' "$(sed 's/"epic": *1/"epic": 1.0/' "$WORK/keep.json")" > "$R/.fleet-board/cards/1.json"
run "$R" board-read.sh 1
eq "stored 1.0: read 1" "$(printf '%s' "$OUT" | grep -o '"epic":[^,}]*')" '"epic":1'
run "$R" board-list.sh backlog
eq "stored 1.0: list 1" "$(printf '%s' "$OUT" | grep -o '"number":1,[^}]*' | grep -o '"epic":[^,}]*')" '"epic":1'
cp "$WORK/keep.json" "$R/.fleet-board/cards/1.json"

run "$R" board-list.sh backlog
eq "list: rc" "$RC" "0"
eq "list: stderr empty" "$ERR" ""
eq "list row: epic 1" "$(jq -c '.[] | select(.number == 1) | .epic' <<<"$OUT")" "1"
run "$R" board-create.sh "Third" "$WORK/body.md"
run "$R" board-list.sh backlog
eq "list row: no epic is null" "$(jq -c '.[] | select(.number == 3) | has("epic") and .epic == null' <<<"$OUT")" "true"
eq "list row: keys" "$(jq -c '.[0] | keys' <<<"$OUT")" '["epic","followup_draft","number","pr_url","state","title","url"]'

run "$R" epic.sh read 1
eq "epic.sh read sees it" "$(jq -c '[.children[].number]' <<<"$OUT")" "[1,2]"

# --- import-plan -------------------------------------------------------------
R="$(mkrepo r2)"
run "$R" epic.sh create --title-file "$WORK/title.txt"
cat > "$WORK/cards.json" <<'EOF'
{"cards":[
 {"key":"A","title":"In the epic","epic":1,"why":"w","scope":["src/a.js"],
  "acceptance":["POST /limits returns 201 with {\"limit\": 100}"],"consumes":[],"produces":[]},
 {"key":"B","title":"Not in it","why":"w","scope":["src/b.js"],
  "acceptance":["GET /limits returns 200 with {\"limit\": 100}"],"consumes":[],"produces":[]}
]}
EOF
run_in "$R" y import-plan.sh "$WORK/cards.json"
eq "import-plan passes it: rc" "$RC" "0"
A="$(for f in "$R/.fleet-board/cards/"*.json; do jq -r 'select(.title == "In the epic") | .number' "$f"; done)"
B="$(for f in "$R/.fleet-board/cards/"*.json; do jq -r 'select(.title == "Not in it") | .number' "$f"; done)"
eq "import-plan passes it: epic" "$(cf "$R" .epic "$A")" "1"
eq "import-plan: card without epic has none" "$(cf "$R" 'has("epic")' "$B")" "false"

R="$(mkrepo r3)"
run "$R" epic.sh create --title-file "$WORK/title.txt"
jq '.cards[0].epic = 9' "$WORK/cards.json" > "$WORK/cards9.json"
run_in "$R" y import-plan.sh "$WORK/cards9.json"
eq "import-plan, unknown: exit 1" "$RC" "1"
case "$ERR" in *"epic E9 does not exist"*) pass "import-plan, unknown: message" ;; *) fail "import-plan, unknown: message" "$ERR" ;; esac
eq "import-plan, unknown: nothing created" "$(ls "$R/.fleet-board/cards" | grep -c '\.json$')" "0"
run_in "$R" "" import-plan.sh "$WORK/cards9.json" --dry-run
eq "import-plan, unknown, dry run: exit 1" "$RC" "1"
jq '.cards[0].epic = "abc"' "$WORK/cards.json" > "$WORK/cardsx.json"
run_in "$R" y import-plan.sh "$WORK/cardsx.json"
eq "import-plan, bad value: exit 1" "$RC" "1"
eq "import-plan, bad value: nothing created" "$(ls "$R/.fleet-board/cards" | grep -c '\.json$')" "0"

jq '.cards[1].epic = 9' "$WORK/cards.json" > "$WORK/cardsB.json"
run_in "$R" y import-plan.sh "$WORK/cardsB.json"
eq "import-plan, unknown on a later card: exit 1" "$RC" "1"
eq "import-plan, unknown on a later card: nothing created" "$(ls "$R/.fleet-board/cards" | grep -c '\.json$')" "0"
jq '.cards[0].epic = false' "$WORK/cards.json" > "$WORK/cardsf.json"
run_in "$R" y import-plan.sh "$WORK/cardsf.json"
eq "import-plan, epic false: exit 1" "$RC" "1"
eq "import-plan, epic false: nothing created" "$(ls "$R/.fleet-board/cards" | grep -c '\.json$')" "0"
printf '{"cards":["junk"]}\n' > "$WORK/cardsj.json"
run_in "$R" y import-plan.sh "$WORK/cardsj.json"
case "$ERR" in *"Cannot check whether"*) fail "import-plan, non-object card: no raw jq error from the epic check" "$ERR" ;; *) pass "import-plan, non-object card: no raw jq error from the epic check" ;; esac

R="$(mkrepo r4)"
run "$R" epic.sh create --title-file "$WORK/title.txt"
jq '.cards[0].epic = null' "$WORK/cards.json" > "$WORK/cardsn.json"
run_in "$R" y import-plan.sh "$WORK/cardsn.json"
eq "import-plan, epic null: rc" "$RC" "0"
eq "import-plan, epic null: no epic key" "$(for f in "$R/.fleet-board/cards/"*.json; do jq -c 'select(.title == "In the epic") | has("epic")' "$f"; done)" "false"
R="$(mkrepo r5)"
run "$R" epic.sh create --title-file "$WORK/title.txt"
sed 's/"epic":1,/"epic":1.0,/' "$WORK/cards.json" > "$WORK/cards10.json"
run_in "$R" y import-plan.sh "$WORK/cards10.json"
eq "import-plan, epic 1.0: rc" "$RC" "0"
eq "import-plan, epic 1.0: stored 1" "$(for f in "$R/.fleet-board/cards/"*.json; do jq -r 'select(.title == "In the epic") | .epic' "$f"; done)" "1"

printf '\npassed: %s\nfailed: %s\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
