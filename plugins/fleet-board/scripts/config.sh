#!/usr/bin/env bash
# config.sh - Configuration reader for fleet-board
#
# Reads and validates .fleet-board.yml, merges with defaults, and outputs configuration.
# Finds the config file in this order:
#   1. $FLEET_BOARD_CONFIG (if set)
#   2. <git-root>/.fleet-board.yml (where git-root is from git rev-parse --show-toplevel)
#   3. <main-worktree-root>/.fleet-board.yml (for linked worktrees)
# If DIR is not in a git repo, uses DIR as the root.
#
# Usage: config.sh [--dir DIR] [--check] [KEY]
#
# Exit codes:
#   0 - successful read/validation
#   2 - usage error (bad flag or KEY lookup error)
#   3 - config file not found
#   4 - YAML parse error, or YAML outside the supported subset (see yaml.jq)
#   5 - validation error (invalid values)

set -uo pipefail
# With CDPATH exported, a relative cd can land in a CDPATH directory and echo
# its path, which $(cd ... && pwd) would capture as a second line.
unset CDPATH

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/board-lib.sh" # fb_git_common_dir only; config.sh never calls fb_load_config

# Parse flags
DIR="${PWD}"
CHECK=0
KEY=""

while [ $# -gt 0 ]; do
  case "$1" in
    --dir)
      if [ $# -lt 2 ]; then echo "usage: config.sh [--dir DIR] [--check] [KEY]" >&2; exit 2; fi
      DIR="$2"
      shift 2
      ;;
    --check)
      CHECK=1
      shift
      ;;
    -*)
      echo "usage: config.sh [--dir DIR] [--check] [KEY]" >&2
      exit 2
      ;;
    *)
      KEY="$1"
      shift
      ;;
  esac
done

# Resolve FILE
FILE=""
SEARCH_PATH=""

if [ -n "${FLEET_BOARD_CONFIG:-}" ]; then
  FILE="$FLEET_BOARD_CONFIG"
  SEARCH_PATH="$FLEET_BOARD_CONFIG"
else
  # Try to find the git root first
  TOPLEVEL="$(git -C "$DIR" rev-parse --show-toplevel 2>/dev/null)" || TOPLEVEL=""

  if [ -z "$TOPLEVEL" ]; then
    # Not in a git repo - use DIR as toplevel
    TOPLEVEL="$DIR"
  fi

  if [ -f "$TOPLEVEL/.fleet-board.yml" ]; then
    FILE="$TOPLEVEL/.fleet-board.yml"
  else
    # Try main worktree root
    COMMON_DIR="$(fb_git_common_dir "$TOPLEVEL")" || COMMON_DIR=""
    if [ -n "$COMMON_DIR" ]; then
      MAIN_ROOT="$(dirname "$COMMON_DIR")"
      if [ -f "$MAIN_ROOT/.fleet-board.yml" ]; then
        FILE="$MAIN_ROOT/.fleet-board.yml"
      fi
    fi
    SEARCH_PATH="$TOPLEVEL/.fleet-board.yml"
  fi
fi

# Check if file exists
if [ -z "$FILE" ] || [ ! -f "$FILE" ]; then
  echo "config.sh: no .fleet-board.yml at $SEARCH_PATH" >&2
  exit 3
fi

# Parse YAML to JSON with the bundled parser (scripts/yaml.jq), so jq is the
# only tool needed. It reads the subset a config uses and names the line of
# anything outside it.
PARSE_ERR="$(mktemp)" || exit 4
PARSED="$(jq -Rsc -f "$HERE/yaml.jq" "$FILE" 2>"$PARSE_ERR")" || {
  echo "config.sh: $FILE: $(sed -e 's/^jq: error (at [^)]*): //' "$PARSE_ERR" | head -3 | tr '\n' ' ' | sed -e 's/ $//')" >&2
  rm -f "$PARSE_ERR"
  exit 4
}
rm -f "$PARSE_ERR"

# An empty file or a comment-only file is an empty config; any other non-map top level is an error
case "$(printf '%s' "$PARSED" | jq -r 'type')" in
  null) PARSED='{}' ;;
  object) ;;
  *) echo "config.sh: $FILE: the top level must be a map" >&2; exit 4 ;;
esac

# The board is always local: the keys that chose a GitHub backend are gone.
REMOVED="$(jq -r '(.board // {}) as $b | if ($b | type) == "object" then (["backend", "project_number", "project_owner"][] | select(. as $k | $b | has($k))) else empty end' <<<"$PARSED")"
if [ -n "$REMOVED" ]; then
  while IFS= read -r k; do
    echo "config.sh: invalid config: board.$k is no longer a setting: the board is now always local. Delete it from $FILE; to move an existing GitHub board onto the local store, run scripts/import-github.sh" >&2
  done <<<"$REMOVED"
  exit 5
fi

# The tick system is gone: the keys only its wrapper and manager read are refused.
REMOVED="$(jq -r '
  ((.limits // {}) as $l | if ($l | type) == "object" then (["max_cost_usd", "tick_interval", "min_tick_gap", "max_consecutive_failures"][] | select(. as $k | $l | has($k)) | "limits.\(.)") else empty end),
  ((.models // {}) as $m | if ($m | type) == "object" and ($m | has("manager")) then "models.manager" else empty end)' <<<"$PARSED")"
if [ -n "$REMOVED" ]; then
  while IFS= read -r k; do
    echo "config.sh: invalid config: $k is no longer a setting: the tick system is gone and the supervisor (scripts/supervisor.sh) does not read it. Delete it from $FILE" >&2
  done <<<"$REMOVED"
  exit 5
fi

# planner.* became architect.*: read a planner key when its architect key is absent, one warning each.
FALLEN=""
for k in persona persona_append provider model; do
  if [ "$(jq -r --arg k "$k" '(.planner | type) == "object" and (.planner | has($k)) and ((.architect | type) != "object" or (.architect | has($k) | not))' <<<"$PARSED")" = true ]; then
    echo "fleet-board: warning: planner.$k is now architect.$k" >&2
    FALLEN="$FALLEN $k"
    PARSED="$(jq -c --arg k "$k" '.architect = (if (.architect | type) == "object" then .architect else {} end) | .architect[$k] = .planner[$k]' <<<"$PARSED")"
  fi
done
PARSED="$(jq -c 'if (.planner | type) == "object" then del(.planner) else . end' <<<"$PARSED")"

# Merge with defaults
MERGED="$(jq -c -n --slurpfile d "$HERE/config-defaults.json" '$d[0] * input' <(echo "$PARSED"))" || {
  echo "config.sh: invalid config: failed to merge with defaults" >&2
  exit 5
}

# Built-in review stages: every project gets them. A project stage of the same
# name replaces the built-in; a stage entry with enabled: false removes it (and
# is itself dropped). Anything but a list is left for validation to name.
BUILTIN_STAGES='
  # With a provider reviewer an agent stage has no model to inherit, so the
  # built-ins carry the agents'"'"' own model.
  .builtin_stages as $b | del(.builtin_stages)
  | (if (.models | if type == "object" then .reviewer else null end | type) == "object" then "sonnet" else null end) as $m
  | ($b | map(if $m != null then . + {model: $m} else . end)) as $b
  | if (.review | type) == "object" and (.review.stages | type) == "array" then
      .review.stages as $u
      | .review.stages = (
          [$u[] | select((type == "object" and .enabled == false) | not)]
          + [$b[] | . as $s | select(([$u[] | select(type == "object") | .name] | index($s.name)) == null)])
    else . end
'
MERGED="$(jq -c "$BUILTIN_STAGES" <<<"$MERGED")" || {
  echo "config.sh: invalid config: failed to add built-in review stages" >&2
  exit 5
}

# Fill each review stage's defaults so no reader re-derives them. A stage that is
# not an object is left as it is, for validation to name.
STAGE_DEFAULTS='
  . as $root
  | if (.review | type) == "object" and (.review.stages | type) == "array" then
      .review.stages |= map(
        if type == "object" then
          . as $s | {
            name: $s.name,
            agent: ($s.agent // null),
            provider: ($s.provider // null),
            model: (if $s | has("model") then $s.model
                    elif ($s.provider // null) != null or ($root.models | objects | .reviewer | type) == "object" then null
                    else $root.models.reviewer end),
            paths: (if $s | has("paths") then $s.paths else [] end),
            label: (if $s | has("label") then $s.label
                    elif ($s.name | type) == "string" then "needs-\($s.name)-review"
                    else null end),
            advisory: (if $s | has("advisory") then $s.advisory else false end),
            max_rounds: (if $s | has("max_rounds") then $s.max_rounds else $root.review.max_rounds end),
            required_passes: (if $s | has("required_passes") then $s.required_passes else 1 end),
            brief: (if $s | has("brief") then $s.brief else null end),
            timeout: ($s.timeout // 600),
            max_output_tokens: ($s.max_output_tokens // 16000),
            max_diff_bytes: ($s.max_diff_bytes // 400000)
          } + (if $s | has("default") then {default: $s.default} else {} end)
            + (if $s | has("enabled") then {enabled: $s.enabled} else {} end)
        else . end)
    else . end
'
MERGED="$(jq -c "$STAGE_DEFAULTS" <<<"$MERGED")" || {
  echo "config.sh: invalid config: failed to fill review stage defaults" >&2
  exit 5
}

# Fill the providers map: an entry for every provider a stage names (a built-in
# preset) and every provider the file defines, the preset under the file's keys.
# A non-object entry is left as it is, for validation to name.
PROVIDER_DEFAULTS='
  def stage_providers:
    if (.review | type) == "object" and (.review.stages | type) == "array"
    then [.review.stages[] | select(type == "object") | .provider | select(type == "string")]
    else [] end;
  if (.models | type) == "object" and (.models.reviewer | type) == "object" then
    # Tokens only: an old models.reviewer.price is dropped, never read.
    .models.reviewer |= (del(.price) | if has("timeout") then . else .timeout = 1500 end)
  else . end
  | . as $root
  | $presets[0] as $p
  | if (.providers | type) == "object" then
      .providers = (
        ([($root.providers | keys[]), ($root | (stage_providers[], (.models | objects | .reviewer | objects | .provider | strings), (.implementor | objects | .provider | strings)) | . as $sp | select($p | has($sp)))] | unique)
        | map(. as $n | ($root.providers[$n]) as $u
            | {key: $n,
               value: (if $u != null and ($u | type) != "object" then $u
                       else {base_url: null, api_key_env: null, max_tokens_param: "max_completion_tokens"}
                            * ($p[$n] // {}) * ($u // {}) end)})
        | from_entries)
    else . end
'
MERGED="$(jq -c --slurpfile presets "$HERE/providers/presets.json" "$PROVIDER_DEFAULTS" <<<"$MERGED")" || {
  echo "config.sh: invalid config: failed to fill providers" >&2
  exit 5
}

# Validate config
VALIDATION_SCRIPT='
  def stage_providers:
    if (.review | type) == "object" and (.review.stages | type) == "array"
    then [.review.stages[] | select(type == "object") | .provider | select(type == "string")]
    else [] end;
  def stage_names:
    if (.review | type) == "object" and (.review.stages | type) == "array"
    then [.review.stages[] | select(type == "object") | .name | select(type == "string")]
    else [] end;
  def errors:
    [
      (("board", "commands", "worktrees", "merge", "implementor", "review", "models", "limits", "headless", "supervisor") as $s
        | if (.[$s] | type) != "object" then "\($s) must be an object" else empty end),
      (("test_paths", "human_qa_paths") as $s
        | if (.[$s] | type) != "array" then "\($s) must be a list" else empty end),
      (if (.board | type) == "object" then
        (if (.board.states | type) != "object" then "board.states must be a map" else empty end)
      else empty end),
      (if (.board | type) == "object" then
        (if (.board.repo | type) != "string" or (.board.repo | test("^[^/ ]+/[^/ ]+$") | not) then "board.repo must match ^[^/ ]+/[^/ ]+$" else empty end)
      else empty end),
      (if (.board | type) == "object" then
        (if (.board.repos | type) != "array" then "board.repos must be a list"
         else
          (.board.repo as $home | .board.repos
            | (to_entries[] | . as $e | $e.key as $i | $e.value as $r
                | if ($r | type) != "object" then "board.repos[\($i)] must be an object with repo and path"
                  else
                    (if ($r.repo | type) != "string" or ($r.repo | test("^[^/ ]+/[^/ ]+$") | not) then "board.repos[\($i)].repo must match ^[^/ ]+/[^/ ]+$"
                     elif ($home | type) == "string" and ($r.repo | ascii_downcase) == ($home | ascii_downcase) then "board.repos[\($i)].repo must differ from board.repo"
                     else empty end),
                    (if ($r.path | type) != "string" or $r.path == "" then "board.repos[\($i)].path is required"
                     elif ($r.path | startswith("/") | not) then "board.repos[\($i)].path must be absolute"
                     elif ($r.path | split("/") | index("..") != null) then "board.repos[\($i)].path must not contain a .. segment"
                     else empty end)
                  end),
              ([.[] | select(type == "object") | .repo | strings | ascii_downcase] | group_by(.) | .[] | select(length > 1) | "board.repos names \(.[0]) more than once"))
         end)
      else empty end),
      (if (.board | type) == "object" and (.board.states | type) == "object" then
        (stage_names as $names
          | .board.states | to_entries | map(
              if (.key | test("^(backlog|ready|in_progress|in_review|merging|human_qa|blocked|done|wont_do)$")) then empty
              elif (.key | startswith("review_")) then (.key | ltrimstr("review_")) as $n |
                empty
              else "board.states key \(.key) is not canonical" end)[])
      else empty end),
      (if (.review | type) == "object" then
        (if (.review.stages | type) != "array" then "review.stages must be a list"
         else
          (.review.stages as $stages | .providers as $provs | (.models | if type == "object" then .reviewer | type else "null" end) as $reviewer_type | $stages | to_entries[] | . as $e | $e.key as $i | $e.value as $s
            | if ($s | type) != "object" then "review.stages[\($i)] must be an object"
              else
                (if ($s.name | type) != "string" or ($s.name | test("^[a-z][a-z0-9_]*$") | not) then "review.stages[\($i)].name must match ^[a-z][a-z0-9_]*$"
                 elif (($stages[0:$i] | map(select(type == "object") | .name)) | index($s.name)) != null then "review.stages[\($i)].name \($s.name) is not unique"
                 else empty end),
                (if ($s.agent == null) == ($s.provider == null) then "review.stages[\($i)] must set exactly one of agent and provider" else empty end),
                (if $s.provider == null and $s.agent != null and (($s.agent | type) != "string" or ($s.agent | test("^[A-Za-z0-9_-]+(:[A-Za-z0-9_-]+)?$") | not)) then "review.stages[\($i)].agent must match ^[A-Za-z0-9_-]+(:[A-Za-z0-9_-]+)?$" else empty end),
                (if $s.provider != null then
                  (if ($s.provider | type) != "string" or ($s.provider | test("^[a-z][a-z0-9_-]*$") | not) then "review.stages[\($i)].provider must match ^[a-z][a-z0-9_-]*$"
                   elif (($presets[0] | has($s.provider)) or (($provs | type) == "object" and ($provs | has($s.provider)))) | not then "review.stages[\($i)].provider \($s.provider) names no provider"
                   else empty end)
                else empty end),
                (if $s.provider != null and $s.model == null then "review.stages[\($i)].model must be set when provider is set"
                 elif $s.provider == null and $s.model == null and $reviewer_type == "object" then "review.stages[\($i)].model must be set when models.reviewer is a provider"
                 elif ($s.model | type) != "string" or $s.model == "" then "review.stages[\($i)].model must be a non-empty string" else empty end),
                (("timeout", "max_output_tokens", "max_diff_bytes") as $k
                  | if ($s[$k] | type) != "number" or ($s[$k] | floor) != $s[$k] or $s[$k] <= 0 then "review.stages[\($i)].\($k) must be a positive integer" else empty end),
                (if ($s.paths | type) != "array" or ($s.paths | map(type != "string" or . == "") | any) then "review.stages[\($i)].paths must be a list of non-empty strings" else empty end),
                (if ($s.label | type) != "string" or $s.label == "" or $s.label == "needs-human-qa" or $s.label == "needs-manual-step"
                      or (($stages[0:$i] | map(select(type == "object") | .label)) | index($s.label)) != null
                 then "review.stages[\($i)].label must be a non-empty string" else empty end),
                (if ($s | has("default")) and ($s.default | type) != "boolean" then "review.stages[\($i)].default must be boolean" else empty end),
                (if ($s | has("enabled")) and ($s.enabled | type) != "boolean" then "review.stages[\($i)].enabled must be boolean" else empty end),
                (if ($s.advisory | type) != "boolean" then "review.stages[\($i)].advisory must be boolean" else empty end),
                (if ($s.max_rounds | type) != "number" or ($s.max_rounds | floor) != $s.max_rounds or $s.max_rounds <= 0 then "review.stages[\($i)].max_rounds must be a positive integer" else empty end),
                (if ($s.required_passes | type) != "number" or ($s.required_passes | floor) != $s.required_passes or $s.required_passes < 1 or $s.required_passes > 5 then "review.stages[\($i)].required_passes must be an integer from 1 to 5" else empty end),
                (if ($s.brief | type) != "null" and ($s.brief | type) != "string" then "review.stages[\($i)].brief must be a string" else empty end)
              end)
         end)
      else empty end),
      (if (.providers | type) != "object" then "providers must be an object"
       else
        (stage_providers as $staged | .providers | to_entries[] | . as $e | $e.key as $n | $e.value as $v
          | if ($n | test("^[a-z][a-z0-9_-]*$") | not) then "providers.\($n) name must match ^[a-z][a-z0-9_-]*$"
            elif ($v | type) != "object" then "providers.\($n) must be an object"
            else
              (("api_key", "key", "token", "secret") as $k
                | if $v | has($k) then "providers.\($n).\($k) is not allowed; name an environment variable in api_key_env" else empty end),
              (if $v | has("review_command") then
                (if ($v.review_command | type) != "string" or ($v.review_command | contains("{dir}") | not)
                 then "providers.\($n).review_command must contain {dir}" else empty end),
                (("--dangerously-bypass-approvals-and-sandbox", "danger-full-access", "--dangerously-bypass-hook-trust") as $flag
                 | if ($v.review_command | type) == "string" and ($v.review_command | contains($flag))
                   then "providers.\($n).review_command must not contain \($flag)" else empty end),
                (if $v.base_url != null then "providers.\($n) sets both review_command and base_url" else empty end)
              else empty end),
              # A review stage calls base_url or command, never review_command.
              (if ($v | has("review_command")) and $v.base_url == null and ($v | has("command") | not) and ($staged | index($n)) != null
               then "providers.\($n) is named by a review stage and needs base_url or command" else empty end),
              (if ($v | has("implement_command")) and (($v.implement_command | type) != "string" or $v.implement_command == "")
               then "providers.\($n).implement_command must be a non-empty string" else empty end),
              (if $v | has("command") then
                (if ($v.command | type) != "string" or $v.command == "" then "providers.\($n).command must be a non-empty string" else empty end),
                (if $v.base_url != null then "providers.\($n) sets both command and base_url" else empty end),
                (if $v.api_key_env != null then "providers.\($n).api_key_env must be null when command is set" else empty end)
              # An implementor-only entry needs no chat API settings, but a
              # review stage naming it calls that API, so it is checked then.
              elif (($v | has("review_command")) or (($v | has("implement_command")) and $v.base_url == null and ($staged | index($n) | not))) | not then
                # The authority (after the scheme, up to the first / ? # or end)
                # must hold no userinfo ("localhost:@evil.example" is a request to
                # evil.example). A plain-http host must itself be loopback, with
                # an optional numeric port.
                ((($v.base_url | type) == "string" and ($v.base_url | test("^[A-Za-z][A-Za-z0-9+.-]*://[^/?#]*@"))) as $userinfo
                  | (($v.base_url | type) == "string" and ($userinfo | not)
                     and ($v.base_url | test("^(https://[^/?#]|http://(localhost|127\\.0\\.0\\.1|\\[::1\\])(:[0-9]+)?(/|$))"))) as $url_ok
                  | (if $userinfo then "providers.\($n).base_url must not contain userinfo"
                     elif $url_ok | not then "providers.\($n).base_url must start with https:// or a loopback http:// address" else empty end),
                    (if $v.api_key_env == null then
                      (if ($url_ok and ($v.base_url | startswith("http://"))) | not then "providers.\($n).api_key_env may be null only for a loopback base_url" else empty end)
                     elif ($v.api_key_env | type) != "string" or ($v.api_key_env | test("^[A-Z_][A-Z0-9_]*$") | not) then "providers.\($n).api_key_env must match ^[A-Z_][A-Z0-9_]*$"
                     else empty end)),
                (if $v.max_tokens_param != "max_tokens" and $v.max_tokens_param != "max_completion_tokens" then "providers.\($n).max_tokens_param must be max_tokens or max_completion_tokens" else empty end)
              else empty end)
            end)
       end),
      (if (.supervisor | type) == "object" then
        . as $root | .supervisor as $sup |
        (("reconcile_interval_seconds", "progress_timeout_seconds", "attempt_timeout_seconds", "shutdown_grace_seconds", "retry_backoff_seconds", "aging_seconds") as $k
          | $sup[$k] as $v | if ($v | type) != "number" or ($v | floor) != $v or $v <= 0 then "supervisor.\($k) must be a positive integer" else empty end),
        (if ($sup.reconcile_interval_seconds | type) == "number" and ($sup.reconcile_interval_seconds | floor) == $sup.reconcile_interval_seconds and $sup.reconcile_interval_seconds > 0 and $sup.reconcile_interval_seconds < 10 then "supervisor.reconcile_interval_seconds must be at least 10 (the 10 second floor)" else empty end),
        (if ($sup.min_plan_gap_seconds | type) != "number" or ($sup.min_plan_gap_seconds | floor) != $sup.min_plan_gap_seconds or $sup.min_plan_gap_seconds < 0 then "supervisor.min_plan_gap_seconds must be a non-negative integer" else empty end),
        (if ($sup.session_log_days | type) != "number" or ($sup.session_log_days | floor) != $sup.session_log_days or $sup.session_log_days < 0 then "supervisor.session_log_days must be a non-negative integer" else empty end),
        (if ($sup.attempt_timeout_seconds | type) == "number" and ($sup.shutdown_grace_seconds | type) == "number" and $sup.attempt_timeout_seconds <= $sup.shutdown_grace_seconds then "supervisor.attempt_timeout_seconds must exceed shutdown_grace_seconds" else empty end),
        (if ($sup.provider_concurrency | type) != "object" then "supervisor.provider_concurrency must be an object"
         else $sup.provider_concurrency | to_entries[] | .key as $k | .value as $v |
           (if ($v | type) != "number" or ($v | floor) != $v or $v <= 0 then "supervisor.provider_concurrency.\($k) must be a positive integer" else empty end),
           (if $k != "claude" and (($root.providers | type) != "object" or ($root.providers | has($k) | not)) then "supervisor.provider_concurrency.\($k) names no provider" else empty end)
         end),
        # Path globs (path-glob.jq): checked on the text after `\` -> `/`, and again
        # cleaned (no leading ./, no trailing /) for the empty and wildcard-only rules
        (("scope_ignore", "version_files") as $k | $sup[$k] as $v
          | if ($v | type) != "array" then "supervisor.\($k) must be a list of strings"
            elif any($v[]; (type != "string") or . == "") then "supervisor.\($k) entries must be non-empty strings"
            elif any($v[]; gsub("\\\\"; "/") | sub("^(\\./)+"; "") | sub("/+$"; "") | . == "" or . == "." or test("^[*?/]+$"))
            then "supervisor.\($k) entries must name a path, not only wildcards or separators"
            elif any($v[]; gsub("\\\\"; "/") | startswith("/") or (split("/") | any(. == ".." or . == ".")))
            then "supervisor.\($k) entries must be repo-relative, without a leading / or .."
            else (first($v[] | select(. as $g | try (("" | test("\\A(?:" + ($g | pg_regex) + ")\\z")) | false) catch true)) // null) as $bad
              | if $bad != null then "supervisor.\($k) entry \($bad | tojson) is not a valid glob" else empty end
            end),
        (if ($sup.allow_api_key | type) != "boolean" then "supervisor.allow_api_key must be true or false" else empty end),
        (if ($sup.version_bump != "pr" and $sup.version_bump != "merge") then "supervisor.version_bump must be pr or merge" else empty end),
        # version_bump_paths: globs too, but "**" (every path) is its default, so wildcard-only entries are fine
        ($sup.version_bump_paths as $v
          | if ($v | type) != "array" then "supervisor.version_bump_paths must be a list of strings"
            elif any($v[]; (type != "string") or . == "") then "supervisor.version_bump_paths entries must be non-empty strings"
            elif any($v[]; gsub("\\\\"; "/") | startswith("/") or (split("/") | any(. == ".." or . == ".")))
            then "supervisor.version_bump_paths entries must be repo-relative, without a leading / or .."
            else (first($v[] | select(. as $g | try (("" | test("\\A(?:" + ($g | pg_regex) + ")\\z")) | false) catch true)) // null) as $bad
              | if $bad != null then "supervisor.version_bump_paths entry \($bad | tojson) is not a valid glob" else empty end
            end)
      else empty end),
      (if (.merge | type) == "object" then
        (if (.merge.policy | type) != "string" or (.merge.policy as $p | ($p == "human" or $p == "auto") | not) then "merge.policy must be human or auto" else empty end),
        (if (.merge.ignore_checks | type) != "array" then "merge.ignore_checks must be a list"
         elif any(.merge.ignore_checks[]; (type != "object")
              or ((.name | type) != "string" or .name == "") or ((.reason | type) != "string" or .reason == "")
              or ((.until | type) != "string" or ((try (.until | test("\\A[0-9]{4}-[0-9]{2}-[0-9]{2}\\z") and (strptime("%Y-%m-%d") | mktime | strftime("%Y-%m-%d")) == .) catch false) | not)))
         then "merge.ignore_checks entries need a non-empty name and reason and an until date (YYYY-MM-DD)"
         elif any(.merge.ignore_checks[]; has("pending") and ((.pending | type) != "boolean"))
         then "merge.ignore_checks pending must be true or false"
         else empty end),
        (if .merge.persona != null and ((.merge.persona | type) != "string" or .merge.persona == "" or (.merge.persona | startswith("/")) or (.merge.persona | split("/") | index("..") != null))
         then "merge.persona must be null or a non-empty relative path without .." else empty end),
        (if .merge.persona_append != null and (.merge.persona_append | type) != "string"
         then "merge.persona_append must be null or a string" else empty end)
      else empty end),
      (if (.implementor | type) == "object" then
        (if .implementor.persona != null and ((.implementor.persona | type) != "string" or .implementor.persona == "" or (.implementor.persona | startswith("/")) or (.implementor.persona | split("/") | index("..") != null))
         then "implementor.persona must be null or a non-empty relative path without .." else empty end),
        (if .implementor.persona_append != null and (.implementor.persona_append | type) != "string"
         then "implementor.persona_append must be null or a string" else empty end),
        (.implementor.provider as $p | (.providers | objects) as $provs
          | if ($p | type) != "string" then "implementor.provider must be claude or a provider name"
            elif $p == "claude" then empty
            elif (($presets[0] | has($p)) or ($provs | has($p))) | not then "implementor.provider \($p) names no provider"
            elif ($provs[$p] | objects | .implement_command) == null then "providers.\($p) has no implement_command"
            else empty end),
        (if .implementor.model != null and ((.implementor.model | type) != "string" or (.implementor.model | test("\\A[A-Za-z0-9][A-Za-z0-9._:/-]*\\z") | not))
         then "implementor.model must match ^[A-Za-z0-9][A-Za-z0-9._:/-]*$" else empty end)
      else empty end),
      (if (.review | type) == "object" then
        (if (.review.max_rounds | type) != "number" or (.review.max_rounds | floor) != .review.max_rounds or .review.max_rounds <= 0 then "review.max_rounds must be a positive integer" else empty end)
      else empty end),
      (if (.review | type) == "object" then
        (if (.review.mutation | type) != "boolean" then "review.mutation must be boolean" else empty end)
      else empty end),
      (if (.review | type) == "object" then
        (if (.review.verify_claim | type) != "boolean" then "review.verify_claim must be boolean" else empty end)
      else empty end),
      (if (.models | type) == "object" then
        (if (.models.escalate_after_rounds | type) != "number" or (.models.escalate_after_rounds | floor) != .models.escalate_after_rounds or .models.escalate_after_rounds <= 0 then "models.escalate_after_rounds must be a positive integer" else empty end)
      else empty end),
      (if (.models | type) == "object" then
        (if (.models.escalation | type) != "null" and ((.models.escalation | type) != "string" or .models.escalation == "") then "models.escalation must be null or a non-empty string" else empty end)
      else empty end),
      (if (.architect | type) == "object" then
        (if (.architect.provider | type) != "string" or (.architect.provider as $p | ($p == "claude" or $p == "codex") | not) then "architect.provider must be claude or codex" + (if ($fallen | index(" provider")) then " (set as planner.provider)" else "" end) else empty end),
        (if (.architect.model | type) != "null" and (.architect.model | type) != "string" then "architect.model must be a string or null" + (if ($fallen | index(" model")) then " (set as planner.model)" else "" end) else empty end),
        (if .architect.persona_append != null and (.architect.persona_append | type) != "string" then "architect.persona_append must be null or a string" else empty end)
      else empty end),
      (if (.followups | type) != "object" then "followups must be an object"
       elif (.followups.status | type) != "string" or (.followups.status as $s | ($s == "ready" or $s == "backlog") | not) then "followups.status must be ready or backlog"
       elif (.followups.auto_ready | type) != "string" or (.followups.auto_ready as $s | ($s == "bugs" or $s == "none") | not) then "followups.auto_ready must be bugs or none"
       elif (.followups.auto_ready_cap | type) != "number" or .followups.auto_ready_cap < 0 or .followups.auto_ready_cap != (.followups.auto_ready_cap | floor) then "followups.auto_ready_cap must be a non-negative integer" else empty end),
      (if (.after_merge | type) != "object" then "after_merge must be an object"
       elif (.after_merge.allow | type) != "array" or (.after_merge.allow | map(type != "string" or . == "") | any) then "after_merge.allow must be a list of non-empty strings"
       else empty end),
      (if (.stacking | type) != "object" then "stacking must be an object"
       elif (.stacking.enabled | type) != "boolean" then "stacking.enabled must be boolean" else empty end),
      (if (.premise_check | type) != "object" then "premise_check must be an object"
       elif (.premise_check.enabled | type) != "boolean" then "premise_check.enabled must be true or false" else empty end),
      (if (.epics | type) != "object" then "epics must be an object"
       elif (.epics.record | type) != "boolean" then "epics.record must be true or false" else empty end),
      (if (.worktrees | type) == "object" then
        (if (.worktrees.mutate_on_copy | type) != "boolean" then "worktrees.mutate_on_copy must be boolean" else empty end)
      else empty end),
      (if (.worktrees | type) == "object" then
        (if (.worktrees.dir | type) != "string" or .worktrees.dir == "" or (.worktrees.dir | startswith("/")) then "worktrees.dir must be a non-empty relative path" else empty end)
      else empty end),
      (if (.board | type) == "object" then
        (if (.board.dir | type) != "string" or .board.dir == "" or (.board.dir | startswith("/")) or (.board.dir | split("/") | index("..") != null) then "board.dir must be a non-empty relative path without .." else empty end)
      else empty end),
      (if (.board | type) == "object" then
        (if (.board.port | type) != "number" or (.board.port | floor) != .board.port or .board.port < 1024 or .board.port > 65535 then "board.port must be an integer between 1024 and 65535" else empty end)
      else empty end),
      (if (.board | type) == "object" then
        (if (.board.terminal_command | type) != "array" or (.board.terminal_command | map(type != "string") | any) then "board.terminal_command must be a list of strings"
         elif (.board.terminal_command | map(contains("{dir}")) | any | not) then "board.terminal_command must contain {dir}"
         else empty end)
      else empty end),
      (if (.board | type) == "object" then
        (if (.board.allowed_hosts | type) != "array" then "board.allowed_hosts must be a list of host names"
         elif (.board.allowed_hosts | map(type != "string" or . == "" or test("[/ *]")) | any) then "board.allowed_hosts entries must be non-empty strings without /, a space or *"
         else empty end)
      else empty end),
      (if (.board | type) == "object" then
        (if (.board.tailscale | type) != "object" or (.board.tailscale.allowed_logins | type) != "array" then "board.tailscale.allowed_logins must be a list of logins"
         elif (.board.tailscale.allowed_logins | map(type != "string" or . == "") | any) then "board.tailscale.allowed_logins entries must be non-empty strings"
         else empty end)
      else empty end),
      (if (.headless | type) == "object" then
        (if .headless.permission_mode == "bypassPermissions" then "headless.permission_mode bypassPermissions is refused: it runs every role with no permission checks; use one of auto, acceptEdits, default, plan"
         elif (.headless.permission_mode | type) != "string" or (.headless.permission_mode as $m | ["auto","acceptEdits","default","plan"] | index($m) | not) then "headless.permission_mode must be one of auto, acceptEdits, default, plan"
         else empty end)
      else empty end),
      (if (.models | type) == "object" then
        (("implementor", "fixer", "merger", "checker", "architect_record") as $r
          | if (.models[$r] | type) != "string" or .models[$r] == "" then "models.\($r) must be a non-empty string" else empty end),
        (.models.reviewer as $r
         | if ($r | type) == "object" then
             (if ($r.provider | type) != "string" or ((.providers | objects | has($r.provider)) // false | not)
              then "models.reviewer.provider \($r.provider) names no provider"
              elif (.providers[$r.provider].review_command | type) != "string"
              then "models.reviewer.provider \($r.provider) has no review_command" else empty end),
             (if ($r.model | type) != "string" or $r.model == "" then "models.reviewer.model must be a non-empty string" else empty end),
             (if ($r.timeout | type) != "number" or ($r.timeout | floor) != $r.timeout or $r.timeout < 1 or $r.timeout > 1500
              then "models.reviewer.timeout must be an integer from 1 to 1500" else empty end),
             (if (.models.escalation | type) != "string" or .models.escalation == ""
              then "models.escalation must be set when models.reviewer is a provider" else empty end)
           elif ($r | type) != "string" or $r == "" then "models.reviewer must be a non-empty string or an object"
           else empty end)
      else empty end),
      (if (.limits | type) == "object" then
        (("max_turns", "max_hours") as $k
          | if (.limits[$k] | type) != "number" or (.limits[$k] | floor) != .limits[$k] or .limits[$k] <= 0 then "limits.\($k) must be a positive integer" else empty end),
        (if (.limits.concurrency | type) != "number" or (.limits.concurrency | floor) != .limits.concurrency or .limits.concurrency <= 0 then "limits.concurrency must be a positive integer" else empty end),
        (if (.limits.max_tokens | type) != "number" or (.limits.max_tokens | floor) != .limits.max_tokens or .limits.max_tokens <= 0 then "limits.max_tokens must be a positive integer" else empty end),
        (if .limits.max_tokens_per_card == null then empty
         elif (.limits.max_tokens_per_card | type) != "number" or (.limits.max_tokens_per_card | floor) != .limits.max_tokens_per_card or .limits.max_tokens_per_card <= 0 then "limits.max_tokens_per_card must be null or a positive integer" else empty end),
        (("rate_limit_max_wait", "rate_limit_margin") as $k
          | if (.limits[$k] | type) != "number" or .limits[$k] < 0 then "limits.\($k) must be a non-negative number" else empty end)
      else empty end)
    ] | map(select(. != null))
  ;
  def warnings:
    (if (.providers | type) == "object" then
      ((stage_providers + [(.models | objects | .reviewer | objects | .provider | strings), (.implementor | objects | .provider | strings)]) as $used | [.providers | keys[] | select(. as $n | $used | index($n) | not) | "warning: providers.\(.) is not used by any stage"])
    else [] end)
    + (if (.board | type) == "object" and (.board.states | type) == "object"
       then [.board.states | keys[] | select(startswith("review_")) | "warning: board.states.\(.) is retired; the per-stage review columns no longer exist"]
       else [] end);
  (errors | .[]), (warnings | .[])
'

VALIDATION_ERRORS="$(echo "$MERGED" | jq -r --arg fallen "$FALLEN" --slurpfile presets "$HERE/providers/presets.json" "$(cat "$HERE/path-glob.jq")$VALIDATION_SCRIPT" 2>&1)" || {
  echo "config.sh: invalid config: validation script failed" >&2
  exit 5
}

# Lines starting "warning: " are warnings (exit stays 0); the rest are errors.
if [ -n "$VALIDATION_ERRORS" ]; then
  HAD_ERROR=0
  while IFS= read -r line; do
    case "$line" in
      "warning: "*) echo "config.sh: $line" >&2 ;;
      *) echo "config.sh: invalid config: $line" >&2; HAD_ERROR=1 ;;
    esac
  done <<< "$VALIDATION_ERRORS"
  [ "$HAD_ERROR" = "0" ] || exit 5
fi

# Output
if [ "$CHECK" = "1" ]; then
  exit 0
fi

if [ -z "$KEY" ]; then
  echo "$MERGED"
else
  # Parse KEY into jq path
  PATHJSON="$(jq -Rc 'split(".")' <<<"$KEY")" || {
    echo "config.sh: usage error: invalid key format" >&2
    exit 2
  }
  echo "$MERGED" | jq -r --argjson p "$PATHJSON" 'getpath($p) | if type == "object" or type == "array" then tojson elif . == null then empty else . end' 2>/dev/null || {
    echo "config.sh: usage error: key lookup failed" >&2
    exit 2
  }
fi
