#!/usr/bin/env bash
#
# Plain-bash tests for a card's samples (card 584): board-create.sh --sample, adapters/local/edit.sh
# --samples-json, board-read.sh, a card draft carrying samples, PATCH /api/cards/<n> and the drawer's links.
# The driver's Samples line is covered by the cases in fixtures/supervisor/driver_cases.py.
#
# Usage: bash plugins/fleet-board/tests/test-card-samples.sh

set -uo pipefail
unset CDPATH
unset FLEET_BOARD_ACTOR FLEET_BOARD_CONFIG FLEET_BOARD_LOCK_WAIT FB_CFG_FOR || true

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
SCRIPTS="$SCRIPT_DIR/../scripts"
USER="${USER:-$(id -un)}"
export USER FLEET_BOARD_USER="${FLEET_BOARD_USER:-$USER}"

PASS=0
FAIL=0
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

pass() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; printf '       %s\n' "$2"; }
eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected '$3', got '$2'"; fi; }

mkdir -p "$WORK/stubs"
printf '#!/usr/bin/env bash\nexit 0\n' > "$WORK/stubs/gh"; chmod +x "$WORK/stubs/gh"

# mkrepo <name>: a git repo with a config, an empty local store and epic E1 holding one chosen sample, s1.
mkrepo() {
  local repo="$WORK/$1"
  git init -q -b main "$repo"
  git -C "$repo" -c user.email=t@t -c user.name=t commit -q --allow-empty -m one
  printf 'board:\n  repo: "o/r"\n' > "$repo/.fleet-board.yml"
  mkdir -p "$repo/.fleet-board/cards"
  printf '1\n' > "$repo/.fleet-board/next"
  printf 'An epic' > "$WORK/title.txt"
  ( cd "$repo" && FLEET_BOARD_CONFIG="$repo/.fleet-board.yml" bash "$SCRIPTS/epic.sh" create --title-file "$WORK/title.txt" >/dev/null )
  mkdir -p "$repo/.fleet-board/epics/1/samples/s1"
  printf '<html><title>Checkout</title></html>' > "$repo/.fleet-board/epics/1/samples/s1/index.html"
  printf '{"sid":"s1","kind":"html","title":"Checkout","chosen":true,"made_at":"2026-01-01T00:00:00Z","head":null}\n' \
    > "$repo/.fleet-board/epics/1/samples/s1/meta.json"
  printf '%s\n' "$repo"
}

run() {
  local repo="$1" s="$2"; shift 2
  ( cd "$repo" && FLEET_BOARD_CONFIG="$repo/.fleet-board.yml" PATH="$WORK/stubs:$PATH" bash "$SCRIPTS/$s" "$@" ) \
    >"$WORK/out" 2>"$WORK/err" </dev/null
  RC=$?
  OUT="$(cat "$WORK/out")"; ERR="$(cat "$WORK/err")"
}
cf() { jq -c "$2" "$1/.fleet-board/cards/$3.json"; }
count_cards() { ls "$1/.fleet-board/cards" | wc -l | tr -d ' '; }

printf '## Why\nA card.\n\n## Scope\n- `src/a.js`\n' > "$WORK/body.md"

R="$(mkrepo r1)"

echo "Case: board-create.sh --epic 1 --sample s1 stores samples"
run "$R" board-create.sh "With sample" "$WORK/body.md" --epic 1 --sample s1
eq "a chosen sample: rc" "$RC" "0"
eq "a chosen sample: card file holds samples" "$(cf "$R" .samples 1)" '["s1"]'
run "$R" board-read.sh 1
eq "a chosen sample: board-read returns it" "$(jq -c .samples <<<"$OUT")" '["s1"]'

echo "Case: board-create.sh --epic 1 --sample nope is refused"
before="$(count_cards "$R")"
run "$R" board-create.sh "Bad sample" "$WORK/body.md" --epic 1 --sample nope
eq "an unknown sample: rc" "$RC" "2"
case "$ERR" in *"sample nope is not a chosen sample of E1"*) pass "an unknown sample: message" ;; *) fail "an unknown sample: message" "$ERR" ;; esac
eq "an unknown sample: no card created" "$(count_cards "$R")" "$before"

echo "Case: a sample whose copy is not chosen is refused"
mkdir -p "$R/.fleet-board/epics/1/samples/s2"
printf '{"sid":"s2","kind":"html","title":"Other","chosen":false}\n' > "$R/.fleet-board/epics/1/samples/s2/meta.json"
run "$R" board-create.sh "Unchosen" "$WORK/body.md" --epic 1 --sample s2
eq "an unchosen sample: rc" "$RC" "2"

echo "Case: a sample with no epic is refused"
before="$(count_cards "$R")"
run "$R" board-create.sh "No epic" "$WORK/body.md" --sample s1
eq "a sample with no epic: rc" "$RC" "2"
eq "a sample with no epic: no card created" "$(count_cards "$R")" "$before"

echo "Case: edit.sh --samples-json"
run "$R" adapters/local/edit.sh 1 --samples-json '[]'
eq "edit samples []: rc" "$RC" "0"
eq "edit samples []: the key is gone" "$(cf "$R" 'has("samples")' 1)" "false"
run "$R" adapters/local/edit.sh 1 --samples-json '["s1"]'
eq "edit samples [s1]: rc" "$RC" "0"
eq "edit samples [s1]: stored" "$(cf "$R" .samples 1)" '["s1"]'
run "$R" adapters/local/edit.sh 1 --samples-json '["nope"]'
eq "edit samples [nope]: rc" "$RC" "2"
case "$ERR" in *"sample nope is not a chosen sample of E1"*) pass "edit samples [nope]: message" ;; *) fail "edit samples [nope]: message" "$ERR" ;; esac
eq "edit samples [nope]: card unchanged" "$(cf "$R" .samples 1)" '["s1"]'
run "$R" adapters/local/edit.sh 1 --samples-json '[]'

echo "Case: a card with no samples key reads as an empty list"
run "$R" board-create.sh "Plain" "$WORK/body.md"
eq "no samples: create rc" "$RC" "0"
eq "no samples: no key stored" "$(cf "$R" 'has("samples")' 2)" "false"
run "$R" board-read.sh 2
eq "no samples: read gives []" "$(jq -c .samples <<<"$OUT")" '[]'

# --- the web server: PATCH, detail and a card draft ---------------------------------------------------
PYTHONDONTWRITEBYTECODE=1 PYTHONPATH="$SCRIPTS:$SCRIPT_DIR/../fixtures/supervisor" python3 - "$WORK" <<'PY' || FAIL=$((FAIL + 1))
import json
import subprocess
import sys
import unittest

import web_cases as wc


class CardSamplesApi(wc.SupervisorWebContract):

    def run_epic(self, *args):
        proc = subprocess.run(["bash", str(wc.SCRIPTS / "epic.sh")] + [str(a) for a in args],
                              cwd=str(self.repo), env=self.env, capture_output=True, text=True)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        return proc.stdout

    def make_epic_with_sample(self):
        t = self.case / "t.txt"
        t.write_text("Billing", encoding="utf-8")
        self.run_epic("create", "--title-file", t)
        d = self.repo / ".fleet-board" / "epics" / "1" / "samples" / "s1"
        d.mkdir(parents=True)
        (d / "index.html").write_text("<html></html>", encoding="utf-8")
        (d / "meta.json").write_text(json.dumps({"sid": "s1", "kind": "html", "title": "Checkout", "chosen": True,
                                                 "made_at": "2026-01-01T00:00:00Z", "head": None}), encoding="utf-8")

    def card(self, n, **extra):
        data = {"number": n, "title": "card %d" % n, "state": "backlog", "labels": [], "body": "",
                "updated_at": "2026-11-11T10:00:00Z"}
        data.update(extra)
        (self.repo / ".fleet-board" / "cards" / ("%d.json" % n)).write_text(json.dumps(data), encoding="utf-8")

    def stored(self, n):
        return json.loads((self.repo / ".fleet-board" / "cards" / ("%d.json" % n)).read_text(encoding="utf-8"))

    def test_patch_samples_sets_them_and_the_detail_lists_each_with_its_link(self):
        self.make_epic_with_sample()
        self.card(3, epic=1)
        self.start_web()
        code, conv = self.http("POST", "/api/epics/1/conversation", {})
        self.assertEqual(code, 200, conv)
        code, detail = self.http("PATCH", "/api/cards/3", {"samples": ["s1"]})
        self.assertEqual(code, 200, detail)
        self.assertEqual(self.stored(3)["samples"], ["s1"])
        self.assertEqual(detail["samples"], ["s1"])
        links = detail["epic_samples"]
        self.assertEqual([s["sid"] for s in links], ["s1"])
        self.assertEqual(links[0]["title"], "Checkout")
        self.assertEqual(links[0]["href"], "/samples/%s/s1/" % conv["id"])

    def test_patch_samples_with_an_unchosen_sample_is_refused(self):
        self.make_epic_with_sample()
        self.card(3, epic=1)
        self.start_web()
        code, body = self.http("PATCH", "/api/cards/3", {"samples": ["nope"]})
        self.assertGreaterEqual(code, 400, body)
        self.assertNotIn("samples", self.stored(3))

    def test_patch_samples_must_be_a_list_of_strings(self):
        self.make_epic_with_sample()
        self.card(3, epic=1)
        self.start_web()
        code, body = self.http("PATCH", "/api/cards/3", {"samples": "s1"})
        self.assertEqual(code, 400, body)

    def test_a_card_draft_carrying_samples_creates_a_card_with_them(self):
        self.make_epic_with_sample()
        self.start_web()
        code, conv = self.http("POST", "/api/epics/1/conversation", {})
        self.assertEqual(code, 200, conv)
        cdir = self.repo / ".fleet-board" / "epics" / "1" / "conversation"
        draft = {"draft_id": "d1", "title": "Drafted", "why": "because", "scope": ["plugins/x/run.sh"],
                 "acceptance": ["it runs"], "depends_on": [], "labels": [], "samples": ["s1"]}
        (cdir / "drafts.json").write_text(json.dumps([draft]), encoding="utf-8")
        code, out = self.http("POST", "/api/architect/%s/drafts/d1/create" % conv["id"], {"state": "backlog"}, timeout=30)
        self.assertEqual(code, 200, out)
        self.assertEqual(self.stored(out["number"])["samples"], ["s1"])


suite = unittest.TestSuite(CardSamplesApi(n) for n in vars(CardSamplesApi) if n.startswith("test_"))
result = unittest.TextTestRunner(verbosity=2).run(suite)
sys.exit(0 if result.wasSuccessful() else 1)
PY

# --- the drawer -----------------------------------------------------------------------------------------
if command -v node >/dev/null 2>&1; then
node - "$SCRIPT_DIR/.." <<'JS' || FAIL=$((FAIL + 1))
"use strict";
const assert = require("node:assert/strict");
const path = require("node:path");
const plugin = process.argv[2];
const loadBoard = require(path.join(plugin, "tests/board-interaction-harness"));
const JS = path.join(plugin, "scripts/board-web/static/board.js");

const states = [{key: "backlog", name: "Backlog"}, {key: "ready", name: "Ready"}];
const epicSamples = [{sid: "s1", title: "Checkout", href: "/samples/c1/s1/"}, {sid: "s2", title: "Cart", href: "/samples/c1/s2/"}];
const card = {number: 3, title: "Card 3", body: "", labels: [], comments: [], acceptance: [], blocked_by: [], blocks: [],
  state: "ready", known: true, proposal: null, premise: null, epic: {id: 1, title: "Billing"}, samples: ["s1"], epic_samples: epicSamples};
const all = n => [n, ...n.all()];

function setup() {
  const calls = [];
  const h = loadBoard(JS, async (url, opts) => {
    const method = (opts && opts.method) || "GET";
    calls.push({url, method, body: opts && opts.body ? JSON.parse(opts.body) : null});
    let data = {};
    if (url === "/api/board" || url.startsWith("/api/board?")) data = {repo: "acme/toy", states, cards: [card], run: {state: "idle"}};
    else if (url === "/api/epics") data = [{id: 1, title: "Billing", effective_state: "open"}];
    else if (/^\/api\/cards\/\d+$/.test(url)) data = {...card};
    return {ok: true, status: 200, json: async () => data};
  });
  h.calls = calls;
  return h;
}

let fails = 0;
async function test(name, fn) {
  try { await fn(); console.log("  ok   " + name); }
  catch (e) { fails++; console.log("  FAIL " + name + "\n       " + e.message); }
}

(async () => {
  await test("the drawer shows each of the card's samples as a link to its sample", async () => {
    const h = setup();
    await h.flush();
    await h.ctx.openDrawer(3);
    await h.flush();
    const links = all(h.$("dr-samples")).filter(n => n.tagName === "A");
    assert.equal(links.length, 1, "links " + links.length);
    assert.equal(links[0].getAttribute("href"), "/samples/c1/s1/");
    assert.ok(links[0].textContent.includes("Checkout"), links[0].textContent);
  });

  await test("the drawer offers the epic's other chosen samples, and Save PATCHes samples", async () => {
    const h = setup();
    await h.flush();
    await h.ctx.openDrawer(3);
    await h.flush();
    const labels = h.$("dr-sample-pick").children.map(o => o.textContent);
    assert.ok(labels.some(t => t.includes("Cart")), labels.join("|"));
    assert.ok(!labels.some(t => t.includes("Checkout")), labels.join("|"));
    h.$("dr-sample-pick").value = "s2";
    await h.$("dr-sample-pick").fire("change");
    await h.$("dr-save").fire("click");
    await h.flush();
    const patch = h.calls.find(c => c.method === "PATCH" && c.url === "/api/cards/3");
    assert.ok(patch, "no PATCH");
    assert.deepEqual(patch.body, {samples: ["s1", "s2"]});
  });

  if (fails) process.exitCode = 1;
})();
JS
fi

echo
echo "passed: $PASS failed: $FAIL"
[ "$FAIL" -eq 0 ]
