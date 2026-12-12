#!/usr/bin/env bash
# parse-report.sh - validate a fleet-board role report and convert it to JSON.
#
# Usage: parse-report.sh [--role implementor|reviewer|fixer|stage-reviewer|merger|checker|architect]
#                        [--mode after_merge|refusal|check|draft|record] [--commits-since-review <n>] <file>
#
# The report shape. This script is the enforced definition; the role
# agents and the manager follow it (line rules: see Pass 1 below):
#   ## Status          one word: done | blocked | clean | findings | not_reproducible
#   ## Findings        "- [Critical|Important|Minor] <text>" lines, or "- none"
#   ## For the card    free text, with optional "Out of scope:" and "Bugs found:"
#                      sub-lists and an optional "Blocked by: #N" line
#   role sections      ## PR, ## Resolutions (fixer), ## Acceptance map,
#                      ## Mutation, ## Claim check (reviewer)
#   exactly one line   VERIFIED: `<command>` -> <integer> <what it counts>
#                      (the integer is followed by whitespace or the line end)
#
# --role adds: the role's sections are required; Status is done|blocked for the
# implementor, done|blocked|not_reproducible for the fixer, clean|findings for
# the reviewer and the stage-reviewer; ## PR holds #<n> unless Status is
# blocked (implementor, fixer); reviewer and stage-reviewer clean means zero
# Critical and Important findings, findings means at least one; the reviewer's
# Acceptance map and the fixer's Resolutions have at least one entry. The
# stage-reviewer (a review stage's lighter reviewer) has no required role
# sections: no Acceptance map, Mutation or Claim check, just Status, Findings,
# For the card and one VERIFIED line.
# not_reproducible is a fourth, fixer-only status (the fixer re-ran the finding
# and could not reproduce it; ## PR holds #<n> as for done). With
# --commits-since-review <n> (the PR's own commits since the reviewed head,
# measured by the caller, which leaves out merges of the base and version-only
# commits), n > 0 rejects it: it is valid only when the fixer committed nothing.
# The merger (the role after a merge or a refused merge) has no required role
# sections and needs --mode: after_merge allows Status done|attention, refusal
# allows retry|fix|attention; any other status for the mode is rejected.
# The checker (the premise check, and the drafting of a follow-up) needs --mode
# check|draft. Status for mode check: go|needs|built|stale; for mode draft:
# duplicate|fixed|drafted. Role sections by status: needs and duplicate hold
# ## Card with exactly one #<n> (JSON card); built holds ## Evidence, one line
# "- <item number> :: `<command>` :: <output>" per acceptance item; fixed holds
# ## Evidence with one line "- `<command>` :: <output>"; stale holds ## What
# changed and optionally ## Proposed scope and ## Proposed acceptance, both or
# neither (the scope must name a repository path); drafted holds ## Why,
# ## Proposed scope, ## Proposed acceptance and optionally ## Repro
# "- `<command>` :: failed|passed :: <output>". The checker's JSON adds card,
# evidence, summary, proposal, why and repro as the status needs.
# The architect (the record session after a child of an epic merges) needs --mode
# record and Status recorded|no_change. Its role sections, all required (a present
# but empty one counts as missing): ## Built (a paragraph), ## Decisions and
# ## Departures ("- " bullets, or the single word none), ## Design (revised or
# unchanged), ## Intent (holds, or a paragraph) and ## Affects (card references C<n>
# or #<n>, separated by spaces or commas, or none). no_change carries no decision,
# departure, revised design or affected card. The JSON adds built, decisions,
# departures, design, intent (null for holds) and affects (card numbers).
# --mode is accepted only with --role merger, --role checker and --role architect.
# Section contents are checked whenever a section is present, with or without
# --role.
#
# On success prints one JSON object on stdout:
#   {status, findings, counts, for_the_card, out_of_scope, bugs, blocked_by, pr,
#    verified, acceptance_map, mutation, claim, resolutions}
# Role-specific fields are null when their section is absent.
#
# On failure prints one stderr line per problem, each prefixed "parse-report: ".
#
# Exit codes:
#   0 - the report is well formed; JSON on stdout
#   1 - the report is malformed; problems on stderr, nothing on stdout
#   2 - usage error (bad flag, unknown role, missing or unreadable file)

set -uo pipefail
unset CDPATH

USAGE="usage: parse-report.sh [--role implementor|reviewer|fixer|stage-reviewer|merger|checker|architect] [--mode after_merge|refusal|check|draft|record] [--commits-since-review <n>] <file>"

ROLE=""
MODE=""
FILE=""
COMMITS_SINCE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --role)
      if [ $# -lt 2 ]; then echo "parse-report: $USAGE" >&2; exit 2; fi
      ROLE="$2"
      shift 2
      ;;
    --mode)
      if [ $# -lt 2 ]; then echo "parse-report: $USAGE" >&2; exit 2; fi
      MODE="$2"
      shift 2
      ;;
    --commits-since-review)
      if [ $# -lt 2 ]; then echo "parse-report: $USAGE" >&2; exit 2; fi
      case "$2" in
        ''|*[!0-9]*) echo "parse-report: $USAGE" >&2; exit 2 ;;
      esac
      COMMITS_SINCE="$2"
      shift 2
      ;;
    -*)
      echo "parse-report: unknown flag: $1" >&2
      echo "parse-report: $USAGE" >&2
      exit 2
      ;;
    *)
      if [ -n "$FILE" ]; then echo "parse-report: $USAGE" >&2; exit 2; fi
      FILE="$1"
      shift
      ;;
  esac
done

if [ -z "$FILE" ]; then
  echo "parse-report: $USAGE" >&2
  exit 2
fi

case "$ROLE" in
  ""|implementor|reviewer|fixer|stage-reviewer|merger|checker|architect) ;;
  *)
    echo "parse-report: unknown role: $ROLE" >&2
    echo "parse-report: $USAGE" >&2
    exit 2
    ;;
esac

case "$ROLE:$MODE" in
  merger:after_merge|merger:refusal) ;;
  merger:"")
    echo "parse-report: role merger needs --mode after_merge|refusal" >&2
    exit 2
    ;;
  merger:*)
    echo "parse-report: unknown mode: $MODE" >&2
    echo "parse-report: $USAGE" >&2
    exit 2
    ;;
  checker:check|checker:draft) ;;
  checker:"")
    echo "parse-report: role checker needs --mode check|draft" >&2
    exit 2
    ;;
  checker:*)
    echo "parse-report: unknown mode: $MODE" >&2
    echo "parse-report: $USAGE" >&2
    exit 2
    ;;
  architect:record) ;;
  architect:"")
    echo "parse-report: role architect needs --mode record" >&2
    exit 2
    ;;
  architect:*)
    echo "parse-report: unknown mode: $MODE" >&2
    echo "parse-report: $USAGE" >&2
    exit 2
    ;;
  *:"") ;;
  *)
    echo "parse-report: --mode applies only to --role merger" >&2
    exit 2
    ;;
esac

if [ ! -f "$FILE" ] || [ ! -r "$FILE" ]; then
  echo "parse-report: cannot read file: $FILE" >&2
  exit 2
fi

# Pass 1 (awk): split the report into tab-separated records, one per line.
#   sec     <heading>                         a "## <heading>" line
#   status  <word>                            first non-blank line of ## Status
#   find    <severity> <text>                 a "- [Severity] text" finding
#   card    <line>                            a body line of ## For the card
#   oos     <title> <detail>                  an Out of scope: entry
#   bug     <title> <repro> <expected> <observed>
#   bugerr  <line>                            a Bugs found: entry of the wrong shape
#   blk     <N>                               a "Blocked by: #N" line
#   pr      <N>                               first #N inside ## PR
#   amap    <item> <test> <command> <reason> <docs>  an Acceptance map entry (unused fields empty)
#   mut     counts <k> <s> <i> | skipped      the ## Mutation line
#   claim   <key> <value> | skipped           a ## Claim check line
#   res     <finding> <outcome> <why>         a ## Resolutions entry
#   ver     <line>                            a VERIFIED: line, from anywhere
#   err     <message>                         a shape problem (the report is rejected)
#
# Input is normalized first: a trailing CR is dropped (CRLF files) and every
# tab becomes a space, so "##<tab>Status" and "-<tab>[Minor]" read as usual.
# Headings are trimmed: "##  Status " is ## Status.
#
# Line rules, per section (blank lines are ignored unless noted):
#   ## Status        exactly one non-blank line.
#   ## Findings      every line is "- [Critical|Important|Minor] <text>" or
#                    exactly "- none"; at least one of the two; never both.
#   ## For the card  free text. "Out of scope:" / "Bugs found:" open a sub-list
#                    whose entries are "- " lines directly under the header or
#                    the previous entry. A blank or text line ends the list. A
#                    header with no entry is an error. A "- " line that follows
#                    a list only after blank lines, or an indented "  - " line
#                    inside a list, is an error (it would otherwise be lost).
#                    Out of scope entry: "<title> :: <detail>", both non-empty, the detail holding
#                    a backticked check command (or the words "no testable check").
#                    Bug entry: "<title> :: repro: `<cmd>` :: expected: <x> ::
#                    observed: <y>", all non-empty, the repro backticked.
#   ## PR            first "#<n>" is the PR number.
#   ## Acceptance map  "- <item> -> <file>::<test name>", "- <item> -> UNMAPPED", "- <item> -> DOCS <path>",
#                    "- <item> -> CHECKED: `<command>`" or
#                    "- <item> -> NOT_APPLICABLE: <reason>" (split on the last " -> ").
#   ## Mutation      exactly one line: "killed: <n> survived: <n> invalid: <n>"
#                    or "skipped: review.mutation is off".
#   ## Claim check   one each of "claim: <text>", "command: `<cmd>`",
#                    "result: <text>", "matches: yes|no"; or only
#                    "skipped: review.verify_claim is off" or
#                    "skipped: the latest report predates the PR head".
#   ## Resolutions   "- <finding> :: fixed" or "- <finding> :: not fixed: <why>".
#                    The boundary is the first " :: " followed by an outcome, so
#                    " :: " may appear inside the finding and inside the why.
#   any heading      at most once.
# With a role, awk also checks (END): the PR number (implementor, fixer; not
# needed when Status is blocked), clean/findings against the counts
# (reviewer, stage-reviewer), and non-empty Acceptance map (reviewer) and Resolutions (fixer).
RECORDS="$(awk -v role="$ROLE" '
function trim(s) { sub(/^[ ]+/, "", s); sub(/[ ]+$/, "", s); return s }
function unquote(s) { s = trim(s); sub(/^`/, "", s); sub(/`$/, "", s); return s }
function err(m) { print "err\t" m }
function lastidx(s, t,    i, j) {
  i = 0
  while ((j = index(substr(s, i + 1), t)) > 0) i += j
  return i
}
function close_list() {
  if (sublist != "" && entries == 0) err("empty sub-list: " (sublist == "oos" ? "Out of scope:" : "Bugs found:"))
  sublist = ""
}
function stray(l) {
  err("stray list line in ## For the card (sub-list entries follow their header or the previous entry directly, unindented): " trim(l))
}
function emit_bug(entry,    n, p, prefixed, repro, expd, obsd) {
  n = split(entry, p, " :: ")
  prefixed = (p[2] ~ /^repro:/ && p[3] ~ /^expected:/ && p[4] ~ /^observed:/)
  repro = p[2]; sub(/^repro:/, "", repro); repro = unquote(repro)
  expd = p[3]; sub(/^expected:/, "", expd); expd = trim(expd)
  obsd = p[4]; sub(/^observed:/, "", obsd); obsd = trim(obsd)
  # The four-part check: title, repro, expected, observed, each non-empty.
  if (n != 4 || !prefixed || trim(p[1]) == "" || repro == "" || expd == "" || obsd == "") {
    print "bugerr\t" entry
    return
  }
  if (p[2] !~ /^repro:[ ]*`[^`]+`[ ]*$/) {
    err("bug repro must be a backticked command: " trim(p[1]))
    return
  }
  print "bug\t" trim(p[1]) "\t" repro "\t" expd "\t" obsd
}
# has_check_span DETAIL: true when the backticks pair up into single-backtick spans
# (an even number of backticks, none adjacent) and one span holds a non-blank
# character. file-followups.sh applies the same rule when it drafts Acceptance.
function has_check_span(d,    n, parts, i, b) {
  if (index(d, "``") > 0) return 0
  n = split(d, parts, "`")
  if (n % 2 == 0) return 0
  for (i = 2; i <= n; i += 2) {
    # U+00A0 and U+200B (as UTF-8 bytes) are blank, like file-followups.sh
    b = parts[i]
    gsub("\302\240", "", b)
    gsub("\342\200\213", "", b)
    if (b ~ /[^ \t]/) return 1
  }
  return 0
}
function emit_oos(entry,    i, t, d) {
  i = index(entry, " :: ")
  t = (i > 0) ? trim(substr(entry, 1, i - 1)) : ""
  d = (i > 0) ? trim(substr(entry, i + 4)) : ""
  if (t == "" || d == "") { err("out of scope entry needs <title> :: <detail>: " entry); return }
  if (!has_check_span(d) && tolower(d) !~ /(^|[^a-z])no testable check([^a-z]|$)/) {
    err("out of scope entry needs a backticked check command or the words no testable check: " entry); return
  }
  print "oos\t" t "\t" d
}
# res_split ENTRY: find the first " :: " followed by an outcome; sets RES_ITEM
# and RES_TAIL and returns 1, or returns 0.
function res_split(entry,    off, j, tail) {
  off = 0
  while ((j = index(substr(entry, off + 1), " :: ")) > 0) {
    off += j
    tail = substr(entry, off + 4)
    if (tail ~ /^fixed[ ]*$/ || tail ~ /^not fixed:[ ]*[^ ]/) {
      RES_ITEM = trim(substr(entry, 1, off - 1))
      RES_TAIL = trim(tail)
      return 1
    }
  }
  return 0
}
{
  line = $0
  sub(/\r$/, "", line)
  gsub(/\t/, " ", line)
  t = trim(line)
}
line ~ /^VERIFIED:/ { print "ver\t" line; next }
line ~ /^## / {
  if (sec == "For the card") close_list()
  sec = trim(substr(line, 4))
  if (sec in seen) err("duplicate section: ## " sec)
  seen[sec] = 1
  sublist = ""; after = ""
  print "sec\t" sec
  next
}
sec == "Status" {
  if (t == "") next
  if (status == "" && !status_seen) { status = t; status_seen = 1; print "status\t" t }
  else err("## Status must be one line, extra line: " t)
  next
}
sec == "Findings" {
  if (t == "") next
  if (t == "- none") { nones++; next }
  if (t ~ /^- \[(Critical|Important|Minor)\] +[^ ]/ && substr(line, 1, 3) == "- [") {
    sev = substr(t, 4, index(t, "]") - 4)
    print "find\t" sev "\t" trim(substr(t, index(t, "]") + 1))
    nfind++; sevs[sev]++
  } else {
    err("malformed finding line: " t); fbad++
  }
  next
}
sec == "For the card" {
  print "card\t" line
  if (line ~ /^Out of scope:[ ]*$/) { close_list(); sublist = "oos"; entries = 0; after = ""; next }
  if (line ~ /^Bugs found:[ ]*$/) { close_list(); sublist = "bug"; entries = 0; after = ""; next }
  if (sublist != "" && substr(line, 1, 2) == "- ") {
    entries++
    entry = trim(substr(line, 3))
    if (sublist == "bug") emit_bug(entry)
    else emit_oos(entry)
    next
  }
  if (sublist != "" && line ~ /^ +- /) { stray(line); next }
  if (t == "") {
    if (sublist != "") { after = sublist; close_list() }
    next
  }
  if (after != "" && line ~ /^ *- /) { stray(line); next }
  # Any other text line ends the current sub-list.
  close_list(); after = ""
  if (line ~ /^Blocked by: #[0-9]+/) {
    match(line, /#[0-9]+/)
    print "blk\t" substr(line, RSTART + 1, RLENGTH - 1)
  }
  next
}
role == "checker" && (sec == "Card" || sec == "Evidence" || sec == "What changed" || sec == "Proposed scope" || sec == "Proposed acceptance" || sec == "Why" || sec == "Repro") {
  if (t == "") next
  if (sec == "Card") { rest = line; while (match(rest, /[#C][0-9]+/)) { print "cnum\t" substr(rest, RSTART + 1, RLENGTH - 1); rest = substr(rest, RSTART + RLENGTH) } }
  else if (sec == "Evidence") print "evl\t" t
  else if (sec == "What changed") print "wch\t" t
  else if (sec == "Proposed scope") print "psc\t" t
  else if (sec == "Proposed acceptance") print "pac\t" t
  else if (sec == "Why") print "why\t" t
  else print "rep\t" t
  next
}
role == "architect" && (sec == "Built" || sec == "Decisions" || sec == "Departures" || sec == "Design" || sec == "Intent" || sec == "Affects") {
  if (t == "") next
  if (sec == "Built") print "abt\t" t
  else if (sec == "Decisions") print "adc\t" t
  else if (sec == "Departures") print "adp\t" t
  else if (sec == "Design") print "ads\t" t
  else if (sec == "Intent") print "ain\t" t
  else print "aaf\t" t
  next
}
sec == "PR" {
  if (!pr_seen && match(line, /#[0-9]+/)) { print "pr\t" substr(line, RSTART + 1, RLENGTH - 1); pr_seen = 1 }
  next
}
sec == "Acceptance map" {
  if (t == "") next
  ok = 0
  cmd = ""
  why = ""
  docs = ""
  if (substr(line, 1, 2) == "- ") {
    entry = trim(substr(line, 3))
    # A command or a reason may hold an arrow, so these two forms split at
    # their own keyword, before the last-arrow rule can read one as a test.
    i = index(entry, " -> CHECKED: ")
    k = index(entry, " -> NOT_APPLICABLE: ")
    if (i == 0 || (k > 0 && k < i)) i = k
    if (i == 0) i = lastidx(entry, " -> ")
    if (i > 0) {
      item = trim(substr(entry, 1, i - 1))
      tt = trim(substr(entry, i + 4))
      j = index(tt, "::")
      if (tolower(substr(tt, 1, 8)) == "checked:") {
        rest = trim(substr(tt, 9))
        if (substr(tt, 1, 8) == "CHECKED:" && item != "" && rest ~ /^`[^`]+`$/ && trim(unquote(rest)) != "") { ok = 1; cmd = unquote(rest); tt = "" }
      } else if (tolower(substr(tt, 1, 15)) == "not_applicable:") {
        why = trim(substr(tt, 16))
        if (substr(tt, 1, 15) == "NOT_APPLICABLE:" && item != "" && why != "") { ok = 1; tt = "" }
      } else if (tolower(substr(tt, 1, 5)) == "docs " || tolower(tt) == "docs") {
        rest = trim(substr(tt, 5))
        if (substr(tt, 1, 5) == "DOCS " && item != "" && rest != "" && index(rest, " ") == 0 && index(rest, "::") == 0) { ok = 1; docs = rest; tt = "" }
      } else if (item != "" && (tt == "UNMAPPED" || (j > 1 && j < length(tt) - 1))) ok = 1
    }
  }
  if (!ok) { err("malformed ## Acceptance map line: " t); next }
  if (tt == "UNMAPPED") tt = ""
  print "amap\t" item "\t" tt "\t" cmd "\t" why "\t" docs
  namap++
  next
}
sec == "Mutation" {
  if (t == "") next
  if (t ~ /^killed: [0-9]+ survived: [0-9]+ invalid: [0-9]+$/) {
    split(t, w, " ")
    print "mut\tcounts\t" w[2] "\t" w[4] "\t" w[6]
    nmut++
  } else if (t == "skipped: review.mutation is off") {
    print "mut\tskipped"
    nmut++
  } else {
    err("malformed ## Mutation line: " t)
  }
  next
}
sec == "Claim check" {
  if (t == "") next
  if (t == "skipped: review.verify_claim is off" || t == "skipped: the latest report predates the PR head") { print "claim\tskipped"; cskip++; next }
  if (t ~ /^(claim|command|result|matches):/) {
    key = substr(t, 1, index(t, ":") - 1)
    val = trim(substr(t, index(t, ":") + 1))
    ckeys[key]++
    if (key == "command") {
      if (val !~ /^`[^`]+`$/) { err("## Claim check command must be one backticked command: " val); next }
      val = unquote(val)
    } else if (key == "matches") {
      if (val != "yes" && val != "no") { err("## Claim check matches must be yes or no: " val); next }
    } else if (val == "") {
      err("malformed ## Claim check line: " t); next
    }
    print "claim\t" key "\t" val
    next
  }
  err("malformed ## Claim check line: " t)
  next
}
sec == "Resolutions" {
  if (t == "") next
  if (substr(line, 1, 2) == "- " && res_split(trim(substr(line, 3))) && RES_ITEM != "") {
    outcome = RES_TAIL
    why = ""
    if (outcome ~ /^not fixed:/) { why = trim(substr(outcome, 11)); outcome = "not fixed" }
    else outcome = "fixed"
    print "res\t" RES_ITEM "\t" outcome "\t" why
    nres++
  } else {
    err("malformed ## Resolutions line (want - <finding> :: fixed | not fixed: <why>): " t)
  }
  next
}
END {
  if (sec == "For the card") close_list()
  if ("Findings" in seen) {
    if (nfind == 0 && nones == 0 && fbad == 0)
      err("## Findings needs \"- none\" or at least one \"- [Critical|Important|Minor] <text>\" line")
    if (nfind > 0 && nones > 0) err("## Findings mixes \"- none\" with findings")
  }
  if ("Mutation" in seen && nmut != 1)
    err("## Mutation needs exactly one \"killed: <n> survived: <n> invalid: <n>\" or \"skipped: review.mutation is off\" line")
  if ("Claim check" in seen) {
    full = (ckeys["claim"] == 1 && ckeys["command"] == 1 && ckeys["result"] == 1 && ckeys["matches"] == 1)
    nk = ckeys["claim"] + ckeys["command"] + ckeys["result"] + ckeys["matches"]
    if (!((cskip == 0 && full) || (cskip == 1 && nk == 0)))
      err("## Claim check needs one each of claim:, command:, result: and matches:, or only \"skipped: review.verify_claim is off\"")
  }
  if ((role == "implementor" || role == "fixer") && ("PR" in seen) && !pr_seen && status != "blocked")
    err("role " role " requires a PR number (#<n>) in ## PR unless status is blocked")
  if (role == "reviewer" || role == "stage-reviewer") {
    ci = sevs["Critical"] + sevs["Important"]
    if (status == "clean" && ci > 0) err("status clean needs zero Critical and Important findings, found " ci)
    if (status == "findings" && ci == 0) err("status findings needs at least one Critical or Important finding")
    if (role == "reviewer" && ("Acceptance map" in seen) && namap == 0) err("role reviewer requires at least one ## Acceptance map entry")
  }
  if (role == "fixer" && ("Resolutions" in seen) && nres == 0)
    err("role fixer requires at least one ## Resolutions entry")
}
' "$FILE")"

# Pass 2 (bash): validate.
TAB="$(printf '\t')"
SECTIONS="|"
STATUS=""
VER_COUNT=0
VER_LINE=""
BUG_ERRORS=0
SHAPE_ERRORS=()
CARD_COUNT=0; CARD_N=""; EVL=(); WCH=""; PSC=""; PAC=""; WHY=""; REP=()
A_BUILT=""; A_DEC=""; A_DEP=""; A_DES=""; A_INT=""; A_AFF=""
NL='
'
while IFS= read -r rec; do
  kind="${rec%%"$TAB"*}"
  rest="${rec#*"$TAB"}"
  case "$kind" in
    sec) SECTIONS="${SECTIONS}${rest}|" ;;
    status) [ -z "$STATUS" ] && STATUS="$rest" ;;
    ver) VER_COUNT=$((VER_COUNT + 1)); VER_LINE="$rest" ;;
    bugerr) BUG_ERRORS=$((BUG_ERRORS + 1)) ;;
    err) SHAPE_ERRORS+=("$rest") ;;
    cnum) CARD_COUNT=$((CARD_COUNT + 1)); CARD_N="$rest" ;;
    evl) EVL+=("$rest") ;;
    rep) REP+=("$rest") ;;
    wch) WCH="${WCH:+$WCH$NL}$rest" ;;
    psc) PSC="${PSC:+$PSC$NL}$rest" ;;
    pac) PAC="${PAC:+$PAC$NL}$rest" ;;
    why) WHY="${WHY:+$WHY$NL}$rest" ;;
    abt) A_BUILT="${A_BUILT:+$A_BUILT$NL}$rest" ;;
    adc) A_DEC="${A_DEC:+$A_DEC$NL}$rest" ;;
    adp) A_DEP="${A_DEP:+$A_DEP$NL}$rest" ;;
    ads) A_DES="${A_DES:+$A_DES$NL}$rest" ;;
    ain) A_INT="${A_INT:+$A_INT$NL}$rest" ;;
    aaf) A_AFF="${A_AFF:+$A_AFF$NL}$rest" ;;
  esac
done <<EOF
$RECORDS
EOF

ERRORS=()
has_section() { case "$SECTIONS" in *"|$1|"*) return 0 ;; esac; return 1; }

for s in "Status" "Findings" "For the card"; do
  has_section "$s" || ERRORS+=("missing section: ## $s")
done

if has_section "Status"; then
  case "$STATUS" in
    done|blocked|clean|findings|not_reproducible) ;;
    retry|fix|attention) [ -n "$ROLE" ] || ERRORS+=("unknown status: $STATUS") ;;
    go|needs|built|stale|duplicate|fixed|drafted) [ "$ROLE" = checker ] || ERRORS+=("unknown status: $STATUS") ;;
    recorded|no_change) [ "$ROLE" = architect ] || ERRORS+=("unknown status: $STATUS") ;;
    *) ERRORS+=("unknown status: $STATUS") ;;
  esac
  # Status values by role; an unknown word is reported once, above.
  case "$ROLE:$STATUS" in
    implementor:not_reproducible|reviewer:not_reproducible|stage-reviewer:not_reproducible|implementor:retry|implementor:fix|implementor:attention|fixer:retry|fixer:fix|fixer:attention|reviewer:retry|reviewer:fix|reviewer:attention|stage-reviewer:retry|stage-reviewer:fix|stage-reviewer:attention) ERRORS+=("role $ROLE does not allow status: $STATUS") ;;
    implementor:clean|implementor:findings|fixer:clean|fixer:findings|reviewer:done|reviewer:blocked|stage-reviewer:done|stage-reviewer:blocked)
      ERRORS+=("role $ROLE does not allow status: $STATUS") ;;
    checker:*)
      case "$MODE:$STATUS" in
        check:go|check:needs|check:built|check:stale|draft:duplicate|draft:fixed|draft:drafted) ;;
        *) ERRORS+=("checker status $STATUS is not allowed in mode $MODE") ;;
      esac ;;
    architect:*)
      case "$MODE:$STATUS" in
        record:recorded|record:no_change) ;;
        *) ERRORS+=("architect status $STATUS is not allowed in mode $MODE") ;;
      esac ;;
    merger:*)
      case "$MODE:$STATUS" in
        after_merge:done|after_merge:attention|refusal:retry|refusal:fix|refusal:attention) ;;
        *:clean|*:findings|*:blocked|*:not_reproducible|*:done|*:retry|*:fix|*:attention)
          ERRORS+=("role $ROLE does not allow status: $STATUS in mode $MODE") ;;
      esac ;;
  esac
fi

# not_reproducible (fixer only) is valid only when the fixer made no commit since
# the reviewed head; the caller passes the count it measured, since a report
# cannot know it.
if [ "$STATUS" = "not_reproducible" ] && [ -n "$COMMITS_SINCE" ] && [ "$COMMITS_SINCE" -gt 0 ]; then
  ERRORS+=("status not_reproducible needs no commits since the reviewed head, found $COMMITS_SINCE")
fi

VER_RE='^VERIFIED:[[:space:]]+`([^`]+)`[[:space:]]+(->|→)[[:space:]]+(-?[0-9]+)([[:space:]]|$)'
VER_CMD=""
VER_NUM=""
if [ "$VER_COUNT" -ne 1 ]; then
  ERRORS+=("expected exactly one VERIFIED: line, found $VER_COUNT")
elif [[ "$VER_LINE" =~ $VER_RE ]]; then
  VER_CMD="${BASH_REMATCH[1]}"
  VER_NUM="${BASH_REMATCH[3]}"
else
  ERRORS+=("VERIFIED line needs a backticked command and an integer after ->")
fi

if [ "$BUG_ERRORS" -gt 0 ]; then
  ERRORS+=("bug entry needs title, repro, expected, observed")
fi

case "$ROLE" in
  implementor) REQUIRED="PR" ;;
  fixer) REQUIRED="PR|Resolutions" ;;
  reviewer) REQUIRED="Acceptance map|Mutation|Claim check" ;;
  *) REQUIRED="" ;;
esac
if [ -n "$REQUIRED" ]; then
  OLD_IFS="$IFS"
  IFS="|"
  for s in $REQUIRED; do
    IFS="$OLD_IFS"
    has_section "$s" || ERRORS+=("role $ROLE requires ## $s")
  done
  IFS="$OLD_IFS"
fi

if [ "${#SHAPE_ERRORS[@]}" -gt 0 ]; then
  ERRORS+=("${SHAPE_ERRORS[@]}")
fi

# The checker's role sections, by status. EXTRA holds the records that pass 3
# adds for the parsed entries (evi, rep).
EXTRA=""
if [ "$ROLE" = checker ]; then
  need() { has_section "$1" || { ERRORS+=("checker report needs ## $1 for status $STATUS"); return 1; }; }
  EV_BUILT_RE='^-[[:space:]]+([0-9]+)[[:space:]]+::[[:space:]]+`([^`]+)`[[:space:]]+::[[:space:]]+(.+)$'
  EV_ITEM_RE='^-[[:space:]]+[0-9]+[[:space:]]+::'
  EV_FIXED_RE='^-[[:space:]]+`([^`]+)`[[:space:]]+::[[:space:]]+(.+)$'
  REP_RE='^-[[:space:]]+`([^`]+)`[[:space:]]+::[[:space:]]+(failed|passed)[[:space:]]+::[[:space:]]+(.+)$'
  # Checks both proposed sections: a scope that names a path, and an acceptance bullet.
  check_proposal() {
    local line any=0 scope_paths
    scope_paths="$(. "$(dirname "$0")/board-lib.sh" 2>/dev/null; fb_card_scope_paths "$(printf '## Scope\n%s\n' "$PSC")")"
    [ "$scope_paths" = "[]" ] || [ -z "$scope_paths" ] && ERRORS+=("## Proposed scope names no repository path")
    while IFS= read -r line; do
      case "$line" in "- "*) any=1 ;; esac
    done <<EOT
$PAC
EOT
    [ "$any" -eq 1 ] || ERRORS+=("## Proposed acceptance has no bullet")
  }
  case "$MODE:$STATUS" in
    check:needs|draft:duplicate)
      if need "Card" && [ "$CARD_COUNT" -ne 1 ]; then
        ERRORS+=("## Card must hold exactly one card number (#<n>)")
      fi ;;
    check:built)
      if need "Evidence"; then
        if [ "${#EVL[@]}" -eq 0 ]; then
          ERRORS+=("## Evidence has no entry")
        else
          for e in "${EVL[@]}"; do
            if [[ "$e" =~ $EV_BUILT_RE ]]; then
              EXTRA="${EXTRA}evi${TAB}${BASH_REMATCH[1]}${TAB}${BASH_REMATCH[2]}${TAB}${BASH_REMATCH[3]}
"
            elif [[ "$e" =~ $EV_ITEM_RE ]]; then
              ERRORS+=("malformed ## Evidence line (want - <number> :: \`<command>\` :: <output>): $e")
            else
              ERRORS+=("## Evidence item must be an acceptance item number")
            fi
          done
        fi
      fi ;;
    draft:fixed)
      if need "Evidence"; then
        if [ "${#EVL[@]}" -eq 0 ]; then
          ERRORS+=("## Evidence has no entry")
        else
          for e in "${EVL[@]}"; do
            if [[ "$e" =~ $EV_FIXED_RE ]]; then
              EXTRA="${EXTRA}evi${TAB}${TAB}${BASH_REMATCH[1]}${TAB}${BASH_REMATCH[2]}
"
            else
              ERRORS+=("malformed ## Evidence line (want - \`<command>\` :: <output>): $e")
            fi
          done
        fi
      fi ;;
    check:stale)
      need "What changed" >/dev/null
      if has_section "Proposed scope" && has_section "Proposed acceptance"; then
        check_proposal
      elif has_section "Proposed scope" || has_section "Proposed acceptance"; then
        ERRORS+=("## Proposed scope and ## Proposed acceptance must both be present or both absent")
      fi ;;
    draft:drafted)
      need "Why" >/dev/null
      need "Proposed scope" >/dev/null
      need "Proposed acceptance" >/dev/null
      if has_section "Proposed scope" && has_section "Proposed acceptance"; then check_proposal; fi
      if has_section "Repro"; then
        if [ "${#REP[@]}" -ne 1 ]; then
          ERRORS+=("## Repro must hold exactly one entry (- \`<command>\` :: failed|passed :: <output>)")
        elif [[ "${REP[0]}" =~ $REP_RE ]]; then
          EXTRA="${EXTRA}rpr${TAB}${BASH_REMATCH[1]}${TAB}${BASH_REMATCH[2]}${TAB}${BASH_REMATCH[3]}
"
        else
          ERRORS+=("malformed ## Repro line (want - \`<command>\` :: failed|passed :: <output>): ${REP[0]}")
        fi
      fi ;;
  esac
fi

# The architect's role sections. A_DECS, A_DEPS hold the bullets (one per line),
# A_INTENT the paragraph ("" for holds), A_AFFECTS the card numbers.
A_DECS=""; A_DEPS=""; A_INTENT=""; A_AFFECTS=""
if [ "$ROLE" = architect ]; then
  a_need() { has_section "$1" && [ -n "$2" ] || { ERRORS+=("architect report needs ## $1"); return 1; }; }
  # a_bullets <section> <lines>: prints the bullet texts; "none" or "- none" alone prints
  # nothing. A none among bullets, or a line that is not a "- " bullet, is refused.
  a_bullets() {
    local line out="" bad=0
    case "$2" in none|"- none") return 0 ;; esac
    while IFS= read -r line; do
      case "$line" in
        "- none") bad=1 ;;
        "- "*) line="${line#- }"; line="${line#"${line%%[! ]*}"}"; out="${out:+$out$NL}$line" ;;
        *) bad=1 ;;
      esac
    done <<EOT
$2
EOT
    [ "$bad" -eq 0 ] || return 1
    printf '%s' "$out"
  }
  if a_need "Built" "$A_BUILT"; then :; fi
  if a_need "Decisions" "$A_DEC"; then
    A_DECS="$(a_bullets Decisions "$A_DEC")" || ERRORS+=("## Decisions must be bullets or none")
  fi
  if a_need "Departures" "$A_DEP"; then
    A_DEPS="$(a_bullets Departures "$A_DEP")" || ERRORS+=("## Departures must be bullets or none")
  fi
  if a_need "Design" "$A_DES"; then
    case "$A_DES" in revised|unchanged) ;; *) ERRORS+=("## Design must be revised or unchanged") ;; esac
  fi
  if a_need "Intent" "$A_INT"; then
    # "holds", in any case and with one closing full stop, is holds; anything else is the paragraph
    case "$(printf '%s' "$A_INT" | tr '[:upper:]' '[:lower:]')" in holds|holds.) ;; *) A_INTENT="$A_INT" ;; esac
  fi
  if a_need "Affects" "$A_AFF"; then
    if [ "$A_AFF" != none ]; then
      a_ok=1
      # one ref per line (never word-split by the shell, so a * cannot glob)
      while IFS= read -r ref; do
        [ -n "$ref" ] || continue
        case "$ref" in
          C[0-9]*|"#"[0-9]*)
            n="${ref#?}"
            case "$n" in ''|*[!0-9]*|0*) a_ok=0 ;; *) A_AFFECTS="${A_AFFECTS:+$A_AFFECTS }$n" ;; esac ;;
          *) a_ok=0 ;;
        esac
      done <<EOT
$(printf '%s\n' "$A_AFF" | tr ', ' '\n\n')
EOT
      [ -n "$A_AFFECTS" ] || a_ok=0
      [ "$a_ok" -eq 1 ] || { ERRORS+=("## Affects must list cards (C<n> or #<n>) or none"); A_AFFECTS=""; }
    fi
  fi
  if [ "$STATUS" = no_change ] && { [ -n "$A_DECS" ] || [ -n "$A_DEPS" ] || [ "$A_DES" = revised ] || [ -n "$A_AFFECTS" ]; }; then
    ERRORS+=("architect status no_change cannot carry decisions, departures, a revised design or affected cards")
  fi
fi

if [ "${#ERRORS[@]}" -gt 0 ]; then
  for e in "${ERRORS[@]}"; do
    echo "parse-report: $e" >&2
  done
  exit 1
fi

# Pass 3 (jq): assemble the JSON from the records.
printf '%s\n%s\n' "$RECORDS" "$EXTRA" | jq -Rn \
  --arg role "$ROLE" \
  --arg card_n "$CARD_N" --arg why "$WHY" --arg wch "$WCH" --arg psc "$PSC" --arg pac "$PAC" \
  --arg a_built "$A_BUILT" --arg a_decs "$A_DECS" --arg a_deps "$A_DEPS" --arg a_des "$A_DES" \
  --arg a_intent "$A_INTENT" --arg a_affects "$A_AFFECTS" \
  --arg ver_line "$VER_LINE" \
  --arg ver_cmd "$VER_CMD" \
  --arg ver_num "$VER_NUM" '
  [inputs | select(length > 0) | split("\t")] as $r
  | def recs($k): [$r[] | select(.[0] == $k)];
    def nul: if . == "" then null else . end;
    def has($s): any($r[]; .[0] == "sec" and .[1] == $s);
    (recs("find") | map({severity: .[1], text: .[2]})) as $findings
  | {
      status: (recs("status") | .[0][1]),
      findings: $findings,
      counts: {
        critical: ($findings | map(select(.severity == "Critical")) | length),
        important: ($findings | map(select(.severity == "Important")) | length),
        minor: ($findings | map(select(.severity == "Minor")) | length)
      },
      for_the_card: (recs("card") | map(.[1] // "") | join("\n")
                     | sub("^\n+"; "") | sub("\n+$"; "")),
      out_of_scope: (recs("oos") | map({title: .[1], detail: (.[2] // "")})),
      bugs: (recs("bug") | map({title: .[1], repro: .[2], expected: .[3], observed: .[4]})),
      blocked_by: (recs("blk") | if length > 0 then (.[0][1] | tonumber) else null end),
      pr: (recs("pr") | if length > 0 then (.[0][1] | tonumber) else null end),
      verified: {command: $ver_cmd, number: ($ver_num | tonumber), line: $ver_line},
      acceptance_map: (if has("Acceptance map")
                       then recs("amap") | map({item: .[1], test: ((.[2] // "") | nul)}
                                               + (if (.[3] // "") != "" then {command: .[3]} else {} end)
                                               + (if (.[4] // "") != "" then {not_applicable: .[4]} else {} end)
                                               + (if (.[5] // "") != "" then {docs: .[5]} else {} end))
                       else null end),
      mutation: (recs("mut") as $m
                 | if ($m | length) == 0 then null
                   elif $m[0][1] == "skipped" then {skipped: true}
                   else {killed: ($m[0][2] | tonumber), survived: ($m[0][3] | tonumber),
                         invalid: ($m[0][4] | tonumber)}
                   end),
      claim: (recs("claim") as $c
              | if ($c | length) == 0 then null
                elif any($c[]; .[1] == "skipped") then {skipped: true}
                else
                  def field($k): ([$c[] | select(.[1] == $k) | (.[2] // "")] | .[0]);
                  {claim: field("claim"), command: field("command"), result: field("result"),
                   matches: (field("matches") | if . == "yes" then true elif . == "no" then false else null end)}
                end),
      resolutions: (if has("Resolutions")
                    then recs("res") | map({finding: .[1], outcome: (.[2] // ""), why: ((.[3] // "") | nul)})
                    else null end)
    }
  + (if $role != "architect" then {} else
      def lines: split("\n") | map(select(length > 0));
      {built: $a_built, decisions: ($a_decs | lines), departures: ($a_deps | lines), design: $a_des,
       intent: (if $a_intent == "" then null else $a_intent end),
       affects: ($a_affects | split(" ") | map(select(length > 0) | tonumber) | unique)}
    end)
  + (if $role != "checker" then {} else
      (($pac | split("\n") | map(select(startswith("- ")) | .[2:] | sub("^ +"; "") | sub(" +$"; ""))) ) as $acc
      | ({scope: $psc, acceptance: $acc}) as $prop
      | (recs("status") | .[0][1]) as $st
      | (if $st == "needs" or $st == "duplicate" then {card: ($card_n | tonumber)} else {} end)
      + (if $st == "built" then {evidence: (recs("evi") | map({item: (.[1] | tonumber), command: .[2], output: .[3]}))}
         elif $st == "fixed" then {evidence: (recs("evi") | map({command: .[2], output: .[3]}))} else {} end)
      + (if $st == "stale" then {summary: $wch, proposal: (if has("Proposed scope") then $prop else null end)} else {} end)
      + (if $st == "drafted" then {why: $why, proposal: $prop,
           repro: (recs("rpr") | if length > 0 then {command: .[0][1], result: .[0][2], output: .[0][3]} else null end)} else {} end)
    end)'
