#!/usr/bin/env bash
#
# Plain-bash tests for the planner.provider and planner.model config keys.
#
# Usage: bash plugins/fleet-board/tests/test-architect-config.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
SCRIPT="${SCRIPT_DIR}/../scripts/config.sh"

unset FLEET_BOARD_CONFIG || true

PASS=0
FAIL=0
CLEANUP_DIRS=()
LAST_OUT=""
LAST_ERR=""
LAST_EXIT=0

cleanup() {
  for dir in ${CLEANUP_DIRS[@]+"${CLEANUP_DIRS[@]}"}; do
    rm -rf "$dir" 2>/dev/null || true
  done
}
trap cleanup EXIT

pass() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; printf '       %s\n' "$2"; }

make_repo() { # YAML body on arg 1
  local tmpdir
  tmpdir="$(mktemp -d)"
  git init -q "$tmpdir"
  git -C "$tmpdir" config user.email "test@example.com"
  git -C "$tmpdir" config user.name "Test User"
  printf 'board:\n  repo: a/b\n%s\n' "$1" > "$tmpdir/.fleet-board.yml"
  git -C "$tmpdir" add .fleet-board.yml
  git -C "$tmpdir" commit -q -m initial
  CLEANUP_DIRS+=("$tmpdir")
  REPO="$tmpdir"
}

run_config() { # key optional
  local out err
  out="$(mktemp)"; err="$(mktemp)"
  if [ -n "${1:-}" ]; then
    /bin/bash "$SCRIPT" --dir "$REPO" "$1" > "$out" 2> "$err"
  else
    /bin/bash "$SCRIPT" --dir "$REPO" > "$out" 2> "$err"
  fi
  LAST_EXIT=$?
  LAST_OUT="$(cat "$out")"; LAST_ERR="$(cat "$err")"
  rm -f "$out" "$err"
}

expect_invalid() { # NAME YAML MESSAGE
  make_repo "$2"
  run_config
  if [ "$LAST_EXIT" = "5" ]; then pass "$1: exit 5"; else fail "$1: exit 5" "got exit $LAST_EXIT"; fi
  case "$LAST_ERR" in
    *"$3"*) pass "$1: names the field" ;;
    *) fail "$1: names the field" "expected '$3' in: $LAST_ERR" ;;
  esac
}

echo "Test: architect provider and model config keys"

make_repo ''
run_config
if [ "$(printf '%s' "$LAST_OUT" | jq -cS '.architect')" = '{"model":null,"persona":null,"persona_append":null,"provider":"claude"}' ]; then pass "defaults: architect.provider claude, model, persona and persona_append null"; else fail "defaults: architect.provider claude, model, persona and persona_append null" "got '$LAST_OUT'"; fi
if [ "$(printf '%s' "$LAST_OUT" | jq 'has("planner")')" = "false" ]; then pass "defaults: no planner key is printed"; else fail "defaults: no planner key is printed" "planner present"; fi
if [ -z "$LAST_ERR" ]; then pass "defaults: no warning"; else fail "defaults: no warning" "$LAST_ERR"; fi

make_repo 'planner: { model: opus }'
run_config
if [ "$(printf '%s' "$LAST_OUT" | jq -r '.architect.model')" = "opus" ]; then pass "planner.model alone yields architect.model opus"; else fail "planner.model alone yields architect.model opus" "got '$LAST_OUT'"; fi
if [ "$LAST_ERR" = "fleet-board: warning: planner.model is now architect.model" ]; then pass "planner.model alone prints exactly one warning line"; else fail "planner.model alone prints exactly one warning line" "got '$LAST_ERR'"; fi
if [ "$(printf '%s' "$LAST_OUT" | jq 'has("planner")')" = "false" ]; then pass "planner.model alone: no planner key is printed"; else fail "planner.model alone: no planner key is printed" "planner present"; fi

make_repo 'planner: { model: opus }
architect: { model: sonnet }'
run_config
if [ "$(printf '%s' "$LAST_OUT" | jq -r '.architect.model')" = "sonnet" ]; then pass "both set: architect.model wins"; else fail "both set: architect.model wins" "got '$LAST_OUT'"; fi

make_repo 'planner: { provider: codex, model: gpt-x }
architect: { model: sonnet }'
run_config
if [ "$(printf '%s' "$LAST_OUT" | jq -c '[.architect.provider,.architect.model]')" = '["codex","sonnet"]' ]; then pass "keys fall back one by one"; else fail "keys fall back one by one" "got '$LAST_OUT'"; fi
if [ "$LAST_ERR" = "fleet-board: warning: planner.provider is now architect.provider" ]; then pass "only the fallen-back key warns"; else fail "only the fallen-back key warns" "got '$LAST_ERR'"; fi

make_repo 'architect: { provider: codex, model: gpt-x }'
run_config
if [ "$LAST_EXIT" = "0" ]; then pass "provider codex with string model is valid"; else fail "provider codex with string model is valid" "exit $LAST_EXIT: $LAST_ERR"; fi

expect_invalid "architect.provider gemini" 'architect: { provider: gemini }' "architect.provider must be claude or codex"
expect_invalid "architect.provider number" 'architect: { provider: 5 }' "architect.provider"
expect_invalid "architect.model number" 'architect: { model: 5 }' "architect.model"
expect_invalid "architect.model list" 'architect: { model: [a] }' "architect.model"

expect_invalid "planner.provider gemini" 'planner: { provider: gemini }' "planner.provider"
expect_invalid "planner.provider number" 'planner: { provider: 5 }' "planner.provider"
expect_invalid "planner.model number" 'planner: { model: 5 }' "planner.model"
expect_invalid "planner.model list" 'planner: { model: [a] }' "planner.model"

echo ""
printf 'passed: %d   failed: %d\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
