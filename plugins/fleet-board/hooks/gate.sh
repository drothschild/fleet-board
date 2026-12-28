#!/usr/bin/env bash
# fleet-board gate: PreToolUse(Bash). Exit 2 blocks. Inert without .fleet-board.yml.
#
# Gates (the phase 4 "Gate rules"):
#   G1  no Bash command moves a card out of human_qa (board-move, or an
#       adapter's move.sh, on the local board)
#   G2  gh pr merge: blocked under merge.policy human; under auto, never --admin,
#       never without an explicit PR, never a draft, never with checks that are
#       not green, never a fleet PR whose head holds commits after the last
#       review other than clean merges of main, never a fleet PR whose title,
#       body or a commit message holds a closing keyword before an issue
#       reference (pr-closing-check.sh); raw merges blocked
#   G3  board-move N ready needs a non-empty acceptance field on the card and
#       a Scope section that names at least one path
#   G4  no Bash command runs premise-settle.sh approve, confirm or reject: only a
#       person decides a premise proposal (propose is the supervisor's, allowed)
#   G5  no Bash command runs epic.sh with a verb other than read, list, pending,
#       relations or report: only a person or the supervisor changes an epic. A reader (cat,
#       sed without e, grep, rg, git diff/log/..., head, tail, wc, diff, ls,
#       bash -n) may name the script.
#
# A block is exit 2 with one line on stderr. Within the shapes it recognizes,
# the hook never lets a real call through: when a gated command is present and
# the hook cannot tell what it does (a variable or substitution where a card,
# label, PR, state or directory belongs), or cannot read the board or PR state
# in time, the command is blocked. Each shape is judged in the directory it
# will run in (the payload cwd, or the target of a cd before it); a directory
# without .fleet-board.yml makes it inert. Commands without a gated keyword
# exit 0 after one jq call, without reading the config or touching the
# network. Nothing is ever printed on stdout.
#
# Subagent calls (payloads with agent_id/agent_type) are treated exactly like
# manager calls; the hook never looks at those fields. The hook runs with the
# session's environment, so a gh lookup without -R resolves the repo the same
# way the gated gh command will.
set -uo pipefail
SESSION_CDPATH="${CDPATH:-}" # the gated command's cd follows it (see track_cd)
unset CDPATH # the hook's own cd must not follow CDPATH (it would also echo the path)
exec >/dev/null

# block REASON: the lexer's $SUB placeholder is shown as $(...)
block() { local m="$1"; m="${m//\$SUB/\$(...)}"; printf 'fleet-board gate: %s\n' "$m" >&2; exit 2; }

# pattern_match PATTERN: sets PAT_GH to 1 when PATTERN (a word with a glob or
# a brace expansion) may expand to gh, and PAT_MOVE to 1 when it may expand
# to board-move or board-move.sh, or to 2 when only to move.sh (an adapter's).
# PAT_EPIC is 1 when it may expand to epic.sh and is not a pattern for any
# script (*.sh), or names epic in its braces ({epic,x}.sh); 2 when it is such a
# pattern for any script, which counts only where a command runs it (runs_pos).
# A brace group is taken as matching anything (* in its place); matching
# ignores case, as for literal command words.
pattern_match() {
  local p="$1" raw="$1"
  PAT_GH=0; PAT_MOVE=0; PAT_EPIC=0
  case "$p" in *'{'*'}'*) p="${p%%\{*}*${p##*\}}" ;; esac
  p="${p##*/}"
  [ -n "$p" ] || return 0
  shopt -s nocasematch
  case gh in $p) PAT_GH=1 ;; esac
  case move.sh in $p) PAT_MOVE=2 ;; esac
  case board-move in $p) PAT_MOVE=1 ;; esac
  case board-move.sh in $p) PAT_MOVE=1 ;; esac
  case epic.sh in
    $p) case "$raw" in
          *[Ee][Pp][Ii][Cc]*) PAT_EPIC=1 ;;
          *) case zzzz.sh in $p) PAT_EPIC=2 ;; *) PAT_EPIC=1 ;; esac ;;
        esac ;;
  esac
  shopt -u nocasematch
}

# glob_hits TEXT: TEXT (the command flattened as for the keyword filter) has
# a word with $ in it, or a word that may expand to board-move or move.sh and
# something that may be a card number (a digit, or a word of only # ? * { }
# , . [ ] -; see card_like). A command without a gated keyword can only make a
# shape through such words: a pattern that expands to gh still needs the gated
# group and verb (pr merge), which are keywords.
glob_hits() {
  local w hit=0 card=0 gen=0 IFS=$' \t\n;&|()<>`'
  case "$1" in *[0-9]*) card=1 ;; esac
  set -f
  for w in $1; do
    case "$w" in
      *'$'*) set +f; return 0 ;;
      *[!#?*{},.\[\]-]*) ;;
      *) card=1 ;;
    esac
    case "$w" in
      *[\*\?\[]*|*'{'*[,.]*'}'*)
        [ $hit = 1 ] && continue
        pattern_match "$w"
        [ "$PAT_EPIC" = 1 ] && { set +f; return 0; }
        [ "$PAT_EPIC" = 2 ] && gen=1
        [ "$PAT_MOVE" = 0 ] || hit=1 ;;
    esac
  done
  set +f
  [ $hit = 1 ] && [ $card = 1 ] && return 0
  [ $gen = 1 ] && glob_runs "$1"
}

# glob_runs TEXT: a pattern for any script (*.sh) stands where a command runs it: as a
# command word, or as the first word after a shell or wrapper (see runs_pos). The
# text is split at the separators first (one sed call, only for such a pattern).
glob_runs() {
  local w at=1 wrap=0 IFS=$' \t\n'
  set -f
  for w in $(printf '%s' "$1" | tr '\n' ';' | sed 's/[;&|()<>`]/ ; /g'); do
    case "$w" in
      ';') at=1; wrap=0; continue ;;
      -exec|-execdir|-ok|-okdir|run) wrap=1; continue ;;
    esac
    if [ $at = 1 ]; then
      case "$w" in
        if|then|do|else|elif|while|until|'!'|'{'|time|[a-z_]*=*) continue ;;
      esac
      at=0
      case "$w" in *[\*\?\[]*|*'{'*) pattern_match "$w"; [ "$PAT_EPIC" = 0 ] || { set +f; return 0; } ;; esac
      case "${w##*/}" in bash|sh|zsh|dash|ksh|.|source|exec|command|env|nohup|timeout|nice|sudo|xargs|eval) wrap=1 ;; esac
      continue
    fi
    if [ $wrap = 1 ]; then
      case "${w##*/}" in
        bash|sh|zsh|dash|ksh|.|source|exec|command|env|nohup|timeout|nice|sudo|xargs|eval) continue ;;
      esac
      case "$w" in
        -*|[0-9]*|[a-z_]*=*) continue ;;
        *[\*\?\[]*|*'{'*) pattern_match "$w"; [ "$PAT_EPIC" = 0 ] || { set +f; return 0; } ;;
      esac
      wrap=0
    fi
  done
  set +f
  return 1
}

# One jq call reads the payload and applies the keyword filter. Its text is
# the command without backslash-newlines, quote and backslash characters, in
# lower case (macOS runs GH as gh). It prints "K" and the command for a Bash
# call that contains a gated keyword or uses $'...' quoting. Otherwise, when
# the text has a glob or brace expansion, it prints "G", the text, US and the
# command: a pattern such as board-mov?.sh can be a gated command word
# without spelling a keyword, and glob_hits decides in bash whether the
# command needs the full parse. Else it prints nothing. The filter uses
# literal split/join, not regular expressions, and not bash's ${var//...},
# which is quadratic in bash 3.2.
# A payload that is not JSON, or a missing jq, gives no command and exit 0:
# there is no Bash command to read. Every fleet-board script requires jq.
US=$'\037' # field separator of the lexer output and of the SHAPES lines
PAYLOAD="$(cat)" || exit 0
OUT="$(jq -r '
  ([39] | implode) as $q
  | (if .tool_name == "Bash" then (.tool_input.command // "" | tostring) else "" end) as $c
  | ($c | split("\\\n") | join("") | split($q) | join("") | split("\"") | join("")
        | split("\\") | join("") | ascii_downcase) as $f
  | if ($f | contains("board-move") or contains("gh") or contains("merge") or contains("move.sh") or contains("premise-settle") or contains("epic.sh"))
       or ($c | contains("$" + $q))
    then "K" + $c
    elif ($f | contains("?") or contains("*") or contains("[")
               or (contains("{") and (contains(",") or contains(".."))))
    then "G" + ($f | split("\u001f") | join(" ")) + "\u001f" + $c
    else "" end' <<<"$PAYLOAD" 2>/dev/null)" || exit 0
case "$OUT" in
  K*) CMD="${OUT#K}" ;;
  G*) GT="${OUT#G}"; glob_hits "${GT%%$US*}" || exit 0; CMD="${OUT#*$US}" ;;
  *) exit 0 ;;
esac
[ -n "$CMD" ] || exit 0

MAX_CHARS=65536    # longest command the hook parses
MAX_SHAPES=32      # most gated commands in one call
MAX_WORDS=4000     # most words after one gated command word
MAX_DIRS=16        # most directories one command may run in
[ ${#CMD} -le $MAX_CHARS ] \
  || block "command is too long to check (${#CMD} characters, limit $MAX_CHARS); blocking to be safe"

CWD="$(jq -r '.cwd // ""' <<<"$PAYLOAD" 2>/dev/null)" || exit 0
HOOKS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
S="$(cd "$HOOKS/../scripts" && pwd)"
NL=$'\n'

# --- parsing -----------------------------------------------------------------
# gate-lex.awk turns the command into scoped segments of shell words (see its
# header). SHAPES holds one line per recognized shape; fields are separated by $US:
#   move    N STATE
#   merge   ARG ADMIN REPO EXTRA-REFS XARGS (1 when xargs may supply words)
#   opaque  REASON          (a gated command the hook cannot read)
#   rawmerge
# SHAPE_DIRS[k] lists the directories shape k may run in (one per line), and
# SHAPE_DYN[k] names the command that made its directory unknowable, if any.
SHAPES=()
SHAPE_DIRS=()
SHAPE_DYN=()
TOK=()
NTOK=0
JOINED=""
OPEN=0     # an xargs earlier in the segment may append words to a command
API=0      # a gh api or curl call is present
API_DIRS=""
API_DYN=""
LOW=""     # the flattened command, from the lexer
CUR_DIRS=""
CUR_DYN=""
# per-scope directory state, indexed by the lexer's scope number
SDIRS=()
SDYN=()
SCMP=()    # open compound commands per scope (see track_cd)
EPIC_KW=0  # G5: the command may name epic.sh (a literal epic, or a pattern)
READ_ANY=0 # G5: a reader's output holds epic.sh's text
RUNS_ANY=0 # G5: a segment that is neither a reader nor inert
BR=0       # { words in the current segment
CDSEEN=0   # the command changes directory somewhere (cd, pushd, popd, ...)
DEFER=0    # the command defines a function or a trap: its body runs later
PUSHED=0   # a pushd with a directory filled the directory stack
ENVCD=0    # a cd depends on HOME, CDPATH or the directory stack
ENVRISK=0  # the command may set HOME, CDPATH or DIRSTACK
ASG=0      # the current segment has a builtin that assigns variables
# Closers cannot be trusted when the lexer reads text as commands that the
# shell does not: here-documents, [[ ]] and comments (see track_cd). The
# lexer also reports those it finds in decoded text ($'\x23'), and a [[ word
# sets it in the main loop.
NOPOP=0
case "$CMD" in *'<<'*|*'[['*|'#'*|*[[:space:]\;\&\|\(\)]'#'*) NOPOP=1 ;; esac

# is_dyn WORD: the shell expands WORD at run time (a variable, a substitution,
# a glob or a brace/tilde expansion), so the hook cannot know its value
is_dyn() { case "$1" in *[\$\`\*\?\[\{\~]*) return 0 ;; esac; return 1; }

# issue_ref TOKEN: sets REF to the card number TOKEN names (14, #14, or a
# URL ending in /issues/14), or to ""
issue_ref() {
  REF="${1#\#}"
  case "$REF" in */issues/*) REF="${REF##*/}" ;; esac
  case "$REF" in ''|*[!0-9]*) REF="" ;; esac
}

# pr_ref TOKEN: sets REF to TOKEN when it names a PR by number or URL, else ""
pr_ref() {
  REF="${1#\#}"
  case "$REF" in */pull/*) REF="${REF##*/}" ;; esac
  case "$REF" in ''|*[!0-9]*) REF="" ;; *) REF="$1" ;; esac
}

add_shape() {
  [ ${#SHAPES[@]} -lt $MAX_SHAPES ] \
    || block "too many board or merge commands in one call (more than $MAX_SHAPES); run them separately"
  SHAPES+=("$1")
  SHAPE_DIRS+=("${2:-$CUR_DIRS}")
  SHAPE_DYN+=("${3-$CUR_DYN}")
}

# words_ok K WHAT: the words from K on are few enough to check; else records
# an opaque shape and fails
words_ok() {
  [ $((NTOK - $1)) -le $MAX_WORDS ] && return 0
  add_shape "opaque${US}too many words after $2 to check (limit $MAX_WORDS); blocking to be safe"
  return 1
}

# parse_move I: board-move[.sh] N STATE (also an adapter's move.sh N STATE)
# After xargs no word can be trusted, even a literal card and state: xargs
# may append more, and -I/-J may name any literal (-I 13 board-move.sh 13
# done moves the card read from stdin), so the move is opaque.
parse_move() {
  local n="${TOK[$1+1]:-}" st="${TOK[$1+2]:-}"
  if [ "$OPEN" = 1 ]; then
    add_shape "opaque${US}could not verify the card or state of board-move under xargs; blocking to be safe"
    return 0
  fi
  if [ -z "$st" ]; then
    # fewer than two words: board-move.sh refuses that, unless a word the
    # hook cannot read supplies the rest
    is_dyn "$n" || return 0
    n="${n:-\$ARGS}"; st='$ARGS'
  fi
  add_shape "move$US$n$US$st"
}

# parse_merge K GLOBAL-REPO: gh pr merge [ARG] [flags]
# ARG is the first token that is neither a flag nor a flag's value. Later
# tokens that name a PR by number or URL are kept as EXTRA refs and checked
# too, so a stray word can never stand in for the real ARG.
parse_merge() {
  local k=$1 repo="$2" t arg="" admin=0 extra=""
  words_ok "$k" "gh pr merge" || return 0
  while [ $k -lt $NTOK ]; do
    t="${TOK[k]}"
    case "$t" in
      --admin) admin=1 ;;
      --admin=*) [ "${t#--admin=}" = false ] || admin=1 ;;
      -R|--repo) repo="${TOK[k+1]:-}"; k=$((k + 1)) ;;
      --repo=*) repo="${t#--repo=}" ;;
      -R?*) repo="${t#-R}" ;;
      -b|--body|-F|--body-file|-t|--subject|-A|--author-email|--match-head-commit) k=$((k + 1)) ;;
      -*) ;;
      *)
        if [ -z "$arg" ]; then
          arg="$t"
        else
          pr_ref "$t"; [ -n "$REF" ] && extra="$extra $REF"
        fi
        ;;
    esac
    k=$((k + 1))
  done
  # under xargs the PR (or a flag such as --admin) may come from stdin
  add_shape "merge$US$arg$US$admin$US$repo$US$extra$US$OPEN"
}

# skip_repo: advances J past gh's repo/host flags, recording the repo in RREPO
skip_repo() {
  while [ $J -lt $NTOK ]; do
    case "${TOK[J]}" in
      -R|--repo) RREPO="${TOK[J+1]:-}"; J=$((J + 2)) ;;
      --repo=*) RREPO="${TOK[J]#--repo=}"; J=$((J + 1)) ;;
      -R?*) RREPO="${TOK[J]#-R}"; J=$((J + 1)) ;;
      --hostname) J=$((J + 2)) ;;
      --hostname=*) J=$((J + 1)) ;;
      *) return 0 ;;
    esac
  done
}

# parse_gh I STRICT: gh [repo flags] <group> [repo flags] <verb> ...
# STRICT is 1 when word I is gh itself, 0 when it is a word the hook cannot
# read ($G, $(which gh)) that may expand to gh: then only a recognized
# group and verb make a shape.
parse_gh() {
  local grp verb
  J=$(($1 + 1)); RREPO=""
  skip_repo
  grp="${TOK[J]:-}"; J=$((J + 1))
  skip_repo
  verb="${TOK[J]:-}"
  case "$grp" in
    api) API=1; API_DIRS="$API_DIRS$NL$CUR_DIRS"; [ -n "$CUR_DYN" ] && API_DYN="$CUR_DYN"; return 0 ;;
  esac
  case "$grp $verb" in
    "pr merge") parse_merge $((J + 1)) "$RREPO" ;;
    *)
      [ "$2" = 1 ] || return 0
      # a subcommand the hook cannot read: a variable or substitution
      # (gh "$@", gh $CMD), or words that xargs appends
      if is_dyn "$grp" || { [ "$OPEN" = 1 ] && [ -z "$grp" ]; }; then
        add_shape "opaque${US}could not verify the gh subcommand (gh ${grp:-with words from xargs}); blocking to be safe"
      else
        case "$grp" in
          pr)
            if is_dyn "$verb" || { [ "$OPEN" = 1 ] && [ -z "$verb" ]; }; then
              add_shape "opaque${US}could not verify the gh subcommand (gh $grp ${verb:-with words from xargs}); blocking to be safe"
            fi ;;
        esac
      fi ;;
  esac
  return 0
}

# parse_settle I: premise-settle[.sh] VERB ...: only propose is allowed (G4). Any other verb, a
# verb the hook cannot read, or words that xargs appends, make a settle shape, which blocks.
parse_settle() {
  local verb="${TOK[$1+1]:-}"
  if [ "$verb" = propose ] && [ "$OPEN" != 1 ]; then return 0; fi
  add_shape "settle${US}${verb}"
}

# G5. seg_reader: sets SEG_READER to 1 when the current segment's command word is
# a reader that never executes its arguments (cat, grep, head, tail, wc, diff, ls;
# rg without --pre; sed without a script that runs a command (GNU sed's e command
# or s///e flag) and without -f; git with no -c and only -C, --no-pager, -P or
# --no-optional-locks before diff, log, show, blame, status, grep or ls-files, and
# no -O/--open-files-in-pager; bash -n), and SEG_CW to its index. Computed once per
# segment (SEG_DONE). SEG_INERT is 1 for a segment that runs nothing that reads its
# input or arguments as commands: a reader, a closer (fi, done, esac, }), true, false,
# :, echo or printf, or nothing.
# SED_E: an e (the command, or the s flag after any delimiter) after a non-letter,
# perhaps with other flags around it, ending the command
SED_E='(^|[^A-Za-z])[0-9gpIiMm]*e[0-9gpIiMm]*([;}[:space:]]|$)'
seg_reader() {
  local k=0 w b j sub
  [ "$SEG_DONE" = 1 ] && return 0
  SEG_DONE=1; SEG_READER=0; SEG_CW=0
  while [ $k -lt $NTOK ]; do
    case "${TOK[k]}" in
      if|then|do|else|elif|'!'|'{'|while|until) ;;
      time) while [ $((k + 1)) -lt $NTOK ]; do
              case "${TOK[k+1]}" in -p|--) k=$((k + 1)) ;; *) break ;; esac
            done ;;
      [A-Za-z_]*=*) ;;
      *) break ;;
    esac
    k=$((k + 1))
  done
  SEG_CW=$k
  w="${TOK[k]:-}"; b="${w##*/}"
  SEG_INERT=0
  case "$w" in ''|fi|done|esac|'}'|true|false|:|echo|printf) SEG_INERT=1 ;; esac
  # a quoted "$(...)" is lexed again as a script of one word; the substitution itself is
  # its own scope
  [ "$NTOK:$w" = '1:$SUB' ] && SEG_INERT=1
  case "$b" in
    cat|grep|head|tail|wc|diff|ls) SEG_READER=1 ;;
    rg)
      SEG_READER=1
      j=$((k + 1))
      while [ $j -lt $NTOK ]; do
        case "${TOK[j]}" in --pre|--pre=*|--pre-glob*) SEG_READER=0 ;; esac
        j=$((j + 1))
      done ;;
    sed)
      SEG_READER=1
      j=$((k + 1))
      while [ $j -lt $NTOK ]; do
        w="${TOK[j]}"
        case "$w" in
          --expression=*) w="${w#--expression=}" ;;
          --file|--file=*) SEG_READER=0; break ;;
          --*) j=$((j + 1)); continue ;;
          -*f*) SEG_READER=0; break ;;
          -*) j=$((j + 1)); continue ;;
        esac
        if [[ "$w" =~ $SED_E ]]; then SEG_READER=0; break; fi
        j=$((j + 1))
      done ;;
    git)
      j=$((k + 1)); sub=""
      while [ $j -lt $NTOK ]; do
        case "${TOK[j]}" in
          -C) j=$((j + 2)) ;;
          --no-pager|-P|--no-optional-locks) j=$((j + 1)) ;;
          -*) break ;;
          *) sub="${TOK[j]}"; break ;;
        esac
      done
      case "$sub" in
        diff|log|show|blame|status|grep|ls-files)
          SEG_READER=1
          j=$((j + 1))
          while [ $j -lt $NTOK ]; do
            case "${TOK[j]}" in --open-files-in-pager*) SEG_READER=0 ;; --*) ;; -*O*) SEG_READER=0 ;; esac
            j=$((j + 1))
          done ;;
      esac ;;
    bash)
      # bash -n <file>...: no other option (+n, +o noexec and -i turn execution back on)
      if [ "${TOK[k+1]:-}" = -n ]; then
        SEG_READER=1
        j=$((k + 2))
        while [ $j -lt $NTOK ]; do
          case "${TOK[j]}" in [-+]*) SEG_READER=0 ;; esac
          j=$((j + 1))
        done
      fi ;;
  esac
  return 0
}

# runs_pos I: word I is where a command runs a script: the command word, or the first
# word after a shell or wrapper (bash, sh, zsh, dash, ksh, ., source, exec, command,
# env, nohup, timeout, nice, sudo, xargs, eval) with only options, numbers and
# assignments between, or the word after find's -exec or git bisect's run. A pattern for any script (*.sh) elsewhere is an argument (rm build/*).
runs_pos() {
  local i=$1 j
  seg_reader
  [ "$i" -eq "$SEG_CW" ] && return 0
  # walk back over options, numbers, assignments and further wrappers (timeout 60
  # bash ...) to a wrapper command word, find's -exec or git bisect's run
  j=$((i - 1))
  while [ $j -gt "$SEG_CW" ]; do
    case "${TOK[j]}:${TOK[SEG_CW]##*/}" in
      -exec:find|-execdir:find|-ok:find|-okdir:find|run:git) return 0 ;;
    esac
    case "${TOK[j]}" in
      -*|[0-9]*|[A-Za-z_]*=*) ;;
      *) is_runner "${TOK[j]##*/}" || return 1 ;;
    esac
    j=$((j - 1))
  done
  is_runner "${TOK[SEG_CW]##*/}"
}

# is_runner NAME: a shell or a wrapper that runs the word after its options
is_runner() {
  case "$1" in
    bash|sh|zsh|dash|ksh|.|source|exec|command|env|nohup|timeout|nice|sudo|xargs|eval) return 0 ;;
  esac
  return 1
}

# parse_epic I: epic.sh VERB ... (G5): read, list, pending, relations and report are allowed,
# as is the script named as an argument of a reader (seg_reader); such a reader sets
# READ_ANY (its output may hold the script's text). Any other verb, a verb the hook cannot read, words that xargs
# appends, and the script in an assignment (X=.../epic.sh git log) make an epic shape,
# which blocks.
parse_epic() {
  local i=$1 verb="${TOK[$1+1]:-}"
  case "${TOK[i]}" in
    [A-Za-z_]*=*) add_shape "epic${US}"; return 0 ;;
  esac
  if [ "$OPEN" != 1 ]; then
    case "$verb" in read|list|pending|relations|report) return 0 ;; esac
    seg_reader
    if [ "$SEG_READER" = 1 ] && [ $i -gt $SEG_CW ]; then
      READ_ANY=1
      return 0
    fi
  fi
  add_shape "epic${US}${verb}"
}

# card_like WORD: WORD may be a card number: 14, #14, an issue URL, a word
# the hook cannot read with $ or ` in it, or digits with glob/brace
# characters (1?, {14,}); not a path or a name such as tests/*.sh
card_like() {
  issue_ref "$1"
  [ -n "$REF" ] && return 0
  case "$1" in
    *'$'*|*'`'*) return 0 ;;
    ''|*[!0-9#?*{},.\[\]-]*) return 1 ;;
  esac
  return 0
}

# pattern_word WORD I: WORD has a glob or brace expansion, so it may expand to
# a command word (g? g[h] {gh,} board-mov?.sh). Each command word it can match
# (see pattern_match) is parsed as with parse_gh I 0 or parse_move I; a
# board-move only when the next word may be a card number, since *.sh or *
# as an argument matches board-move.sh too (ls *.sh tests/*.sh).
pattern_word() {
  pattern_match "$1"
  [ "$PAT_GH" = 0 ] || parse_gh "$2" 0
  case "$PAT_EPIC" in
    1) parse_epic "$2" ;;
    # a pattern for any script that is the whole command gives epic.sh no verb (the
    # quoted '*.sh' of find -name is lexed again as a command of its own); under
    # xargs, or after . or source, the verb comes from elsewhere
    2) if runs_pos "$2"; then
         [ "$NTOK" = 1 ] && [ "$OPEN" != 1 ] || parse_epic "$2"
       fi ;;
  esac
  [ "$PAT_MOVE" = 0 ] && return 0
  card_like "${TOK[$2+1]:-}" || return 0
  case "$PAT_MOVE" in
    1) parse_move "$2" ;;
    2) case "$LOW" in *adapters*) parse_move "$2" ;; esac ;;
  esac
  return 0
}

# starts_compound WORD: WORD is a reserved word (or time) that track_cd acts
# on at the start of a segment: it opens or closes a compound command, or
# comes before the command word
starts_compound() {
  case "$1" in
    if|while|until|then|do|else|elif|'!'|'{'|time|case|for|select|function|coproc|'[['|in|fi|done|esac|'}') return 0 ;;
  esac
  return 1
}

# track_cd SID BEFORE AFTER: updates scope SID's directories after a segment.
#
# Compound commands: SCMP[SID] holds the scope's open compound commands, one
# character each: i (if), l (while/until/for/select), c (case), g ({ }). The
# reserved words at the start of a segment open and close them (the lexer
# marks a quoted one with a backslash, and it is then an ordinary word), and
# every { word opens one (function f {, coproc x {). A closer counts only
# where the shell reads one: at the start of a command after ^ ; NL or &, not
# in a case pattern, and only when the command has no here-document, [[ ]]
# or comment, whose text the lexer reads as commands (NOPOP). An extra
# opener only makes the hook more careful; a false closer would not.
#
# The command word comes after those reserved words, assignments, and
# builtin/command/time with -p or --. When it is cd or pushd, the segment
# moves the scope definitely when no compound command is open, it starts an
# and-or list (after ^ ; or a newline) and it does not end in | || or &;
# otherwise the old directories stay possible too. A relative cd that may run
# more than once (in a loop) makes the directory unknowable, as do popd,
# eval, source, a cd to a word the hook cannot read, more than MAX_DIRS
# possible directories, and a command word the hook cannot read that is not
# a path (c=cd; $c DIR).
track_cd() {
  local sid="$1" k=0 w t d nd dirs="" n=0 cmp="" all load=0
  # SCMP[SID] is read and written only when the segment may change it or a cd
  # needs it: a bash 3.2 array is a list, and each access walks it
  [ $BR -gt 0 ] && load=1
  starts_compound "${TOK[0]}" && load=1
  [ $load = 1 ] && cmp="${SCMP[sid]:-}"
  while [ $BR -gt 0 ]; do cmp="${cmp}g"; BR=$((BR - 1)); done
  while [ $load = 1 ] && [ $k -lt $NTOK ]; do
    case "${TOK[k]}" in
      if) cmp="${cmp}i" ;;
      while|until) cmp="${cmp}l" ;;
      then|do|else|elif|'!'|'{') ;;
      time) while [ $((k + 1)) -lt $NTOK ]; do
              case "${TOK[k+1]}" in -p|--) k=$((k + 1)) ;; *) break ;; esac
            done ;;
      case) SCMP[sid]="${cmp}c"; return 0 ;;
      for|select) SCMP[sid]="${cmp}l"; return 0 ;;
      function) DEFER=1; SCMP[sid]="$cmp"; return 0 ;;
      coproc|'[['|in) SCMP[sid]="$cmp"; return 0 ;;
      fi|done|esac|'}')
        if [ "$NOPOP" = 0 ] && [ "$3" != ')' ]; then
          case "$2" in '^'|';'|NL|'&') cmp="${cmp%?}" ;; esac
        fi
        SCMP[sid]="$cmp"; return 0 ;;
      *) break ;;
    esac
    k=$((k + 1))
  done
  [ $load = 0 ] || SCMP[sid]="$cmp"
  while [ $k -lt $NTOK ]; do
    case "${TOK[k]}" in
      [A-Za-z_]*=*) ;;
      builtin|command)
        while [ $((k + 1)) -lt $NTOK ]; do
          case "${TOK[k+1]}" in -p|--) k=$((k + 1)) ;; *) break ;; esac
        done ;;
      *) break ;;
    esac
    k=$((k + 1))
  done
  w="${TOK[k]:-}"
  case "$w" in
    cd|pushd) ;;
    popd|eval|source|.) CDSEEN=1; SDYN[sid]="$w"; return 0 ;;
    trap) DEFER=1; return 0 ;;
    */*) return 0 ;;
    *) is_dyn "$w" && { CDSEEN=1; SDYN[sid]="$w"; }; return 0 ;;
  esac
  CDSEEN=1
  [ $load = 1 ] || cmp="${SCMP[sid]:-}"
  k=$((k + 1))
  while [ $k -lt $NTOK ]; do
    case "${TOK[k]}" in -L|-P|-e|-@|--) k=$((k + 1)) ;; *) break ;; esac
  done
  t="${TOK[k]:-}"
  # cd "" stays where it is (the lexer prints an empty word as "", and a
  # word that really is "" as \"\")
  [ "$t" = '""' ] && return 0
  [ "$t" = '\"\"' ] && t='""'
  if [ "$w" = pushd ]; then
    case "$t" in
      ''|[+-][0-9]*)
        # pushd without a directory rotates the directory stack: it fails
        # while the stack is empty (a new shell), unless a pushd before it
        # in the command filled it
        [ "$PUSHED" = 0 ] && { ENVCD=1; return 0; }
        SDYN[sid]="$w ${TOK[k]:-}"; return 0 ;;
    esac
    PUSHED=1
  fi
  # HOME decides a bare cd and ~; CDPATH decides a relative cd that does not
  # start with . or .. (the command may set either: see ENVCD)
  case "$t" in
    ''|'~'|'~/'*)
      ENVCD=1
      [ -n "${HOME:-}" ] || { SDYN[sid]="$w ${TOK[k]:-} (HOME is not set)"; return 0; }
      case "$t" in
        ''|'~') t="$HOME" ;;
        *) t="$HOME/${t#\~/}" ;;
      esac ;;
    /*|.|..|./*|../*) ;;
    *)
      ENVCD=1
      [ -z "$SESSION_CDPATH" ] || { SDYN[sid]="$w $t (CDPATH is set)"; return 0; } ;;
  esac
  if [ "$t" = - ] || is_dyn "$t"; then
    SDYN[sid]="$w ${TOK[k]:-}"; return 0
  fi
  if [ -n "$cmp" ]; then
    case "$cmp" in
      *l*) case "$t" in /*) ;; *) SDYN[sid]="$w $t (a relative cd in a loop)"; return 0 ;; esac ;;
    esac
  fi
  # definite: the new directories replace the old ones; otherwise they are added
  all=""
  if [ -z "$cmp" ]; then
    case "$2" in
      '^'|';'|NL) case "$3" in '&&'|';'|NL|'$') all=1 ;; esac ;;
    esac
  fi
  if [ -z "$all" ]; then
    dirs="${SDIRS[sid]}"
    while IFS= read -r d; do [ -z "$d" ] || n=$((n + 1)); done <<<"$dirs"
  fi
  while IFS= read -r d; do
    [ -n "$d" ] || continue
    case "$t" in /*) nd="$t" ;; *) nd="$d/$t" ;; esac
    case "$NL$dirs$NL" in *"$NL$nd$NL"*) continue ;; esac
    dirs="$dirs$NL$nd"; n=$((n + 1))
  done <<<"${SDIRS[sid]}"
  if [ $n -gt $MAX_DIRS ]; then
    SDYN[sid]="$w $t: more than $MAX_DIRS possible directories"; return 0
  fi
  SDIRS[sid]="$dirs"
}

LEXED="$(printf '%s' "$CMD" | LC_ALL=C awk -f "$HOOKS/gate-lex.awk" 2>/dev/null)" \
  || block "could not parse the command; blocking to be safe"

SDIRS[0]="$CWD"; SDYN[0]=""
while IFS= read -r line; do
  IFS="$US" read -r -a TOK <<<"$line"
  case "${TOK[0]:-}" in
    '!FLAT') LOW="${line#!FLAT$US}"; case "$LOW" in *epic*|*[\*\?\[]*|*'{'*) EPIC_KW=1 ;; esac; continue ;;
    # a nested scope starts in its parent's directories at that point
    '!SCOPE') SDIRS[TOK[1]]="${SDIRS[TOK[2]]}"; SDYN[TOK[1]]="${SDYN[TOK[2]]}"; continue ;;
    '!FUNC') DEFER=1; continue ;;
    '!NOPOP') NOPOP=1; continue ;;
    '!DEPTH') block "the command nests too deeply to check (quotes or substitutions); blocking to be safe" ;;
    '') continue ;;
  esac
  sid="${TOK[0]}"; before="${TOK[2]}"; after="${TOK[3]}"
  CUR_DIRS="${SDIRS[sid]}"; CUR_DYN="${SDYN[sid]}"
  TOK=("${TOK[@]:4}")
  NTOK=${#TOK[@]}
  [ "$NTOK" -gt 0 ] || continue
  JOINED="${TOK[*]}"
  OPEN=0; BR=0; ASG=0; SEG_DONE=0
  # Every word whose basename is a command word is a candidate; each one is
  # parsed, so a decoy (sudo -u gh gh ...) cannot hide the real call behind
  # it. Command words match in any case: macOS file systems are
  # case-insensitive, so GH runs gh there.
  i=0
  while [ $i -lt $NTOK ]; do
    t="${TOK[i]}"
    case "${t##*/}" in
      [Gg][Hh]) parse_gh $i 1 ;;
      [Bb][Oo][Aa][Rr][Dd]-[Mm][Oo][Vv][Ee]|[Bb][Oo][Aa][Rr][Dd]-[Mm][Oo][Vv][Ee].[Ss][Hh]) parse_move $i ;;
      [Mm][Oo][Vv][Ee].[Ss][Hh]) case "$LOW" in *adapters*) parse_move $i ;; esac ;;
      [Pp][Rr][Ee][Mm][Ii][Ss][Ee]-[Ss][Ee][Tt][Tt][Ll][Ee]|[Pp][Rr][Ee][Mm][Ii][Ss][Ee]-[Ss][Ee][Tt][Tt][Ll][Ee].[Ss][Hh]) parse_settle $i ;;
      [Ee][Pp][Ii][Cc].[Ss][Hh]) parse_epic $i ;;
      [Cc][Uu][Rr][Ll]) API=1; API_DIRS="$API_DIRS$NL$CUR_DIRS"; [ -n "$CUR_DYN" ] && API_DYN="$CUR_DYN" ;;
      [Xx][Aa][Rr][Gg][Ss]) OPEN=1 ;;
      '{') BR=$((BR + 1)) ;;
      export|declare|typeset|local|readonly|read|mapfile|readarray|let) ASG=1 ;;
      printf) ASG=2 ;;
      '[[') NOPOP=1 ;;
      *'$'*|*'`'*)
        # a word the hook cannot read may be gh, or board-move when a card
        # number and a state follow it ($(which board-move.sh) 14 done)
        parse_gh $i 0
        issue_ref "${TOK[i+1]:-}"
        [ -n "$REF" ] && [ -n "${TOK[i+2]:-}" ] && parse_move $i
        case "$t" in *[\*\?\[]*|*'{'*[,.]*'}'*) pattern_word "$t" $i ;; esac ;;
      *) case "$t" in *[\*\?\[]*|*'{'*[,.]*'}'*) pattern_word "$t" $i ;; esac ;;
    esac
    # HOME, CDPATH and DIRSTACK decide where a cd goes: set by name, or by a
    # name the hook cannot read (export "${v}ME=...", printf -v "$v"); only
    # the part before = is a name
    case "$t" in *HOME*|*CDPATH*|*DIRSTACK*) ENVRISK=1 ;; esac
    case "$ASG" in
      1) is_dyn "${t%%=*}" && ENVRISK=1 ;;
      2) [ "$t" = -v ] && ASG=3 ;;
      3) is_dyn "$t" && ENVRISK=1; ASG=2 ;;
    esac
    i=$((i + 1))
  done
  # G5: note any segment that may run text it reads (see the check after the loop)
  if [ "$EPIC_KW" = 1 ]; then
    seg_reader
    [ "$SEG_INERT" = 1 ] || [ "$SEG_READER" = 1 ] || RUNS_ANY=1
  fi
  # track_cd only for a segment it may act on: most start with an ordinary
  # command word, and bash 3.2 copies a function's whole body on every call
  if [ $BR = 0 ] && ! starts_compound "${TOK[0]}"; then
    case "${TOK[0]}" in
      cd|pushd|popd|eval|source|.|trap|builtin|command|[A-Za-z_]*=*) ;;
      */*) continue ;;
      *[\$\`\*\?\[\{\~]*) ;;
      *) continue ;;
    esac
  fi
  track_cd "$sid" "$before" "$after"
done <<<"$LEXED"

# A gh api or curl call is classified by the whole command, so neither a
# quoted newline nor a variable holding the query can split the call from
# the mutation name or endpoint.
if [ "$API" = 1 ]; then
  case "$LOW" in
    */pulls/*/merge*|*mergepullrequest*|*enablepullrequestautomerge*|*/merges*)
      add_shape "rawmerge" "$API_DIRS" "$API_DYN" ;;
  esac
fi

# G5: a reader's output of epic.sh may reach a command that runs it through a pipe or a
# substitution (cat epic.sh | bash -s ..., bash -c "$(cat epic.sh)", in a group or
# subshell too): with either in the call, every segment must be a reader or inert.
if [ "$READ_ANY" = 1 ] && [ "$RUNS_ANY" = 1 ]; then
  case "$CMD" in *'|'*|*'$('*|*'`'*|*'<('*|*'>('*) add_shape "epic${US}" "${SDIRS[0]}" "${SDYN[0]}" ;; esac
fi
# G5: input redirected from epic.sh (bash < epic.sh, < epi?.sh) has no word for the
# script: each redirection target that names it or a pattern that may expand to it
if [ "$EPIC_KW" = 1 ]; then
  case "$LOW" in
    *'<'*)
      while IFS= read -r rt; do
        rt="${rt#<}"; rt="${rt#>}"; rt="${rt#"${rt%%[![:space:]]*}"}"
        case "$rt" in
          *epic.sh*) add_shape "epic${US}" "${SDIRS[0]}" "${SDYN[0]}"; break ;;
          *[\*\?\[]*|*'{'*)
            pattern_match "$rt"
            [ "$PAT_EPIC" = 0 ] || { add_shape "epic${US}" "${SDIRS[0]}" "${SDYN[0]}"; break; } ;;
        esac
      done <<<"$(printf '%s' "$LOW" | grep -oE '<>?[[:space:]]*[^[:space:];&|()<>]+')"
      ;;
  esac
fi

[ ${#SHAPES[@]} -gt 0 ] || exit 0

# Every directory a shape runs in starts from the payload's cwd. Without an
# absolute one the hook cannot tell where the command runs (a relative one
# would resolve against the hook's own directory).
case "$CWD" in
  /*) ;;
  '') block "cwd (none) in the hook payload; could not tell which directory the command runs in; blocking to be safe" ;;
  *) block "cwd $CWD is not absolute; could not tell which directory the command runs in; blocking to be safe" ;;
esac

# --- where the shapes run ------------------------------------------------------
# These change which repo or config applies, so the directory cannot decide.
case "$LOW" in
  *fleet_board_config*) block "FLEET_BOARD_CONFIG in the command; blocking to be safe" ;;
  *git_dir*) block "GIT_DIR in the command; blocking to be safe" ;;
  *git_work_tree*) block "GIT_WORK_TREE in the command; blocking to be safe" ;;
  # bash runs the file BASH_ENV names first, and it may cd
  *bash_env*) block "BASH_ENV in the command; blocking to be safe" ;;
esac
[ "$ENVCD" = 1 ] && [ "$ENVRISK" = 1 ] \
  && block "could not tell which directory the command runs in (HOME, CDPATH or the directory stack is set in the command); blocking to be safe"
GH_ENV=0
case "$LOW" in *gh_repo*|*gh_host*) GH_ENV=1 ;; esac

k=0
while [ $k -lt ${#SHAPES[@]} ]; do
  [ -z "${SHAPE_DYN[k]}" ] \
    || block "could not tell which directory the command runs in (after ${SHAPE_DYN[k]}); blocking to be safe"
  k=$((k + 1))
done

# --- config, per directory -----------------------------------------------------
# DIR_NAME[n] is a directory already read; DIR_OK[n] is 1 when it has a valid
# config, 0 when it has none (inert). The config fields are kept per directory.
DIR_NAME=()
DIR_OK=()
DIR_POLICY=()
DIR_QA=()
DIR_REPO=()
DIR_IGNORE=()

# use_dir D: loads D's config (once) and sets CURDIR, POLICY, CFG_REPO and
# QA_NAME; returns 1 when D has no config. Blocks when D is missing or its
# config is invalid or unreadable.
use_dir() {
  local d="$1" n=0 rc info
  while [ $n -lt ${#DIR_NAME[@]} ]; do
    [ "${DIR_NAME[n]}" = "$d" ] && break
    n=$((n + 1))
  done
  if [ $n -eq ${#DIR_NAME[@]} ]; then
    if [ ! -d "$d" ]; then
      [ "$d" = "$CWD" ] && block "cwd ${d:-(none)} does not exist; blocking to be safe"
      block "directory $d does not exist; blocking to be safe"
    fi
    (cd "$d" && bash "$S/config.sh" --check) >/dev/null 2>&1 </dev/null
    rc=$?
    case $rc in
      0) ;;
      3) DIR_NAME[n]="$d"; DIR_OK[n]=0; return 1 ;;
      *) block "config .fleet-board.yml is invalid; fix it before running board or merge commands" ;;
    esac
    # "policy", "repo", then one "state <canonical> <board name>" line per
    # state, tab-separated; any failure or unexpected value fails closed
    info="$(cd "$d" && . "$S/board-lib.sh" && fb_load_config >/dev/null 2>&1 \
      && p="$(fb_cfg merge.policy)" \
      && printf 'policy\t%s\nrepo\t%s\nignore\t%s\n' "$p" "$(fb_cfg board.repo)" "$(fb_cfg merge.ignore_checks)" \
      && for s in $FB_STATES; do printf 'state\t%s\t%s\n' "$s" "$(fb_state_name "$s")"; done)" || info=""
    DIR_POLICY[n]="$(awk -F'\t' '$1 == "policy" { print $2; exit }' <<<"$info")"
    DIR_REPO[n]="$(awk -F'\t' '$1 == "repo" { print $2; exit }' <<<"$info")"
    DIR_IGNORE[n]="$(awk -F'\t' '$1 == "ignore" { print $2; exit }' <<<"$info")"
    DIR_QA[n]="$(awk -F'\t' '$1 == "state" && $2 == "human_qa" { print $3; exit }' <<<"$info")"
    case "${DIR_POLICY[n]}" in
      human|auto) ;;
      *) block "could not verify the board config; blocking to be safe" ;;
    esac
    [ -n "${DIR_QA[n]}" ] || block "could not verify the board config; blocking to be safe"
    DIR_NAME[n]="$d"; DIR_OK[n]=1
  fi
  [ "${DIR_OK[n]}" = 1 ] || return 1
  CURDIR="$d"; POLICY="${DIR_POLICY[n]}"
  CFG_REPO="${DIR_REPO[n]}"; QA_NAME="${DIR_QA[n]}"; IGNORE_CHECKS="${DIR_IGNORE[n]:-[]}"
  return 0
}

# --- lookups -------------------------------------------------------------------
# Every lookup runs in CURDIR under a watchdog (no timeout binary on macOS):
# the hook must decide well inside Claude Code's 60 s hook timeout, past which
# the call would proceed. FLEET_BOARD_GATE_TIMEOUT (seconds, default 45, at
# most 50) is the budget for all lookups together, counted by $SECONDS in
# whole seconds (so the real budget is up to one second shorter). A value that
# is not a positive decimal number gets the default; leading zeros are
# dropped, so 08 is not read as octal.
BUDGET="${FLEET_BOARD_GATE_TIMEOUT:-45}"
case "$BUDGET" in *[!0-9]*) BUDGET="" ;; esac
BUDGET="${BUDGET#"${BUDGET%%[!0]*}"}"
case "$BUDGET" in
  '') BUDGET=45 ;;
  ???*) BUDGET=50 ;;
  *) [ "$BUDGET" -le 50 ] || BUDGET=50 ;;
esac
LOOKUP_FILE=""
trap '[ -z "$LOOKUP_FILE" ] || rm -f "$LOOKUP_FILE"' EXIT

# lookup WHAT CMD...: runs CMD in CURDIR and sets LOOKUP_OUT to its stdout;
# blocks with "could not verify WHAT" when it fails or runs out of time. The
# output goes to a file, so a killed lookup's children cannot hold us up.
lookup() {
  local what="$1" left pid w rc
  shift
  left=$((BUDGET - SECONDS))
  [ $left -gt 0 ] || block "could not verify $what (out of time); blocking to be safe"
  if [ -z "$LOOKUP_FILE" ]; then
    LOOKUP_FILE="$(mktemp "${TMPDIR:-/tmp}/fleet-gate.XXXXXX" 2>/dev/null)" \
      || block "could not verify $what (no temp file); blocking to be safe"
  fi
  (cd "$CURDIR" && exec "$@") >"$LOOKUP_FILE" 2>/dev/null </dev/null &
  pid=$!
  (sleep "$left" & s=$!; trap 'kill $s 2>/dev/null; exit 0' TERM; wait $s; kill -TERM $pid 2>/dev/null) \
    >/dev/null 2>&1 </dev/null &
  w=$!
  wait $pid 2>/dev/null
  rc=$?
  kill -TERM $w 2>/dev/null
  wait $w 2>/dev/null
  [ $rc -ne 143 ] || block "could not verify $what (timed out); blocking to be safe"
  [ $rc -eq 0 ] || block "could not verify $what; blocking to be safe"
  LOOKUP_OUT="$(cat "$LOOKUP_FILE")"
}

# read_card N: sets CARD_STATE and CARD_JSON from board-read.sh, or blocks
read_card() {
  lookup "card #$1" bash "$S/board-read.sh" "$1"
  CARD_STATE="$(jq -r '.state // ""' <<<"$LOOKUP_OUT" 2>/dev/null)" \
    || block "could not verify card #$1; blocking to be safe"
  CARD_JSON="$LOOKUP_OUT"
}

# has_acceptance: the card's acceptance field is non-empty (fb_card_has_acceptance)
has_acceptance() { (. "$S/board-lib.sh" && fb_card_has_acceptance "$CARD_JSON"); }

# has_scope_paths: the card's Scope yields at least one path (fb_card_scope_paths)
has_scope_paths() { (. "$S/board-lib.sh" && fb_card_has_scope_paths "$(jq -r '.body // ""' <<<"$CARD_JSON")"); }

gate_move() {
  local n="$1" st="$2"
  case "$n" in ''|*[!0-9]*) return 0 ;; esac # board-move.sh refuses a non-numeric number
  [ "$st" = human_qa ] && return 0
  read_card "$n"
  if [ "$CARD_STATE" = human_qa ] && [ "$st" != human_qa ]; then
    block "card #$n is in Human QA; only a human may move it out (on the board page)"
  fi
  if [ "$st" = ready ] && ! has_acceptance; then
    block "card #$n has no acceptance criteria (its acceptance field is empty)"
  fi
  if [ "$st" = ready ] && ! has_scope_paths; then
    block "card #$n has no Scope paths (its Scope section names no repository path)"
  fi
}

# check_pr REF REPO: blocks unless the PR is not a draft and its checks are green
check_pr() {
  local ref="$1" repo="$2" info num draft green today what="PR $1"
  local args=(pr view "$ref")
  [ -n "$repo" ] && args+=(-R "$repo")
  args+=(--json number,isDraft,statusCheckRollup)
  lookup "$what" gh "${args[@]}"
  today="$(date -u +%Y-%m-%d)"
  info="$(jq -r --argjson ig "${IGNORE_CHECKS:-[]}" --arg today "$today" "$(cat "$S/ignore-checks.jq")"'
    (.number // ""),
    (.isDraft | if type == "boolean" then . else error("no isDraft") end),
    (.statusCheckRollup | if type == "array" then . else error("no statusCheckRollup") end
      | ic_green($ig; $today))' <<<"$LOOKUP_OUT" 2>/dev/null)" \
    || block "could not verify $what; blocking to be safe"
  num="$(printf '%s\n' "$info" | sed -n 1p)"
  draft="$(printf '%s\n' "$info" | sed -n 2p)"
  green="$(printf '%s\n' "$info" | sed -n 3p)"
  [ -n "$num" ] || num="$ref"
  [ "$draft" = true ] && block "PR #$num is a draft; drafts are never merged"
  [ "$green" = true ] || block "PR #$num checks are not green"
  return 0
}

# check_reviewed REF REPO: blocks when the PR is a fleet card's PR whose head
# moved past the note's last_review.sha by anything but clean merges of main
# (review-drift.sh): such a head has not been reviewed
check_reviewed() {
  local ref="$1" repo="$2" name oid n from landing
  local args=(pr view "$ref")
  [ -n "$repo" ] && args+=(-R "$repo")
  args+=(--json headRefName,headRefOid)
  lookup "PR $ref" gh "${args[@]}"
  name="$(jq -r '.headRefName // "" | strings' <<<"$LOOKUP_OUT" 2>/dev/null)" \
    || block "could not verify PR $ref; blocking to be safe"
  oid="$(jq -r '.headRefOid // "" | strings' <<<"$LOOKUP_OUT" 2>/dev/null)" \
    || block "could not verify PR $ref; blocking to be safe"
  case "$name" in fleet/[0-9]*-*) ;; *) return 0 ;; esac
  n="${name#fleet/}"; n="${n%%-*}"
  case "$n" in ''|*[!0-9]*) return 0 ;; esac
  lookup "the manager note of card #$n" bash "$S/note.sh" get "$n"
  from="$(jq -r '.last_review.sha // "" | strings' <<<"$LOOKUP_OUT" 2>/dev/null)" \
    || block "could not verify the manager note of card #$n; blocking to be safe"
  [ -n "$from" ] && [ -n "$oid" ] || return 0
  # a stacked child that landed: the note's landed pair lets review-drift.sh count the landing's commits;
  # a stacked card also counts clean merges of its parent branch (origin's copy of stack.base)
  local also=() sbase landing
  landing="$(jq -r 'if (.landed | type) == "object" and (.landed.parent_head | type) == "string" and (.landed.squash | type) == "string"
                    then "\(.landed.parent_head):\(.landed.squash)" else "" end' <<<"$LOOKUP_OUT" 2>/dev/null)" \
    || block "could not verify the manager note of card #$n; blocking to be safe"
  [ -z "$landing" ] || also=(--landing "$landing")
  sbase="$(jq -r '.stack.base // "" | strings' <<<"$LOOKUP_OUT" 2>/dev/null)" \
    || block "could not verify the manager note of card #$n; blocking to be safe"
  [ -z "$sbase" ] || also+=(--also-base "origin/$sbase")
  lookup "the commits of PR $ref since its last review" bash "$S/review-drift.sh" "$from" "$oid" ${also[@]+"${also[@]}"}
  [ "$LOOKUP_OUT" = reviewed ] \
    || block "PR $ref head ${oid:0:7} has commits after the last review at ${from:0:7} that are not clean merges of main; review it before merging"
  return 0
}

# check_closing REF REPO: blocks when the PR is a fleet card's PR whose title,
# body or a commit message holds a GitHub closing keyword before an issue
# reference (pr-closing-check.sh): card numbers are not GitHub numbers, so the
# merge would close an unrelated issue or PR
check_closing() {
  local ref="$1" repo="$2" name err rc
  local args=(pr view "$ref")
  [ -n "$repo" ] && args+=(-R "$repo")
  args+=(--json headRefName,title,body,commits)
  lookup "PR $ref" gh "${args[@]}"
  name="$(jq -r '.headRefName // "" | strings' <<<"$LOOKUP_OUT" 2>/dev/null)" \
    || block "could not verify PR $ref; blocking to be safe"
  case "$name" in fleet/[0-9]*-*) ;; *) return 0 ;; esac
  err="$(printf '%s' "$LOOKUP_OUT" | bash "$S/pr-closing-check.sh" --json - 2>&1 >/dev/null)"
  rc=$?
  [ $rc -eq 0 ] && return 0
  [ $rc -eq 1 ] || block "could not verify the title, body and commit messages of PR $ref; blocking to be safe"
  block "PR #$ref holds a GitHub closing keyword before an issue reference; card numbers are not GitHub numbers, so reword it as \"Local board card <n>\": $(printf '%s\n' "$err" | sed -n 2p | sed 's/^pr-closing-check: //')"
}

# check_base REF REPO: blocks unless the PR's base is the default branch
# (origin/HEAD without the origin prefix, else main); an unreadable base blocks
check_base() {
  local ref="$1" repo="$2" base def
  local args=(pr view "$ref")
  [ -n "$repo" ] && args+=(-R "$repo")
  args+=(--json baseRefName)
  lookup "PR $ref" gh "${args[@]}"
  base="$(jq -er '.baseRefName | strings | select(length > 0)' <<<"$LOOKUP_OUT" 2>/dev/null)" \
    || block "could not verify the base of PR $ref; blocking to be safe"
  def="$(cd "$CURDIR" && git symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null)" || def=""
  def="${def#origin/}"
  [ -n "$def" ] || def=main
  [ "$base" = "$def" ] || block "PR #$ref targets $base, not the default branch"
  return 0
}

# --- gates -----------------------------------------------------------------------
# Pass 1: gates that need no lookup, so a policy block never waits on the network.
k=0
while [ $k -lt ${#SHAPES[@]} ]; do
  IFS="$US" read -r kind f1 f2 f3 f4 f5 <<<"${SHAPES[k]}"
  while IFS= read -r d; do
    [ -n "$d" ] || continue
    use_dir "$d" || continue
    [ "$GH_ENV" = 1 ] && block "GH_REPO/GH_HOST in the command; blocking to be safe"
    case "$kind" in
      opaque) block "$f1" ;;
      rawmerge)
        [ "$POLICY" = auto ] || block "merge.policy is human; merges happen in the GitHub UI"
        block "use gh pr merge so the draft/checks gate can run" ;;
      merge)
        [ "$POLICY" = auto ] || block "merge.policy is human; merges happen in the GitHub UI"
        [ "$f2" = 1 ] && block "--admin bypasses branch protection"
        # gh pr merge "" is gh pr merge without ARG: the current branch's PR
        case "$f1" in ''|'""') block "name the PR explicitly (gh pr merge <number>) so the gate can check it" ;; esac
        [ "$f5" = 1 ] && block "could not verify which PR gh pr merge merges under xargs; blocking to be safe"
        is_dyn "$f1" && block "could not verify PR $f1; blocking to be safe"
        is_dyn "$f3" && block "could not verify the repo of PR $f1 ($f3); blocking to be safe" ;;
      settle)
        block "only a person approves or confirms a premise proposal; run it in a terminal or use the board page" ;;
      epic)
        block "only a person or the supervisor changes an epic; use the board page or a terminal" ;;
      move)
        is_dyn "$f1" && block "could not verify card #$f1; blocking to be safe"
        is_dyn "$f2" && block "could not verify the state card #$f1 moves to ($f2); blocking to be safe" ;;
    esac
  done <<<"${SHAPE_DIRS[k]}"
  k=$((k + 1))
done

# A function or trap body runs when it is called or fires, perhaps after a cd
# that comes later in the text, and it may run many times; with a directory
# change anywhere in the command, the hook cannot tell where it runs. This
# comes after pass 1, so a directory known to block still gives its reason.
[ "$DEFER" = 1 ] && [ "$CDSEEN" = 1 ] \
  && block "could not tell which directory the command runs in (a function or trap, and a cd); blocking to be safe"

# Pass 2: gates that read the board or the PR.
k=0
while [ $k -lt ${#SHAPES[@]} ]; do
  IFS="$US" read -r kind f1 f2 f3 f4 f5 <<<"${SHAPES[k]}"
  while IFS= read -r d; do
    [ -n "$d" ] || continue
    use_dir "$d" || continue
    case "$kind" in
      move) gate_move "$f1" "$f2" ;;
      merge)
        check_pr "$f1" "$f3"
        check_reviewed "$f1" "$f3"
        check_closing "$f1" "$f3"
        check_base "$f1" "$f3"
        for ref in $f4; do check_pr "$ref" "$f3"; check_reviewed "$ref" "$f3"; check_closing "$ref" "$f3"; check_base "$ref" "$f3"; done ;;
    esac
  done <<<"${SHAPE_DIRS[k]}"
  k=$((k + 1))
done

exit 0
