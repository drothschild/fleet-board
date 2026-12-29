#!/usr/bin/env bash
# The shipped planner persona must say the planner never creates, moves or
# edits cards, and must point the user at the Draft cards button.
# Usage: bash plugins/fleet-board/tests/test-architect-persona-no-card-edits.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
PERSONA="${SCRIPT_DIR}/../skills/architect/references/persona.md"
PASS=0; FAIL=0
pass() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; printf '       %s\n' "$2"; }

# Working rules section only.
rules="$(awk '/^## /{s=($0=="## Working rules")} s' "$PERSONA" 2>/dev/null)"

t1="the shipped persona has a working rule saying the planner never creates, moves or edits cards"
if printf '%s\n' "$rules" | grep -Eic '^- .*never creates?, moves? or edits? cards' >/dev/null; then pass "$t1"
else fail "$t1" "no working rule matching 'never create, move or edit cards'"; fi

t2="the shipped persona tells the user to press Draft cards to turn the conversation into cards"
if grep -Eiq 'press[^.]*Draft cards[^.]*(conversation|into cards)|(conversation|into cards)[^.]*press[^.]*Draft cards' "$PERSONA"; then pass "$t2"
else fail "$t2" "no instruction to press Draft cards"; fi

t3="the shipped persona holds the sentence 'You never create, move or edit cards'"
if grep -Fq 'You never create, move or edit cards' "$PERSONA"; then pass "$t3"
else fail "$t3" "sentence missing"; fi

t4="the shipped persona names card-<slug>.json for the outbox"
if grep -Fq 'card-<slug>.json' "$PERSONA"; then pass "$t4"
else fail "$t4" "card-<slug>.json not named"; fi

echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
