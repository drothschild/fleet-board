#!/usr/bin/env bash
# edit.sh <n> [--title-file F] [--body-file F] [--labels-json J] [--acceptance-file F]
#             [--blocked-by-json J] [--pr-url U] [--repo R] [--epic ID]
#             [--samples-json J]
# Local-only, called by the web server. Every flag is optional; an omitted flag
# (or an empty file argument, or --labels-json null) leaves that field unchanged.
# A body with "## Acceptance" / "## Depends on" sections is split into the card
# fields unless --acceptance-file / --blocked-by-json is given; a body without
# a section leaves that field as it is. To clear a field pass --blocked-by-json '[]'
# or an empty --acceptance-file. --pr-url sets
# pr_url with source "person"; an empty U clears both.
# --repo sets the card repo (board.repo or a board.repos entry); an empty R clears it.
# --samples-json sets the card's samples (a JSON array of sample ids, each a chosen sample of the card's epic); [] removes them.
#   Changing the epic without it drops the samples.
# --epic sets the card's epic (an existing epic id); an empty ID clears it. It never re-stamps.
set -uo pipefail
unset CDPATH
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/board-lib.sh"
. "$FB_SCRIPTS/adapters/local/local-lib.sh"

USAGE="usage: edit.sh <number> [--title-file F] [--body-file F] [--labels-json J] [--acceptance-file F] [--blocked-by-json J] [--pr-url U] [--repo R] [--epic ID] [--samples-json J]"
[ $# -ge 1 ] || fb_die 2 "$USAGE"
N="$1"; shift
fb_valid_number "$N" || fb_die 2 "card number must be numeric, got: $N"
TITLE_FILE=""; BODY_FILE=""; LABELS=null; ACC_FILE=""; BLOCKED=null; PR_SET=0; PR_URL=""; REPO_SET=0; REPO_VAL=""; EPIC_SET=0; EPIC_VAL=""; SAMPLES=null
while [ $# -gt 0 ]; do
  [ $# -ge 2 ] || fb_die 2 "$USAGE"
  case "$1" in
    --title-file) TITLE_FILE="$2" ;;
    --body-file) BODY_FILE="$2" ;;
    --labels-json) LABELS="$2" ;;
    --acceptance-file) ACC_FILE="$2" ;;
    --blocked-by-json) BLOCKED="$2" ;;
    --pr-url) PR_SET=1; PR_URL="$2" ;;
    --repo) REPO_SET=1; REPO_VAL="$2" ;;
    --epic) EPIC_SET=1; EPIC_VAL="$2" ;;
    --samples-json) SAMPLES="$2" ;;
    *) fb_die 2 "$USAGE" ;;
  esac
  shift 2
done
for f in "$TITLE_FILE" "$BODY_FILE" "$ACC_FILE"; do
  [ -z "$f" ] || [ -f "$f" ] || fb_die 2 "file not found: $f"
done
jq -e '. == null or (type == "array" and all(.[]; type == "string"))' >/dev/null 2>&1 <<<"$LABELS" \
  || fb_die 2 "labels must be null or a JSON array of strings"
jq -e '. == null or type == "array"' >/dev/null 2>&1 <<<"$BLOCKED" \
  || fb_die 2 "blocked_by must be null or a JSON array of positive integers"
fb_load_config
fl_require_store
fl_check_repo "$REPO_VAL"
. "$FB_SCRIPTS/adapters/local/epic-lib.sh"
fl_check_epic "$EPIC_VAL"
fb_lock "$N"
CARD="$(fl_read_card "$N")" || exit $?
# samples are checked against the epic the card has after this edit
if [ "$EPIC_SET" = 1 ]; then NEWEPIC="$EPIC_VAL"; else NEWEPIC="$(jq -r '.epic | if type == "number" then floor | tostring else "" end' <<<"$CARD")"; fi
EPIC_CHANGED=0
[ "$EPIC_SET" = 0 ] || [ "$EPIC_VAL" = "$(jq -r '.epic | if type == "number" then floor | tostring else "" end' <<<"$CARD")" ] || EPIC_CHANGED=1
if [ "$SAMPLES" != null ]; then
  fl_check_samples "$NEWEPIC" "$SAMPLES"
  SAMPLES="$(jq -c 'reduce .[] as $s ([]; if index([$s]) then . else . + [$s] end)' <<<"$SAMPLES")"
fi
TMP="$(mktemp)" || fb_die 1 "cannot create a temporary file"
BODYTMP="$(mktemp)" || fb_die 1 "cannot create a temporary file"
trap 'rm -f "$TMP" "$BODYTMP"; fb_lock_release "$FB_LOCK"' EXIT

ACC=null
if [ -n "$ACC_FILE" ]; then ACC="$(fl_acceptance_json "$ACC_FILE")" || exit 1; fi
if [ -n "$BODY_FILE" ]; then
  SPLIT="$(fl_split_body "$BODY_FILE")" || exit 1
  fl_check_bad_deps "$SPLIT"
  fl_fold_outside "$SPLIT" "#$N" > "$BODYTMP" || exit 1
  # a section the body lacks leaves its field alone; an empty section reads as lacking
  [ "$ACC" != null ] || ! jq -e ".acceptance|length > 0" >/dev/null <<<"$SPLIT" || ACC="$(jq -c .acceptance <<<"$SPLIT")"
  [ "$BLOCKED" != null ] || ! jq -e "(.blocked_by + .outside)|length > 0" >/dev/null <<<"$SPLIT" || BLOCKED="$(jq -c .blocked_by <<<"$SPLIT")"
fi
if [ "$BLOCKED" != null ]; then
  BLOCKED="$(fl_uniq_json <<<"$BLOCKED")"
  # only refs this edit adds are checked: one already stored stays even when
  # its card is gone (a hand edit or an import), so a prose save still works
  NEWREFS="$(jq -c --argjson s "$(jq -c '[.blocked_by[]?]' <<<"$CARD")" \
    'if type == "array" then map(. as $x | select($s | index([$x]) | not)) else . end' <<<"$BLOCKED")"
  fl_check_blocked_by "$N" "$NEWREFS"
fi
SET_BODY=0; [ -z "$BODY_FILE" ] || SET_BODY=1
if jq -e --argjson c "$CARD" 'type == "array" and index("needs-human-qa") != null
    and (($c.labels // []) | index("needs-human-qa") == null)' >/dev/null 2>&1 <<<"$LABELS"; then
  if [ "$SET_BODY" = 1 ]; then
    BODY="$(cat "$BODYTMP"; printf x)"
  else
    BODY="$(jq -j '.body // ""' <<<"$CARD"; printf x)"
  fi
  BODY="${BODY%x}"
  NEWBODY="$(fl_add_qa_section "$BODY"; printf x)"; NEWBODY="${NEWBODY%x}"
  if [ "$NEWBODY" != "$BODY" ]; then
    printf '%s' "$NEWBODY" > "$BODYTMP" || fb_die 1 "cannot update card #$N"
    SET_BODY=1
  fi
fi
# A changed acceptance or Scope section re-stamps the card, unless the supervisor edits it or an epic's
# record marked it for a recheck (premise_recheck true)
PREM=null
if [ "${FLEET_BOARD_ACTOR:-}" != supervisor ] && [ "$(jq -r '.premise_recheck == true' <<<"$CARD")" != true ]; then
  CHANGED=0
  if [ "$ACC" != null ] && ! jq -e --argjson a "$ACC" '(.acceptance // []) == $a' >/dev/null 2>&1 <<<"$CARD"; then CHANGED=1; fi
  if [ "$SET_BODY" = 1 ]; then
    OLDSCOPE="$(fl_scope_text "$(jq -j '.body // ""' <<<"$CARD")")"
    NEWSCOPE="$(fl_scope_text "$(cat "$BODYTMP")")"
    [ "$OLDSCOPE" = "$NEWSCOPE" ] || CHANGED=1
  fi
  [ "$CHANGED" = 0 ] || PREM="$(fl_premise_json edit)"
fi
jq --rawfile t "${TITLE_FILE:-/dev/null}" --rawfile b "$BODYTMP" \
  --arg title_file "$TITLE_FILE" --argjson set_body "$SET_BODY" \
  --argjson l "$LABELS" --argjson acc "$ACC" --argjson blk "$BLOCKED" \
  --argjson pr_set "$PR_SET" --arg pr "$PR_URL" --argjson repo_set "$REPO_SET" --arg repo "$REPO_VAL" --arg now "$(fl_now)" --argjson prem "$PREM" \
  --argjson epic_set "$EPIC_SET" --arg epic "$EPIC_VAL" --argjson samples "$SAMPLES" --argjson epic_changed "$EPIC_CHANGED" '
  (if $prem != null then .premise = $prem | del(.premise_recheck) else . end)
  | (if $title_file != "" then .title = ($t | sub("\n+$"; "")) else . end)
  | (if $set_body == 1 then .body = $b else . end)
  | (if $l != null then .labels = $l else . end)
  | (if $acc != null then .acceptance = $acc else . end)
  | (if $blk != null then .blocked_by = $blk else . end)
  | (if $pr_set == 1 then (if $pr == "" then .pr_url = null | .pr_url_source = null else .pr_url = $pr | .pr_url_source = "person" end) else . end)
  | (if $repo_set == 1 then (if $repo == "" then del(.repo) else .repo = $repo end) else . end)
  | (if $epic_set == 1 then (if $epic == "" then del(.epic) else .epic = ($epic | tonumber) end) else . end)
  | (if $epic_changed == 1 then del(.samples) else . end)
  | (if $samples != null then (if ($samples | length) == 0 then del(.samples) else .samples = $samples end) else . end)
  | .updated_at = $now' <<<"$CARD" > "$TMP" \
  || fb_die 1 "cannot update card #$N"
fl_write_card "$N" "$TMP" || exit 1
