#!/usr/bin/env bash
# create.sh <title> <body-file> [--label L]... [--state S] [--acceptance-file F] [--blocked-by N]... [--repo R] [--epic ID] [--sample SID]... [--followup-file F]
# A body that carries "## Acceptance" / "## Depends on" sections is split into
# the card fields; --acceptance-file and --blocked-by, when given, win over it.
set -uo pipefail
. "$FLEET_SCRIPTS/board-lib.sh"
. "$FLEET_SCRIPTS/adapters/local/local-lib.sh"

TITLE="$1"
BODY_FILE="$2"
shift 2
labels=()
blocked=()
STATE="${FB_CREATE_STATE:-backlog}"
ACC_FILE=""
REPO=""
FU_FILE=""
EPIC_SET=0
EPIC=""
samples=()
while [ $# -gt 0 ]; do
  case "$1" in
    --label) labels+=("$2"); shift 2 ;;
    --state) STATE="$2"; shift 2 ;;
    --acceptance-file) ACC_FILE="$2"; shift 2 ;;
    --blocked-by) blocked+=("$2"); shift 2 ;;
    --followup-file) [ $# -ge 2 ] || fb_die 2 "create.sh: --followup-file needs a value"; FU_FILE="$2"; shift 2 ;;
    --repo) [ $# -ge 2 ] || fb_die 2 "create.sh: --repo needs a value"; REPO="$2"; shift 2 ;;
    --epic) [ $# -ge 2 ] || fb_die 2 "create.sh: --epic needs a value"; EPIC_SET=1; EPIC="$2"; shift 2 ;;
    --sample) [ $# -ge 2 ] || fb_die 2 "create.sh: --sample needs a value"; samples+=("$2"); shift 2 ;;
    *) fb_die 2 "create.sh: unknown argument: $1" ;;
  esac
done
[ -z "$ACC_FILE" ] || [ -f "$ACC_FILE" ] || fb_die 2 "file not found: $ACC_FILE"
# the follow-up record a card filed by a role carries; it must be one JSON object
FOLLOWUP=null
if [ -n "$FU_FILE" ]; then
  [ -f "$FU_FILE" ] || fb_die 2 "file not found: $FU_FILE"
  FOLLOWUP="$(jq -c 'if type == "object" then . else error("not an object") end' "$FU_FILE" 2>/dev/null)" \
    || fb_die 2 "$FU_FILE does not hold one JSON object"
fi

fl_require_store
fl_check_repo "$REPO"
. "$FLEET_SCRIPTS/adapters/local/epic-lib.sh"
# an explicit --epic must name an epic: an empty value is a mistake, not "none"
[ "$EPIC_SET" = 0 ] || [ -n "$EPIC" ] || fb_die 2 "epic must be a positive integer, got: "
fl_check_epic "$EPIC"
SAMPLES='[]'
[ ${#samples[@]} -eq 0 ] || SAMPLES="$(jq -nc '$ARGS.positional | reduce .[] as $s ([]; if index([$s]) then . else . + [$s] end)' --args "${samples[@]}")"
fl_check_samples "$EPIC" "$SAMPLES"
SPLIT="$(fl_split_body "$BODY_FILE")" || exit 1
fl_check_bad_deps "$SPLIT"
if [ -n "$ACC_FILE" ]; then ACC="$(fl_acceptance_json "$ACC_FILE")" || exit 1; else ACC="$(jq -c .acceptance <<<"$SPLIT")"; fi
if [ ${#blocked[@]} -gt 0 ]; then
  BLOCKED="$(jq -nc '$ARGS.positional | map(tonumber? // .)' --args "${blocked[@]}" | fl_uniq_json)"
else
  BLOCKED="$(jq -c .blocked_by <<<"$SPLIT")"
fi
# Refuse before a number is spent: the number about to be allocated is the card itself.
NEXT="$(tr -d '[:space:]' < "$(fl_dir)/next" 2>/dev/null)"
fl_check_blocked_by "$NEXT" "$BLOCKED"

N="$(fl_next_number)" || exit 1
fb_lock "$N"
TMP="$(mktemp)" || fb_die 1 "cannot create a temporary file"
BODYTMP="$(mktemp)" || fb_die 1 "cannot create a temporary file"
trap 'rm -f "$TMP" "$BODYTMP"; fb_lock_release "$FB_LOCK"' EXIT
fl_check_blocked_by "$N" "$BLOCKED"
fl_fold_outside "$SPLIT" "#$N" > "$BODYTMP" || exit 1
for l in ${labels[@]+"${labels[@]}"}; do
  if [ "$l" = needs-human-qa ]; then
    QB="$(cat "$BODYTMP"; printf x)"; QB="${QB%x}"
    fl_add_qa_section "$QB" > "$BODYTMP" || exit 1
    break
  fi
done
# A card created into Ready needs Scope paths, as a move from Backlog does; without them it lands in
# Backlog (the planner would hold it in Ready forever, and a person has to add the Scope either way)
if [ "$STATE" = ready ] && ! fb_card_has_scope_paths "$(cat "$BODYTMP")"; then
  echo "fleet-board: warning: card #$N has no Scope paths; created in backlog, not ready" >&2
  STATE=backlog
fi
LABELS_JSON="$(printf '%s\n' ${labels[@]+"${labels[@]}"} | jq -R . | jq -sc 'map(select(. != ""))')"
jq -n --argjson n "$N" --arg t "$TITLE" --rawfile b "$BODYTMP" \
  --arg s "$STATE" --argjson l "$LABELS_JSON" --arg now "$(fl_now)" \
  --argjson acc "$ACC" --argjson blk "$BLOCKED" --arg repo "$REPO" \
  --argjson prem "$(fl_premise_json create)" --argjson fu "$FOLLOWUP" --arg epic "$EPIC" --argjson samples "$SAMPLES" \
  '{number: $n, title: $t, body: $b, acceptance: $acc, blocked_by: $blk, pr_url: null, pr_url_source: null,
    state: $s, labels: $l, next_comment_id: 1, comments: [], created_at: $now, premise: $prem}
    + (if $repo == "" then {} else {repo: $repo} end)
    + (if $fu == null then {} else {followup: $fu} end)
    + (if $epic == "" then {} else {epic: ($epic | tonumber)} end)
    + (if ($samples | length) == 0 then {} else {samples: $samples} end)' > "$TMP" \
  || fb_die 1 "cannot build card #$N"
fl_write_card "$N" "$TMP" || exit 1
jq -nc --argjson n "$N" --arg u "$(fl_url "$N")" '{number: $n, url: $u}'
