#!/usr/bin/env bash
# Epic store helpers for the local card store. Source after local-lib.sh, once the
# config is loaded. An epic is <board.dir>/epics/<id>/epic.json, with design.md and
# log.jsonl beside it; <board.dir>/epics/next holds the next id. A store with no
# epics/ directory has no epics.

fl_epics_dir() { printf '%s/epics\n' "$(fl_dir)"; }
fl_epic_dir() { printf '%s/%s\n' "$(fl_epics_dir)" "$1"; }

# fl_epic_shape_ok <id> <file>: true only when the file holds exactly one JSON value, an
# object with that integer id, state open or closed, a string title and intent, a
# non-negative integer design_rev and an attention array.
fl_epic_shape_ok() {
  jq -s -e --argjson n "$1" 'length == 1 and (.[0] | type == "object" and .id == $n
    and (.state == "open" or .state == "closed")
    and (.title | type) == "string" and (.intent | type) == "string"
    and (.design_rev | type) == "number" and .design_rev >= 0 and .design_rev == (.design_rev | floor)
    and (.attention | type) == "array")' "$2" >/dev/null 2>&1
}

# fl_epic_exists <id>: true only for a folder whose epic.json has the shape above.
fl_epic_exists() {
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
  fl_epic_shape_ok "$1" "$(fl_epic_dir "$1")/epic.json"
}

# fl_check_epic <id|"">: exit 2 unless the value is empty or a positive integer naming an epic
# that exists (fl_epic_exists).
fl_check_epic() {
  [ -n "$1" ] || return 0
  case "$1" in *[!0-9]*|0*) fb_die 2 "epic must be a positive integer, got: $1" ;; esac
  fl_epic_exists "$1" || fb_die 2 "epic E$1 does not exist"
}

# fl_check_samples <epic|""> <samples-json>: exit 2 unless the value is a JSON array of strings and every
# one is a chosen sample of the epic (<epic dir>/samples/<sid>/meta.json holds chosen true). Any sample on a
# card with no epic is refused. An empty list always passes.
fl_check_samples() {
  local epic="$1" list="$2" sid
  jq -e 'type == "array" and all(.[]; type == "string")' >/dev/null 2>&1 <<<"$list" \
    || fb_die 2 "samples must be a JSON array of strings"
  jq -e 'length == 0' >/dev/null <<<"$list" && return 0
  [ -n "$epic" ] || fb_die 2 "a sample needs a card with an epic; this card has none"
  while IFS= read -r sid; do
    case "$sid" in s[0-9]*) ;; *) fb_die 2 "sample $sid is not a chosen sample of E$epic" ;; esac
    case "${sid#s}" in *[!0-9]*) fb_die 2 "sample $sid is not a chosen sample of E$epic" ;; esac
    jq -e '.chosen == true' "$(fl_epic_dir "$epic")/samples/$sid/meta.json" >/dev/null 2>&1 \
      || fb_die 2 "sample $sid is not a chosen sample of E$epic"
  done < <(jq -r '.[]' <<<"$list")
}

# fl_next_epic_id: allocates and prints the next epic id under <epics dir>/.next.lock.
# The first call makes epics/ and epics/next.
fl_next_epic_id() {
  local d f lock n
  d="$(fl_epics_dir)"; f="$d/next"; lock="$d/.next.lock"
  mkdir -p "$d" || fb_die 1 "cannot create $d"
  fb_lock_acquire "$lock" "${FLEET_BOARD_LOCK_WAIT:-30}"
  if [ -f "$f" ]; then
    n="$(tr -d '[:space:]' < "$f" 2>/dev/null)"
    case "$n" in
      ''|*[!0-9]*|0|0[0-9]*) fb_lock_release "$lock"; fb_die 1 "$f is not a positive integer: '$n'" ;;
    esac
  else
    n=1
  fi
  # a stale counter skips past any folder that already exists
  while [ -e "$d/$n" ]; do n=$((n + 1)); done
  if ! mkdir "$d/$n" 2>/dev/null \
     || ! printf '%s\n' $((n + 1)) > "$f.tmp.$$" || ! mv -f "$f.tmp.$$" "$f"; then
    rm -f "$f.tmp.$$"; fb_lock_release "$lock"; fb_die 1 "cannot allocate an epic id in $d"
  fi
  fb_lock_release "$lock"
  printf '%s\n' "$n"
}

# fl_epic_lock <id>: takes <epics dir>/.<id>.lock and sets FB_EPIC_LOCK. The caller
# releases it in its EXIT trap: fb_lock_release "$FB_EPIC_LOCK".
fl_epic_lock() {
  local d; d="$(fl_epics_dir)"
  mkdir -p "$d" || fb_die 1 "cannot create $d"
  FB_EPIC_LOCK="$d/.$1.lock"
  fb_lock_acquire "$FB_EPIC_LOCK" "${FLEET_BOARD_LOCK_WAIT:-30}"
}

# fl_write_epic <id> <json-file>: atomic replace of the epic's epic.json.
fl_write_epic() {
  local dir tmp
  fl_epic_shape_ok "$1" "$2" \
    || fb_die 1 "refusing to write epic E$1: the new content is not one epic object with id $1; the stored epic is unchanged"
  dir="$(fl_epic_dir "$1")"; mkdir -p "$dir" || fb_die 1 "cannot create $dir"
  tmp="$(mktemp "$dir/.tmp.XXXXXX")" || fb_die 1 "cannot write a temporary file in $dir"
  if ! cat "$2" > "$tmp"; then rm -f "$tmp"; fb_die 1 "cannot write epic E$1"; fi
  mv -f "$tmp" "$dir/epic.json" || { rm -f "$tmp"; fb_die 1 "cannot write epic E$1"; }
}
