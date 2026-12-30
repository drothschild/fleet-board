#!/usr/bin/env bash
# epic.sh - the epic record: a change that spans several cards.
#
# Usage:
#   epic.sh create --title-file <f> [--intent-file <f>] [--design-file <f>] [--repo <r>]
#   epic.sh read <id>
#   epic.sh list [--all]
#   epic.sh set-intent <id> <file>
#   epic.sh set-state <id> open|closed
#   epic.sh clear-attention <id> <index>
#   epic.sh record <id> <card> <json-file> [--design-file <f>] [--expect-rev <n>]
#   epic.sh approve-design <id> <file>
#   epic.sh fail <id> <card>
#   epic.sh pending
#   epic.sh relations <id>|--all
#   epic.sh report <id>
#   epic.sh choose-sample <id> <sid> [--clear]
#
# create prints {"id": <id>}. A non-empty design file becomes design.md (design_rev 1).
# read prints the stored epic plus design (text of design.md), log (the lines of log.jsonl),
# children (every card whose epic is this id, by number, each with a derived progress),
# progress (counts) and effective_state: closed when stored so; complete when there is at
# least one child, every child is done or dropped, and every Done child with a pr_url has a
# log line; else open. complete is derived and never stored. list prints the open epics
# (all with --all) as [{id, title, effective_state, progress, attention: <count>}].
#
# record writes one log.jsonl line for a merged child. The file holds exactly one of
#   {pr, merge_commit, built, decisions, departures, intent}   (recorded)
#   {unrecorded: true, pr}                                       (the session failed 3 times)
#   {skipped: <reason>, pr}                                      (nothing to record)
# A recorded line with --design-file (non-empty) also makes a design revision: the old
# design.md goes to revisions/<old rev>.md (none for rev 0), the file becomes design.md and
# design_rev rises by one. A string intent adds the attention entry "contradicts the intent:
# <text>"; unrecorded adds "not recorded: the record session failed 3 times". Every check
# runs under the epic's lock before the first write, and the design, epic.json and the log
# line are written together or not at all. record removes the card's count from
# failures.json. approve-design is the revision step alone. fail raises the card's count in
# failures.json and prints it. pending prints [{epic, card, pr_url, failures}] for each Done
# card with an existing epic, a pr_url and no log line, by card number; a card whose epic
# cannot be read is left out with a warning.
#
# relations prints {touches: [{epic, paths}], waits_on: [{epic, child, on}], waited_on_by:
# [{epic, child, on}]} over the open epics; --all prints one object with each open epic's
# relations by id. Only children that are not done or wont_do count. Two epics touch when a
# child of each, in the same repository, names overlapping Scope paths (tick-plan.sh's rule: a
# directory covers its descendants, and ./ alone is the whole repository), after every path supervisor.scope_ignore matches is
# dropped; paths holds the narrower path of each overlap. waits_on: this epic's children whose
# blocked_by names a card (on) of another open epic that is not done; waited_on_by is the same
# from the other side. A closed epic has no relations.
# report prints the epic as markdown, from the stored record alone: title, effective state,
# the first paragraph of the intent, a count per progress state, then Cards, Blocked, Waiting,
# Departures and Other epics. A section with nothing in it prints None.
#
# choose-sample copies the sample <sid> of the epic's conversation (its file and meta.json, with chosen
# true) to <epic dir>/samples/<sid>/; --clear removes that copy. read lists the chosen ones as
# samples: [{sid, title, kind, made_at, head}], by made_at.
#
# Exit codes: 0 done, 1 failure, 2 usage, 3 the epic does not exist, 4 record's
# --expect-rev differs from the stored design_rev.
set -uo pipefail
unset CDPATH
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/board-lib.sh"

USAGE="usage: epic.sh create --title-file <f> [--intent-file <f>] [--design-file <f>] [--repo <r>] | read <id> | list [--all] | set-intent <id> <file> | set-state <id> open|closed | clear-attention <id> <index> | record <id> <card> <json-file> [--design-file <f>] [--expect-rev <n>] | approve-design <id> <file> | fail <id> <card> | pending | relations <id>|--all | report <id> | choose-sample <id> <sid> [--clear]"
[ $# -ge 1 ] || fb_die 2 "$USAGE"
VERB="$1"; shift

valid_id() { fb_valid_number "$1" && [ "$1" -gt 0 ] 2>/dev/null; }

TITLE_F=""; INTENT_F=""; DESIGN_F=""; REPO=""; ALL=0; ID=""; ARG=""; CARD=""; JSON_F=""; EXPECT=""; HAS_DESIGN=0
case "$VERB" in
  create)
    while [ $# -gt 0 ]; do
      [ $# -ge 2 ] || fb_die 2 "$USAGE"
      case "$1" in
        --title-file) TITLE_F="$2" ;;
        --intent-file) INTENT_F="$2" ;;
        --design-file) DESIGN_F="$2" ;;
        --repo) REPO="$2" ;;
        *) fb_die 2 "$USAGE" ;;
      esac
      shift 2
    done
    [ -n "$TITLE_F" ] || fb_die 2 "$USAGE"
    for f in "$TITLE_F" "$INTENT_F" "$DESIGN_F"; do
      [ -z "$f" ] || [ -f "$f" ] || fb_die 2 "cannot read $f"
    done
    ;;
  read|relations|report)
    [ $# -eq 1 ] || fb_die 2 "$USAGE"
    if [ "$VERB" = relations ] && [ "$1" = --all ]; then ALL=1; set -- 1; fi
    valid_id "$1" || fb_die 2 "epic id must be a positive integer, got: $1"
    ID="$1"
    ;;
  list)
    case "${1:-}" in
      '') ;;
      --all) [ $# -eq 1 ] || fb_die 2 "$USAGE"; ALL=1 ;;
      *) fb_die 2 "$USAGE" ;;
    esac
    ;;
  set-intent|set-state|clear-attention)
    [ $# -eq 2 ] || fb_die 2 "$USAGE"
    valid_id "$1" || fb_die 2 "epic id must be a positive integer, got: $1"
    ID="$1"; ARG="$2"
    case "$VERB" in
      set-intent) [ -f "$ARG" ] || fb_die 2 "cannot read $ARG" ;;
      set-state) case "$ARG" in open|closed) ;; *) fb_die 2 "state must be open or closed, got: $ARG" ;; esac ;;
      clear-attention) fb_valid_number "$ARG" || fb_die 2 "index must be a non-negative integer, got: $ARG" ;;
    esac
    ;;
  record)
    [ $# -ge 3 ] || fb_die 2 "$USAGE"
    valid_id "$1" || fb_die 2 "epic id must be a positive integer, got: $1"
    valid_id "$2" || fb_die 2 "card must be a positive integer, got: $2"
    ID="$1"; CARD="$2"; JSON_F="$3"; shift 3
    while [ $# -gt 0 ]; do
      [ $# -ge 2 ] || fb_die 2 "$USAGE"
      case "$1" in
        --design-file) DESIGN_F="$2"; HAS_DESIGN=1 ;;
        --expect-rev)
          fb_valid_number "$2" || fb_die 2 "--expect-rev must be a non-negative integer, got: $2"
          EXPECT=$((10#$2)) ;;
        *) fb_die 2 "$USAGE" ;;
      esac
      shift 2
    done
    [ -f "$JSON_F" ] || fb_die 2 "cannot read $JSON_F"
    ;;
  approve-design|fail)
    [ $# -eq 2 ] || fb_die 2 "$USAGE"
    valid_id "$1" || fb_die 2 "epic id must be a positive integer, got: $1"
    ID="$1"
    case "$VERB" in
      approve-design) DESIGN_F="$2"; HAS_DESIGN=1 ;;
      fail) valid_id "$2" || fb_die 2 "card must be a positive integer, got: $2"; CARD="$2" ;;
    esac
    ;;
  pending)
    [ $# -eq 0 ] || fb_die 2 "$USAGE"
    ;;
  choose-sample)
    [ $# -eq 2 ] || { [ $# -eq 3 ] && [ "$3" = --clear ]; } || fb_die 2 "$USAGE"
    valid_id "$1" || fb_die 2 "epic id must be a positive integer, got: $1"
    case "$2" in s[0-9]*) case "${2#s}" in *[!0-9]*) fb_die 2 "sample id must look like s1, got: $2" ;; esac ;;
      *) fb_die 2 "sample id must look like s1, got: $2" ;; esac
    ID="$1"; ARG="$2"; [ $# -eq 3 ] && ALL=1
    ;;
  *) fb_die 2 "$USAGE" ;;
esac

fb_load_config
. "$FB_SCRIPTS/adapters/local/local-lib.sh"
. "$FB_SCRIPTS/adapters/local/epic-lib.sh"

# epic_samples <epic dir>: prints the chosen samples as [{sid, title, kind, made_at, head}]
epic_samples() {
  set -- "$1"/samples/*/meta.json
  [ -e "$1" ] || { echo '[]'; return 0; }
  jq -s -c '[.[] | select(type == "object" and (.sid | type) == "string")
             | {sid, title, kind, made_at, head: (.head // null)}] | sort_by(.made_at, .sid)' "$@" 2>/dev/null || echo '[]'
}

# epic_view <id>: prints the epic with design, log, children, progress and effective_state.
# One jq pass over the card files; never a process per card.
epic_view() {
  local id="$1" dir design_f log_f stages cards
  dir="$(fl_epic_dir "$id")"
  # read as files, never as arguments: a long design must not hit the argument limit
  design_f="$dir/design.md"; [ -f "$design_f" ] || design_f=/dev/null
  log_f="$dir/log.jsonl"; [ -f "$log_f" ] || log_f=/dev/null
  stages="$(fb_stage_states | jq -Rn '[inputs | select(length > 0)]')"
  cards="$(fl_cards_dir)"
  set -- "$cards"/*.json
  [ -e "$1" ] || set -- /dev/null
  jq -s -c --argjson id "$id" --argjson samples "$(epic_samples "$dir")" --rawfile design "$design_f" --rawfile lograw "$log_f" --argjson stages "$stages" \
    --slurpfile epic "$dir/epic.json" '
    [.[] | select(type == "object")] as $cards
    | [$lograw | split("\n")[] | select(length > 0) | (fromjson? // empty) | select(type == "object")] as $log
    | ($cards | map({key: (.number | tostring), value: .state}) | from_entries) as $st
    | def prog:
        if .state == "backlog" then "waiting"
        elif .state == "ready" then
          (if any((.blocked_by | arrays)[]; $st[(. | tostring)] != "done") then "waiting" else "ready" end)
        elif .state == "in_progress" or .state == "in_review" or .state == "merging"
             or .state == "human_qa" or (.state as $s | $stages | index($s)) then "in_flight"
        elif .state == "blocked" then "blocked"
        elif .state == "done" then "done"
        elif .state == "wont_do" then "dropped"
        else "waiting" end;
      [$cards[] | select(.epic == $id)] | sort_by(.number)
      | map({number, title, state, pr_url: (.pr_url // null), repo: (.repo // null),
             blocked_by: [(.blocked_by | arrays)[] | numbers], progress: prog}) as $kids
    | ($log | map(.card)) as $logged
    | ($epic[0]) + {
        design: $design, log: $log, children: $kids, samples: $samples,
        progress: ($kids | {waiting: 0, ready: 0, in_flight: 0, blocked: 0, done: 0, dropped: 0} as $z
                   | reduce .[] as $k ($z; .[$k.progress] += 1)),
        effective_state:
          (if $epic[0].state == "closed" then "closed"
           elif ($kids | length) > 0
                and all($kids[]; .progress == "done" or .progress == "dropped")
                and all($kids[]; ((.state == "done" and ((.pr_url // "") != "")) | not) or ((.number as $n | $logged | index($n)) != null))
           then "complete" else "open" end)}
    ' "$@"
}

# epics_relations: prints {"<id>": {title, touches, waits_on, waited_on_by}} for every open epic.
# One jq pass over the card files.
epics_relations() {
  local d i open=""
  for d in "$(fl_epics_dir)"/*/; do
    [ -d "$d" ] || continue
    i="$(basename "$d")"
    fl_epic_exists "$i" || continue
    open="$open$(jq -c 'select(.state == "open") | {id, title}' "$d/epic.json")
"
  done
  open="$(printf '%s' "$open" | jq -s -c 'sort_by(.id)')" || return 1
  set -- "$(fl_cards_dir)"/*.json
  [ -e "$1" ] || set -- /dev/null
  jq -s -c --argjson open "$open" --argjson cfg "$FLEET_CFG" "$(cat "$FB_SCRIPTS/path-glob.jq")"'
    def scope_paths($b): '"$FB_SCOPE_JQ"';
    # a path and every directory above it, up to "" (the whole repository)
    def covers: "", (split("/") as $s | range(1; ($s | length) + 1) | $s[:.] | join("/"));
    ($cfg.supervisor.scope_ignore // []) as $ign
    | [.[] | select(type == "object")] as $cards
    | ($cards | map({key: (.number | tostring), value: {state, epic}}) | from_entries) as $by
    | ($open | map(.id)) as $ids
    | [$cards[] | select(.epic as $e | $ids | index($e))
       | select(.state != "done" and .state != "wont_do")] | sort_by(.number)
    # A field of the wrong type (a card edited by hand) reads as absent.
    # "./" is the whole repository, unless another path stands beside it (scopes.py drop_blank).
    # pg_drop keeps a list whose every path is ignored; here such a card names nothing.
    | map({number, epic, blocked_by: [(.blocked_by | arrays)[] | numbers],
           repo: ((.repo | strings) // $cfg.board.repo // "" | ascii_downcase),
           paths: (scope_paths((.body | strings) // "") | (map(select(pg_clean != "")) as $p | if $p == [] then . else $p end)
                   | map(select(pg_match($ign) | not) | pg_clean))}) as $live
    # Two paths overlap when one covers the other, so look each path up by what covers it
    # instead of comparing every pair of cards
    | ([$live[] | {epic, key: (.repo + "\n" + .paths[])}] | unique) as $named
    | ($named | group_by(.key) | map({key: .[0].key, value: map(.epic)}) | from_entries) as $index
    | ([$named[] | .epic as $a | (.key | split("\n")) as [$repo, $path]
        | ($path | [covers] | unique[]) as $q | ($index[$repo + "\n" + $q] // [])[] | select(. != $a)
        | {a: $a, b: ., path: $path}, {a: ., b: $a, path: $path}]
       | group_by(.a) | map({key: (.[0].a | tostring), value: (group_by(.b)
           | map({epic: .[0].b, paths: (map(if .path == "" then "./" else .path end) | unique)}))})
       | from_entries) as $touches
    | [$live[] as $c | $c.blocked_by[] | . as $on | $by[$on | tostring]
       | select(. != null and .state != "done" and .epic != $c.epic)
       | select(.epic as $e | $ids | index($e))
       | {from: $c.epic, child: $c.number, to: .epic, on: $on}] as $waits
    | $open | map(.id as $id | {key: ($id | tostring), value: {
        title,
        touches: ($touches[$id | tostring] // []),
        waits_on: [$waits[] | select(.from == $id) | {epic: .to, child, on}],
        waited_on_by: [$waits[] | select(.to == $id) | {epic: .from, child, on}]}})
    | from_entries' "$@"
}

# state_names: prints {canonical state: board name}, the review stages included
state_names() {
  local s
  for s in $FB_STATES $(fb_stage_states); do printf '%s\n%s\n' "$s" "$(fb_state_name "$s")"; done \
    | jq -Rn -c '[inputs] | [range(0; length; 2) as $i | {key: .[$i], value: .[$i + 1]}] | from_entries'
}

# epic_report <id>: prints the epic as markdown
epic_report() {
  local view rel names
  view="$(epic_view "$1")" && rel="$(epics_relations)" && names="$(state_names)" || return 1
  set -- "$(fl_cards_dir)"/*.json
  [ -e "$1" ] || set -- /dev/null
  # the view goes in on stdin: a long design must not hit the argument limit
  printf '%s\n' "$view" | jq -s -r --argjson rel "$rel" --argjson names "$names" '
    def line: tostring | gsub("[\\s]+"; " ") | sub("^ "; "") | sub(" $"; "");
    def cell: line | gsub("\\|"; "\\|");
    def section($h; $rows): "", "## " + $h, "", (if ($rows | length) == 0 then "None." else $rows[] end);
    def pr: if (. // "") == "" then "none"
      else . as $u | (try capture("/pull/(?<n>[0-9]+)$").n catch null) as $n
        | if $n == null then $u | cell else "[#\($n)](\($u))" end end;
    .[0] as $e | [.[1:][] | select(type == "object")] as $cards
    | ($cards | map({key: (.number | tostring), value: .}) | from_entries) as $by
    | ($rel[$e.id | tostring] // {touches: [], waits_on: [], waited_on_by: []}) as $r
    | def card: "C\(.number) \(.title | line)";
      def other: "E\(.) \($rel[tostring].title | line)";
      def reason: [($by[.number | tostring].comments | arrays)[] | objects | .body | strings
                   | select(startswith("Waiting for a person:"))] | last
        | if . == null then "no reason recorded" else split("\n")[0] | sub("^Waiting for a person:"; "") | line end;
      def unmet: [.blocked_by[] | select($by[tostring].state != "done") | "C\(.)"]
        | if length == 0 then "no card" else join(", ") end;
    "# E\($e.id): \($e.title | line)", "", "State: \($e.effective_state)", "",
    ($e.progress | "Progress: \(.done) done, \(.in_flight) in flight, \(.ready) ready, \(.blocked) blocked, \(.waiting) waiting, \(.dropped) dropped"),
    section("Intent"; [$e.intent | gsub("\r"; "") | sub("^\\s+"; "") | split("\n[ \t]*\n"; null)[0] // "" | sub("\\s+$"; "") | select(. != "")]),
    section("Cards"; if ($e.children | length) == 0 then [] else
      ["| Card | Title | State | Pull request |", "| --- | --- | --- | --- |"]
      + [$e.children[] | "| C\(.number) | \(.title | cell) | \($names[.state] // .state | cell) | \(.pr_url | pr) |"] end),
    section("Blocked"; [$e.children[] | select(.progress == "blocked") | "- \(card): \(reason)"]),
    section("Waiting"; [$e.children[] | select(.progress == "waiting") | "- \(card): waits on \(unmet)"]),
    section("Departures"; [$e.log[] | select((.departures // []) | length > 0)
      | "- C\(.card) \($by[.card | tostring].title // "" | line)", (.departures[] | "  - " + line)]),
    section("Other epics"; [($r.touches[] | "- Touches \(.epic | other): " + (.paths | map("`" + . + "`") | join(", "))),
      ($r.waits_on[] | "- C\(.child) waits on C\(.on) of \(.epic | other)"),
      ($r.waited_on_by[] | "- C\(.child) of \(.epic | other) waits on C\(.on)")])
    ' - "$@"
}

require_epic() { fl_epic_exists "$1" || fb_die 3 "epic E$1 does not exist"; }

# record_shape <file>: prints recorded, unrecorded or skipped, or nothing for any other content
record_shape() {
  jq -s -r '
    def pr_ok: .pr == null or ((.pr | type) == "number" and .pr > 0 and .pr == (.pr | floor));
    def strs: type == "array" and all(.[]; type == "string");
    if length != 1 or (.[0] | type) != "object" then empty else .[0]
    | if (keys == ["built", "decisions", "departures", "intent", "merge_commit", "pr"]) and pr_ok
         and (.built | type) == "string" and (.decisions | strs) and (.departures | strs)
         and (.intent == null or (.intent | type) == "string")
         and (.merge_commit == null or ((.merge_commit | type) == "string" and (.merge_commit | test("^[0-9a-f]{40}$"))))
      then "recorded"
      elif keys == ["pr", "unrecorded"] and .unrecorded == true and pr_ok then "unrecorded"
      elif keys == ["pr", "skipped"] and (.skipped | type) == "string" and (.skipped | length) > 0 and pr_ok then "skipped"
      else empty end
    end' "$1" 2>/dev/null
}

# failures_of <dir>: prints the epic's failures.json as an object ({} when absent or malformed)
failures_of() {
  local f="$1/failures.json"
  [ -f "$f" ] || { echo '{}'; return 0; }
  jq -s -c 'if length == 1 and (.[0] | type) == "object" then .[0] else {} end' "$f" 2>/dev/null || echo '{}'
}

# write_failures <dir> <json>: atomic replace of failures.json
write_failures() {
  local t
  t="$(mktemp "$1/.tmp.XXXXXX")" || return 1
  if printf '%s\n' "$2" > "$t" && mv -f "$t" "$1/failures.json"; then return 0; fi
  rm -f "$t"; return 1
}

# commit_epic <dir> <epic-tmp> <design-tmp|""> <log-tmp|""> [<revision-tmp> <revision-file>]:
# moves the prepared files into place: the old design's revision copy, the design, epic.json,
# then the log; a failed step puts back what was moved.
commit_epic() {
  local dir="$1" etmp="$2" dtmp="$3" ltmp="$4" rtmp="${5:-}" rfile="${6:-}" dbak="" ebak
  if [ -n "$rtmp" ]; then
    mkdir -p "$(dirname "$rfile")" && mv -f "$rtmp" "$rfile" || return 1
  fi
  undo_rev() { [ -z "$rtmp" ] || rm -f "$rfile"; }
  ebak="$(mktemp "$dir/.bak.XXXXXX")" || { undo_rev; return 1; }
  cat "$dir/epic.json" > "$ebak" || { rm -f "$ebak"; undo_rev; return 1; }
  if [ -n "$dtmp" ] && [ -f "$dir/design.md" ]; then
    dbak="$(mktemp "$dir/.bak.XXXXXX")" || { rm -f "$ebak"; undo_rev; return 1; }
    cat "$dir/design.md" > "$dbak" || { rm -f "$ebak" "$dbak"; undo_rev; return 1; }
  fi
  undo_design() {
    if [ -n "$dbak" ]; then mv -f "$dbak" "$dir/design.md"; else rm -f "$dir/design.md"; fi
  }
  if [ -n "$dtmp" ] && ! mv -f "$dtmp" "$dir/design.md"; then rm -f "$ebak" ${dbak:+"$dbak"}; undo_rev; return 1; fi
  if ! mv -f "$etmp" "$dir/epic.json"; then
    [ -z "$dtmp" ] || undo_design
    rm -f "$ebak" ${dbak:+"$dbak"}; undo_rev; return 1
  fi
  if [ -n "$ltmp" ] && ! mv -f "$ltmp" "$dir/log.jsonl"; then
    mv -f "$ebak" "$dir/epic.json"
    [ -z "$dtmp" ] || undo_design
    rm -f ${dbak:+"$dbak"}; undo_rev; return 1
  fi
  rm -f "$ebak" ${dbak:+"$dbak"}
  return 0
}

case "$VERB" in
  create)
    fl_require_store
    fl_check_repo "$REPO"
    ID="$(fl_next_epic_id)" || exit 1
    DIR="$(fl_epic_dir "$ID")"
    TMP="$(mktemp)" || fb_die 1 "cannot create a temporary file"
    trap 'rm -f "$TMP"; [ -z "${FB_EPIC_LOCK:-}" ] || fb_lock_release "$FB_EPIC_LOCK"' EXIT
    DESIGN_REV=0
    if [ -n "$DESIGN_F" ] && [ -s "$DESIGN_F" ]; then
      cat "$DESIGN_F" > "$DIR/design.md" || fb_die 1 "cannot write $DIR/design.md"
      DESIGN_REV=1
    fi
    NOW="$(fl_now)"
    jq -n --argjson id "$ID" --rawfile title "$TITLE_F" --arg repo "$REPO" --argjson rev "$DESIGN_REV" --arg now "$NOW" \
      --rawfile intent "${INTENT_F:-/dev/null}" '
      {id: $id, title: ($title | sub("\n+$"; "")), state: "open", repo: (if $repo == "" then null else $repo end),
       intent: $intent, design_rev: $rev, conversation: null, attention: [],
       created_at: $now, updated_at: $now, exported: null}' > "$TMP" || fb_die 1 "cannot build epic E$ID"
    fl_epic_lock "$ID"
    fl_write_epic "$ID" "$TMP"
    jq -nc --argjson id "$ID" '{id: $id}'
    ;;
  read)
    require_epic "$ID"
    epic_view "$ID" || fb_die 1 "cannot read the cards in $(fl_cards_dir)"
    ;;
  relations)
    [ "$ALL" = 1 ] || require_epic "$ID"
    REL="$(epics_relations)" || fb_die 1 "cannot read the cards in $(fl_cards_dir)"
    if [ "$ALL" = 1 ]; then jq -c 'map_values(del(.title))' <<<"$REL"
    else jq -c --arg id "$((10#$ID))" '.[$id] // {touches: [], waits_on: [], waited_on_by: []} | del(.title)' <<<"$REL"; fi
    ;;
  report)
    require_epic "$ID"
    epic_report "$ID" || fb_die 1 "cannot read the cards in $(fl_cards_dir)"
    ;;
  list)
    OUTS=""
    for d in "$(fl_epics_dir)"/*/; do
      [ -d "$d" ] || continue
      i="$(basename "$d")"
      fl_epic_exists "$i" || continue
      V="$(epic_view "$i")" || fb_die 1 "cannot read the cards in $(fl_cards_dir)"
      OUTS="$OUTS$V
"
    done
    printf '%s' "$OUTS" | jq -sc --argjson all "$ALL" '
      map(select($all == 1 or .effective_state != "closed" and .state == "open")
          | {id, title, effective_state, progress, attention: (.attention | length)})
      | sort_by(.id)'
    ;;
  set-intent|set-state|clear-attention)
    require_epic "$ID"
    TMP="$(mktemp)" || fb_die 1 "cannot create a temporary file"
    trap 'rm -f "$TMP"; fb_lock_release "$FB_EPIC_LOCK"' EXIT
    fl_epic_lock "$ID"
    require_epic "$ID"
    NOW="$(fl_now)"
    EJ="$(fl_epic_dir "$ID")/epic.json"
    case "$VERB" in
      set-intent) jq --rawfile v "$ARG" --arg now "$NOW" '.intent = $v | .updated_at = $now' "$EJ" > "$TMP" ;;
      set-state) jq --arg v "$ARG" --arg now "$NOW" '.state = $v | .updated_at = $now' "$EJ" > "$TMP" ;;
      clear-attention)
        jq -e --argjson i "$ARG" '(.attention // []) | $i < length' "$EJ" >/dev/null 2>&1 \
          || fb_die 1 "epic E$ID has no attention entry at index $ARG"
        jq --argjson i "$ARG" --arg now "$NOW" '.attention |= (to_entries | map(select(.key != $i) | .value)) | .updated_at = $now' "$EJ" > "$TMP"
        ;;
    esac || fb_die 1 "cannot update epic E$ID"
    fl_write_epic "$ID" "$TMP"
    ;;
  record|approve-design)
    SHAPE=""
    if [ "$VERB" = record ]; then
      SHAPE="$(record_shape "$JSON_F")"
      [ -n "$SHAPE" ] || fb_die 2 "$JSON_F is not a record: {pr, merge_commit, built, decisions, departures, intent}, {unrecorded: true, pr} or {skipped: <reason>, pr}"
      [ "$SHAPE" = recorded ] || [ "$HAS_DESIGN" = 0 ] || fb_die 2 "--design-file goes only with a recorded child"
    fi
    require_epic "$ID"
    DIR="$(fl_epic_dir "$ID")"
    TMP=""; DTMP=""; LTMP=""; RTMP=""
    trap 'rm -f ${TMP:+"$TMP"} ${DTMP:+"$DTMP"} ${LTMP:+"$LTMP"} ${RTMP:+"$RTMP"}; [ -z "${FB_EPIC_LOCK:-}" ] || fb_lock_release "$FB_EPIC_LOCK"' EXIT
    fl_epic_lock "$ID"
    require_epic "$ID"
    EJ="$DIR/epic.json"
    REV="$(jq '.design_rev' "$EJ")" || fb_die 1 "cannot read epic E$ID"
    if [ "$VERB" = record ]; then
      CF="$(fl_card_file "$CARD")"
      CE="$(jq -r 'if (.epic | type) == "number" and .epic == (.epic | floor) then .epic | floor | tostring else "" end' "$CF" 2>/dev/null)" || CE=""
      [ "$CE" = "$ID" ] || fb_die 1 "card C$CARD is not a child of E$ID"
      if [ -f "$DIR/log.jsonl" ]; then
        SEEN="$(jq -R --argjson c "$CARD" 'fromjson? | select(type == "object" and .card == $c) | 1' "$DIR/log.jsonl" 2>/dev/null)" \
          || fb_die 1 "cannot read the log of E$ID"
        [ -z "$SEEN" ] || fb_die 1 "card C$CARD is already recorded in E$ID"
      fi
      [ -z "$EXPECT" ] || [ "$EXPECT" = "$REV" ] || fb_die 4 "E$ID is at design revision $REV, not $EXPECT"
    fi
    if [ "$HAS_DESIGN" = 1 ]; then
      [ -f "$DESIGN_F" ] && [ -s "$DESIGN_F" ] || fb_die 1 "design file $DESIGN_F is missing or empty"
      DTMP="$(mktemp "$DIR/.tmp.XXXXXX")" || fb_die 1 "cannot write a temporary file in $DIR"
      cat "$DESIGN_F" > "$DTMP" || fb_die 1 "cannot read $DESIGN_F"
      NEW_REV=$((REV + 1))
    else
      NEW_REV="$REV"
    fi
    NOW="$(fl_now)"
    TMP="$(mktemp "$DIR/.tmp.XXXXXX")" || fb_die 1 "cannot write a temporary file in $DIR"
    jq --argjson rev "$NEW_REV" --arg now "$NOW" --arg shape "$SHAPE" --argjson c "${CARD:-0}" \
      --slurpfile r "${JSON_F:-/dev/null}" '
      .design_rev = $rev | .updated_at = $now
      | if $shape == "recorded" and ($r[0].intent | type) == "string" then
          .attention += [{reason: ("contradicts the intent: " + $r[0].intent), card: $c, at: $now}]
        elif $shape == "unrecorded" then
          .attention += [{reason: "not recorded: the record session failed 3 times", card: $c, at: $now}]
        else . end' "$EJ" > "$TMP" || fb_die 1 "cannot update epic E$ID"
    fl_epic_shape_ok "$ID" "$TMP" || fb_die 1 "cannot update epic E$ID"
    if [ "$VERB" = record ]; then
      LTMP="$(mktemp "$DIR/.tmp.XXXXXX")" || fb_die 1 "cannot write a temporary file in $DIR"
      if [ -s "$DIR/log.jsonl" ]; then
        cat "$DIR/log.jsonl" > "$LTMP" || fb_die 1 "cannot read the log of E$ID"
        [ "$(tail -c 1 "$DIR/log.jsonl" | od -An -c | tr -d ' ')" = '\n' ] || printf '\n' >> "$LTMP"
      fi
      jq -c --argjson c "$CARD" --arg now "$NOW" --argjson rev "$NEW_REV" --arg shape "$SHAPE" '
        if $shape == "recorded" then
          {card: $c, pr, merge_commit, at: $now, built, decisions, departures, design_rev: $rev}
        elif $shape == "unrecorded" then {card: $c, pr, at: $now, unrecorded: true}
        else {card: $c, pr, at: $now, skipped} end' "$JSON_F" >> "$LTMP" || fb_die 1 "cannot write the log of E$ID"
    fi
    if [ "$HAS_DESIGN" = 1 ] && [ "$REV" -gt 0 ] && [ -f "$DIR/design.md" ]; then
      RTMP="$(mktemp "$DIR/.tmp.XXXXXX")" || fb_die 1 "cannot write a temporary file in $DIR"
      cat "$DIR/design.md" > "$RTMP" || fb_die 1 "cannot keep design revision $REV of E$ID"
    fi
    commit_epic "$DIR" "$TMP" "$DTMP" "$LTMP" "$RTMP" "$DIR/revisions/$REV.md" || fb_die 1 "cannot write epic E$ID; nothing was changed"
    TMP=""; DTMP=""; LTMP=""; RTMP=""
    if [ "$VERB" = record ]; then
      F="$(failures_of "$DIR")"
      if [ "$(jq --arg c "$CARD" 'has($c)' <<<"$F")" = true ]; then
        write_failures "$DIR" "$(jq -c --arg c "$CARD" 'del(.[$c])' <<<"$F")" \
          || printf 'fleet-board: warning: cannot clear the failure count of C%s in E%s\n' "$CARD" "$ID" >&2
      fi
    fi
    ;;
  fail)
    require_epic "$ID"
    DIR="$(fl_epic_dir "$ID")"
    trap '[ -z "${FB_EPIC_LOCK:-}" ] || fb_lock_release "$FB_EPIC_LOCK"' EXIT
    fl_epic_lock "$ID"
    require_epic "$ID"
    F="$(jq -c --arg c "$CARD" '.[$c] = (((.[$c] // 0) | if type == "number" then . else 0 end) + 1)' <<<"$(failures_of "$DIR")")" \
      || fb_die 1 "cannot count a failure for C$CARD in E$ID"
    write_failures "$DIR" "$F" || fb_die 1 "cannot write $DIR/failures.json"
    jq --arg c "$CARD" '.[$c]' <<<"$F"
    ;;
  choose-sample)
    require_epic "$ID"
    DIR="$(fl_epic_dir "$ID")"
    TMPD=""
    trap '[ -z "$TMPD" ] || rm -rf "$TMPD"; [ -z "${FB_EPIC_LOCK:-}" ] || fb_lock_release "$FB_EPIC_LOCK"' EXIT
    fl_epic_lock "$ID"
    require_epic "$ID"
    if [ "$ALL" = 1 ]; then
      rm -rf "$DIR/samples/$ARG" || fb_die 1 "cannot remove sample $ARG of E$ID"
    else
      SRC="$DIR/conversation/samples/$ARG"
      [ -f "$SRC/meta.json" ] && [ ! -L "$SRC" ] || fb_die 1 "epic E$ID has no sample $ARG in its conversation"
      mkdir -p "$DIR/samples" || fb_die 1 "cannot create $DIR/samples"
      TMPD="$(mktemp -d "$DIR/samples/.tmp.XXXXXX")" || fb_die 1 "cannot write in $DIR/samples"
      for f in index.html image.svg; do
        [ ! -f "$SRC/$f" ] || cat "$SRC/$f" > "$TMPD/$f" || fb_die 1 "cannot copy $SRC/$f"
      done
      jq '.chosen = true' "$SRC/meta.json" > "$TMPD/meta.json" || fb_die 1 "cannot read $SRC/meta.json"
      rm -rf "$DIR/samples/$ARG"
      mv "$TMPD" "$DIR/samples/$ARG" || fb_die 1 "cannot write sample $ARG of E$ID"
      TMPD=""
    fi
    ;;
  pending)
    ED="$(fl_epics_dir)"
    if [ ! -e "$ED" ]; then echo '[]'; exit 0; fi
    { [ -d "$ED" ] && [ -r "$ED" ] && [ -x "$ED" ] && ls "$ED" >/dev/null 2>&1; } || fb_die 1 "cannot read $ED"
    # one {id, logged, failures} per epic that can be read
    EPICS=""
    for d in "$ED"/*/; do
      [ -d "$d" ] || continue
      i="$(basename "$d")"
      fl_epic_exists "$i" || continue
      lf="$d/log.jsonl"
      if [ -e "$lf" ]; then
        logged="$(jq -R -s -c '[split("\n")[] | select(length > 0) | (fromjson? // empty) | select(type == "object") | .card]' "$lf" 2>/dev/null)" || continue
      else
        logged='[]'
      fi
      EPICS="$EPICS$(jq -nc --argjson id "$i" --argjson l "$logged" --argjson f "$(failures_of "${d%/}")" '{id: $id, logged: $l, failures: $f}')
"
    done
    EMAP="$(printf '%s' "$EPICS" | jq -s -c 'map({key: (.id | tostring), value: .}) | from_entries')" || fb_die 1 "cannot read $ED"
    set -- "$(fl_cards_dir)"/*.json
    [ -e "$1" ] || set -- /dev/null
    # a card file that is not JSON is left out with a warning, not a failure for every epic
    if ! jq -s -e 'true' "$@" >/dev/null 2>&1; then
      GOOD=()
      for f in "$@"; do
        if jq -e 'true' "$f" >/dev/null 2>&1; then GOOD+=("$f")
        else printf 'fleet-board: warning: %s is not JSON; left out\n' "$f" >&2; fi
      done
      if [ ${#GOOD[@]} -gt 0 ]; then set -- "${GOOD[@]}"; else set -- /dev/null; fi
    fi
    RES="$(jq -s -c --argjson e "$EMAP" '
      [.[] | select(type == "object" and .state == "done"
                    and (.epic | type) == "number" and .epic > 0 and .epic == (.epic | floor)
                    and (.pr_url | type) == "string" and (.pr_url | length) > 0)]
      | sort_by(.number)
      | {rows: [.[] | ($e[.epic | floor | tostring]) as $x | .number as $n | select($x != null and (any($x.logged[]; . == $n) | not))
                | {epic: (.epic | floor), card: .number, pr_url,
                   failures: (($x.failures[.number | tostring] // 0) | if type == "number" then . else 0 end)}],
         warn: [.[] | select($e[.epic | floor | tostring] == null) | "card C\(.number) names epic E\(.epic | floor), which cannot be read"]}
      ' "$@")" || fb_die 1 "cannot read the cards in $(fl_cards_dir)"
    jq -r '.warn[] | "fleet-board: warning: " + .' <<<"$RES" >&2
    jq -c '.rows' <<<"$RES"
    ;;
esac
