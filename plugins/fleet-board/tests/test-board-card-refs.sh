#!/usr/bin/env bash
#
# Plain-bash tests: cards are written C<n> (pull requests stay #<n>) on the board page, and
# C<n> is accepted as input beside #<n> by the dependency parser and the checker's report parser.
# Usage: bash plugins/fleet-board/tests/test-board-card-refs.sh

set -uo pipefail
unset CDPATH
DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
SCRIPTS="$DIR/../scripts"
BASH_EXE="/bin/bash"; [ -x "$BASH_EXE" ] || BASH_EXE="bash"
FAILS=0
TMPD="$(mktemp -d)"
trap 'rm -rf "$TMPD"' EXIT
ok() { echo "ok - $1"; }
bad() { FAILS=$((FAILS + 1)); echo "FAIL - $1: $2"; }

# --- the board page ---
if command -v node >/dev/null 2>&1; then
DIR="$DIR" node - <<'JS' || FAILS=$((FAILS + 1))
"use strict";
const assert = require("node:assert/strict");
const path = require("node:path");
const loadBoard = require(path.join(process.env.DIR, "board-interaction-harness.js"));
const JS = path.join(process.env.DIR, "../scripts/board-web/static/board.js");
const states = [{key: "backlog", name: "Backlog"}, {key: "ready", name: "Ready"}, {key: "in_review", name: "In review"}, {key: "done", name: "Done"}];
const mk = (number, extra) => ({number, title: "Card " + number, body: "", labels: [], comments: [],
  acceptance: [], blocked_by: [], blocks: [], state: "ready", known: true, ...extra});
let fails = 0;
async function test(name, fn) {
  try { await fn(); console.log("ok - " + name); }
  catch (e) { fails++; console.log("FAIL - " + name + ": " + e.message); }
}
function setup(cards) {
  return loadBoard(JS, async (url) => {
    let data = {}, m;
    if (url.split("?")[0] === "/api/board") data = {repo: "acme/toy", states, cards: cards.map(c => ({...c})), run: {state: "idle"}};
    else if ((m = /^\/api\/cards\/(\d+)$/.exec(url))) data = {...cards.find(c => c.number === Number(m[1]))};
    return {ok: true, status: 200, json: async () => data};
  });
}
const text = n => (n.textContent || "") + (n.children || []).map(text).join("");
const tiles = h => h.$("board").all().filter(n => n.classList.contains("card-id"));
const cards = [
  mk(12, {pr_url: "https://github.com/acme/toy/pull/530", state: "in_review", blocked_by: [4],
    comments: [{id: 1, author: "a", created_at: "2026-01-01T00:00:00Z", body: "see #12 for more"}]}),
  mk(4, {state: "ready"}),
  mk(8, {stacked_on: 7, state: "in_review"}),
  mk(7, {state: "in_review"}),
];

(async () => {
  await test("A tile for card 12 shows C12 and does not show #12", async () => {
    const h = setup(cards); await h.flush();
    const t = tiles(h).map(text).find(s => /12/.test(s));
    assert.ok(t, "no tile for 12");
    assert.ok(t.includes("C12"), t);
    assert.ok(!t.includes("#12"), t);
  });
  await test("The drawer's heading for card 12 starts C12", async () => {
    const h = setup(cards); await h.flush();
    await h.ctx.openDrawer(12); await h.flush();
    assert.ok(h.$("dr-num").textContent.startsWith("C12"), h.$("dr-num").textContent);
  });
  await test("A card depending on card 4 shows depends on C4 in the drawer", async () => {
    const h = setup(cards); await h.flush();
    await h.ctx.openDrawer(12); await h.flush();
    const t = h.$("dr-blk").all().map(n => (n.title || "") + " " + text(n)).join(" | ");
    assert.ok(t.includes("depends on C4"), t);
  });
  await test("A stacked card shows stacked on C7", async () => {
    const h = setup(cards); await h.flush();
    const t = h.$("board").all().map(n => n.textContent).join("|");
    assert.ok(t.includes("stacked on C7"), "tile: " + t);
    await h.ctx.openDrawer(8); await h.flush();
    assert.ok(text(h.$("dr-stack")).includes("stacked on C7"), text(h.$("dr-stack")));
  });
  await test("A card with a pull request shows the pull request as #530 beside C12", async () => {
    const h = setup(cards); await h.flush();
    const tile = h.$("board").all().find(n => n.classList.contains("card") && text(n).includes("C12"));
    assert.ok(tile, "no tile");
    assert.ok(text(tile).includes("#530"), text(tile));
  });
  await test("A comment whose text holds #12 is rendered with #12 unchanged", async () => {
    const h = setup(cards); await h.flush();
    await h.ctx.openDrawer(12); await h.flush();
    assert.ok(text(h.$("dr-comments")).includes("see #12 for more"), text(h.$("dr-comments")));
  });
  await test("Typing C4 into the drawer's dependency editor adds card 4", async () => {
    const h = setup(cards); await h.flush();
    await h.ctx.openDrawer(7); await h.flush();
    h.$("dr-blk-input").value = "C4";
    assert.equal(h.ctx.addBlocker(), true);
    assert.deepEqual(h.ctx.__test.S.drawer.blk, [4]);
  });
  process.exit(fails ? 1 : 0);
})();
JS
else
  echo "skipped: node not on PATH"
fi

# --- fl_split_body ---
SPLIT_REPO="$TMPD/repo"
mkdir -p "$SPLIT_REPO"
git init -q "$SPLIT_REPO"
printf 'board:\n  repo: acme/toy\n' > "$SPLIT_REPO/.fleet-board.yml"
split() {
  printf '%s' "$1" > "$TMPD/body.md"
  ( cd "$SPLIT_REPO" && SCRIPTS="$SCRIPTS" "$BASH_EXE" -c '. "$SCRIPTS/board-lib.sh"; fb_load_config; . "$SCRIPTS/adapters/local/local-lib.sh"; fl_split_body "$1"' _ "$TMPD/body.md" 2>&1 )
}
check_jq() { # <desc> <json> <filter>
  if jq -e "$3" <<<"$2" >/dev/null 2>&1; then ok "$1"; else bad "$1" "got: $2"; fi
}
out="$(split $'## Depends on\n- C4\n')"
check_jq "A body whose Depends on section holds - C4 yields blocked_by [4]" "$out" '.blocked_by == [4]'
out="$(split $'## Depends on\n- #4\n')"
check_jq "A body whose Depends on section holds - #4 still yields blocked_by [4]" "$out" '.blocked_by == [4]'
out="$(split $'## Depends on\n- acme/toyC5\n')"
check_jq "A repo-qualified acme/toyC5 of this board yields blocked_by [5]" "$out" '.blocked_by == [5]'
out="$(split $'## Depends on\n- C4 and more text\n')"
check_jq "A dependency line - C4 and more text is refused as a bad dependency line" "$out" '.bad == ["C4 and more text"]'
out="$(split $'## Depends on\n- #4 and more text\n')"
check_jq "A dependency line - #4 and more text is refused as before" "$out" '.bad == ["#4 and more text"]'
out="$(split $'## Depends on\n- other/repoC4\n')"
check_jq "A dependency line - other/repoC4 stays as an outside dependency" "$out" '.outside == ["other/repoC4"] and .blocked_by == [] and .bad == []'

# --- parse-report.sh, checker ## Card ---
rep() { # <card line>
  printf '## Status\nneeds\n\n## Findings\n- none\n\n## For the card\nx\n\n## Card\n%s\n\nVERIFIED: `bash t.sh` -> 1 suite read\n' "$1" > "$TMPD/report.md"
}
rep 'C12'
out="$("$BASH_EXE" "$SCRIPTS/parse-report.sh" --role checker --mode check "$TMPD/report.md" 2>"$TMPD/err")"
check_jq "A checker report whose Card section holds C12 parses with card 12" "${out:-null}" '.card == 12'
rep 'C12 C13'
"$BASH_EXE" "$SCRIPTS/parse-report.sh" --role checker --mode check "$TMPD/report.md" >/dev/null 2>"$TMPD/err"; rc=$?
if [ "$rc" = 1 ] && grep -qF 'parse-report: ## Card must hold exactly one card number (#<n>)' "$TMPD/err"; then
  ok "A checker report whose Card section holds C12 C13 is rejected with the two-reference message"
else bad "C12 C13 rejected" "rc=$rc err=$(cat "$TMPD/err")"; fi

# --- clean-room: nothing under agents/ or skills/{reporting,status}/ is changed by this card ---
base="$(git -C "$DIR" merge-base HEAD origin/main 2>/dev/null || true)"
if [ -n "$base" ]; then
  n="$(git -C "$DIR" diff --name-only "$base" HEAD -- ../agents ../skills/reporting ../skills/status | wc -l | tr -d ' ')"
  if [ "$n" = 0 ]; then ok "No file under agents/, skills/reporting/ or skills/status/ is changed"; else bad "clean-room paths" "$n changed"; fi
fi

[ "$FAILS" = 0 ] && echo "all passed" || { echo "$FAILS failed"; exit 1; }
