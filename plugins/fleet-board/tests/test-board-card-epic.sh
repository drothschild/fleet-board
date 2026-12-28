#!/bin/bash
# Cards show and set their epic (card 572): the card summary, detail, PATCH and create routes of
# board-web.py (a real server process on a toy repo, epics built through the contract script) and
# the tile, drawer, create form and epic filter in board.js (the interaction harness, a fake fetch).
# Run: bash tests/test-board-card-epic.sh
set -eu
unset CDPATH
plugin_dir=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/card-epic.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
status=0

PYTHONDONTWRITEBYTECODE=1 PYTHONPATH="$plugin_dir/scripts:$plugin_dir/fixtures/supervisor" python3 - "$tmp" <<'PY' || status=1
import json
import subprocess
import sys
import unittest

import web_cases as wc  # pops the temp dir off sys.argv, as web_cases does when run directly


class CardEpicApi(wc.SupervisorWebContract):

    def run_epic(self, *args):
        proc = subprocess.run(["bash", str(wc.SCRIPTS / "epic.sh")] + [str(a) for a in args],
                              cwd=str(self.repo), env=self.env, capture_output=True, text=True)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        return proc.stdout

    def make_epic(self, title, intent):
        t = self.case / "t.txt"
        i = self.case / "i.txt"
        t.write_text(title, encoding="utf-8")
        i.write_text(intent, encoding="utf-8")
        return json.loads(self.run_epic("create", "--title-file", t, "--intent-file", i))["id"]

    def card(self, n, **extra):
        data = {"number": n, "title": "card %d" % n, "state": "backlog", "labels": [], "body": "",
                "updated_at": "2026-11-11T10:00:00Z"}
        data.update(extra)
        self.path(n).write_text(json.dumps(data), encoding="utf-8")

    def path(self, n):
        return self.repo / ".fleet-board" / "cards" / ("%d.json" % n)

    def stored(self, n):
        return json.loads(self.path(n).read_text(encoding="utf-8"))

    def board_card(self, n):
        code, board = self.http("GET", "/api/board")
        self.assertEqual(code, 200)
        return [c for c in board["cards"] if c["number"] == n][0]

    def test_api_board_gives_a_card_with_epic_1_the_value_id_1_and_the_epics_title(self):
        self.assertEqual(self.make_epic("Billing", "Ship invoices"), 1)
        self.card(3, epic=1)
        self.start_web()
        self.assertEqual(self.board_card(3)["epic"], {"id": 1, "title": "Billing"})
        code, detail = self.http("GET", "/api/cards/3")
        self.assertEqual(detail["epic"], {"id": 1, "title": "Billing"})

    def test_a_card_with_no_epic_has_epic_null_in_the_summary_and_the_detail(self):
        self.card(3)
        self.start_web()
        card = self.board_card(3)
        self.assertIn("epic", card)
        self.assertIsNone(card["epic"])
        code, detail = self.http("GET", "/api/cards/3")
        self.assertIn("epic", detail)
        self.assertIsNone(detail["epic"])

    def test_a_card_whose_epic_folder_is_missing_has_epic_id_9_and_title_null(self):
        self.card(3, epic=9)
        self.start_web()
        self.assertEqual(self.board_card(3)["epic"], {"id": 9, "title": None})
        code, detail = self.http("GET", "/api/cards/3")
        self.assertEqual(detail["epic"], {"id": 9, "title": None})

    def test_patch_with_epic_1_sets_the_cards_epic_to_1(self):
        self.make_epic("Billing", "Ship invoices")
        self.card(3)
        self.start_web()
        code, body = self.http("PATCH", "/api/cards/3", {"epic": 1})
        self.assertEqual(code, 200, body)
        self.assertEqual(self.stored(3)["epic"], 1)
        self.assertEqual(body["epic"], {"id": 1, "title": "Billing"})

    def test_patch_with_epic_null_removes_the_cards_epic_key(self):
        self.make_epic("Billing", "Ship invoices")
        self.card(3, epic=1)
        self.start_web()
        code, body = self.http("PATCH", "/api/cards/3", {"epic": None})
        self.assertEqual(code, 200, body)
        self.assertNotIn("epic", self.stored(3))
        self.assertIsNone(body["epic"])

    def test_patch_with_epic_9_returns_an_error_holding_epic_e9_does_not_exist_and_changes_nothing(self):
        self.make_epic("Billing", "Ship invoices")
        self.card(3, epic=1)
        before = self.path(3).read_text(encoding="utf-8")
        self.start_web()
        code, body = self.http("PATCH", "/api/cards/3", {"epic": 9})
        self.assertGreaterEqual(code, 400)
        self.assertIn("epic E9 does not exist", json.dumps(body))
        self.assertEqual(self.path(3).read_text(encoding="utf-8"), before)

    def test_changing_a_cards_epic_leaves_its_premise_stamp_unchanged(self):
        self.make_epic("Billing", "Ship invoices")
        # Give the toy repo a default head (origin/main), so a re-stamp would print a real stamp
        # and replace this one.
        git = ["git", "-C", str(self.repo), "-c", "user.name=t", "-c", "user.email=t@t"]
        subprocess.run(git + ["commit", "-q", "--allow-empty", "-m", "head"], check=True)
        subprocess.run(git + ["update-ref", "refs/remotes/origin/main", "HEAD"], check=True)
        stamp = {"sha": "a" * 40, "at": "2026-11-10T09:00:00Z", "by": "implement"}
        self.card(3, premise=stamp)
        self.start_web()
        code, body = self.http("PATCH", "/api/cards/3", {"epic": 1})
        self.assertEqual(code, 200, body)
        self.assertEqual(self.stored(3)["premise"], stamp)

    def test_creating_a_card_with_an_epic_chosen_sets_its_epic(self):
        self.make_epic("Billing", "Ship invoices")
        self.start_web()
        code, body = self.http("POST", "/api/cards", {"title": "New one", "body": "", "epic": 1})
        self.assertEqual(code, 200, body)
        self.assertEqual(self.stored(body["number"])["epic"], 1)


suite = unittest.TestSuite(CardEpicApi(n) for n in vars(CardEpicApi) if n.startswith("test_"))
result = unittest.TextTestRunner(verbosity=2).run(suite)
sys.exit(0 if result.wasSuccessful() else 1)
PY

node - "$plugin_dir" <<'JS' || status=1
"use strict";
const assert = require("node:assert/strict");
const path = require("node:path");
const plugin = process.argv[2];
const loadBoard = require(path.join(plugin, "tests/board-interaction-harness"));
const JS = path.join(plugin, "scripts/board-web/static/board.js");

const states = [{key: "backlog", name: "Backlog"}, {key: "ready", name: "Ready"}, {key: "done", name: "Done"}];
const mk = (number, state, epic) => ({number, title: "Card " + number, body: "", labels: [], comments: [], acceptance: [],
  blocked_by: [], blocks: [], state, known: true, proposal: null, premise: null, epic});
const epics = [{id: 1, title: "Billing", effective_state: "open"}, {id: 2, title: "Search", effective_state: "open"}];
const allText = n => (n.textContent || "") + (n.children || []).map(allText).join("");
const all = n => [n, ...n.all()];

function setup(cards, search) {
  const calls = [];
  const h = loadBoard(JS, async (url, opts) => {
    const method = (opts && opts.method) || "GET";
    calls.push({url, method, body: opts && opts.body ? JSON.parse(opts.body) : null});
    let data = {}, m;
    if (url === "/api/board" || url.startsWith("/api/board?")) data = {repo: "acme/toy", states, cards, run: {state: "idle"}};
    else if (url === "/api/epics") data = epics;
    else if (url === "/api/epics/1") data = {id: 1, title: "Billing", state: "open", effective_state: "open", intent: "x", design_rev: 0,
      design: "", attention: [], log: [], progress: {}, children: [{number: 3, title: "Card 3", state: "ready", progress: "ready", url: "/cards/3", blocked_by: [], stacked_on: null, pr_url: null}]};
    else if (method === "POST" && url === "/api/cards") data = {number: 50};
    else if ((m = /^\/api\/cards\/(\d+)$/.exec(url))) data = {...cards.find(c => c.number === Number(m[1]))};
    return {ok: true, status: 200, json: async () => data};
  });
  if (search) h.ctx.location.search = search;
  h.calls = calls;
  return h;
}
const cardIn = (h, state) => h.ctx.__test.S.cols[state].list.children.filter(n => n.dataset && n.dataset.n).map(n => n.dataset.n);

let fails = 0;
async function test(name, fn) {
  try { await fn(); console.log("ok - " + name); }
  catch (e) { fails++; console.log("FAIL - " + name + ": " + e.message); }
}

(async () => {
  await test("A card whose epic folder is missing has epic {id: 9, title: null} and the tile shows E9", async () => {
    const h = setup([]);
    await h.flush();
    const li = h.ctx.renderCard({...mk(3, "ready", {id: 9, title: null}), proposal_kind: null}, "acme/toy");
    assert.ok(/\bE9\b/.test(allText(li)), allText(li));
  });

  await test("The tile shows E<id> as a chip, and no chip for a card with no epic", async () => {
    const h = setup([]);
    await h.flush();
    const on = h.ctx.renderCard({...mk(3, "ready", {id: 1, title: "Billing"}), proposal_kind: null}, "acme/toy");
    assert.ok(/\bE1\b/.test(allText(on)), allText(on));
    const off = h.ctx.renderCard({...mk(4, "ready", null), proposal_kind: null}, "acme/toy");
    assert.ok(!/\bE\d+\b/.test(allText(off)), allText(off));
  });

  await test("The drawer shows E1 with the epic's title as a link to /epics/1", async () => {
    const h = setup([mk(3, "ready", {id: 1, title: "Billing"})]);
    await h.flush();
    await h.ctx.openDrawer(3);
    await h.flush();
    const link = all(h.$("dr-epic")).find(n => n.tagName === "A");
    assert.ok(link, "no link in the epic field");
    assert.equal(link.getAttribute("href"), "/epics/1");
    assert.ok(/E1\b/.test(link.textContent) && link.textContent.includes("Billing"), link.textContent);
  });

  await test("The drawer's epic picker lists the open epics plus None", async () => {
    const h = setup([mk(3, "ready", null)]);
    await h.flush();
    await h.ctx.openDrawer(3);
    await h.flush();
    const labels = h.$("dr-epic-pick").children.map(o => o.textContent);
    assert.equal(labels.length, 3, labels.join("|"));
    assert.ok(/none/i.test(labels[0]));
    assert.ok(labels[1].includes("E1") && labels[1].includes("Billing"));
    assert.ok(labels[2].includes("E2") && labels[2].includes("Search"));
  });

  await test("Changing a card's epic from the drawer PATCHes epic only and Save sends the chosen id", async () => {
    const h = setup([mk(3, "ready", null)]);
    await h.flush();
    await h.ctx.openDrawer(3);
    await h.flush();
    h.$("dr-epic-pick").value = "2";
    await h.$("dr-epic-pick").fire("change");
    await h.$("dr-save").fire("click");
    await h.flush();
    const patch = h.calls.find(c => c.method === "PATCH" && c.url === "/api/cards/3");
    assert.ok(patch, "no PATCH");
    assert.deepEqual(patch.body, {epic: 2});
  });

  await test("Choosing None in the picker PATCHes epic null", async () => {
    const h = setup([mk(3, "ready", {id: 1, title: "Billing"})]);
    await h.flush();
    await h.ctx.openDrawer(3);
    await h.flush();
    h.$("dr-epic-pick").value = "";
    await h.$("dr-epic-pick").fire("change");
    await h.$("dr-save").fire("click");
    await h.flush();
    const patch = h.calls.find(c => c.method === "PATCH" && c.url === "/api/cards/3");
    assert.ok(patch, "no PATCH");
    assert.deepEqual(patch.body, {epic: null});
  });

  await test("Creating a card from the form with an epic chosen sends its epic", async () => {
    const h = setup([]);
    await h.flush();
    await h.ctx.openNewCard();
    await h.flush();
    h.$("dr-title").value = "Made here";
    h.$("dr-epic-pick").value = "1";
    await h.$("dr-epic-pick").fire("change");
    await h.$("dr-save").fire("click");
    await h.flush();
    const post = h.calls.find(c => c.method === "POST" && c.url === "/api/cards");
    assert.ok(post, "no POST");
    assert.equal(post.body.epic, 1);
  });

  await test("Loading /?epic=1 renders only cards whose epic is 1, in their columns", async () => {
    const cards = [mk(1, "ready", {id: 1, title: "Billing"}), mk(2, "ready", {id: 2, title: "Search"}),
      mk(3, "backlog", {id: 1, title: "Billing"}), mk(4, "done", null), mk(5, "done", {id: 1, title: "Billing"})];
    const h = setup(cards, "?epic=1");
    await h.flush();
    assert.deepEqual(cardIn(h, "ready"), ["1"]);
    assert.deepEqual(cardIn(h, "backlog"), ["3"]);
    assert.deepEqual(cardIn(h, "done"), ["5"]);
  });

  await test("Loading / with no epic query renders every card", async () => {
    const cards = [mk(1, "ready", {id: 1, title: "Billing"}), mk(2, "ready", null)];
    const h = setup(cards);
    await h.flush();
    assert.deepEqual(cardIn(h, "ready"), ["1", "2"]);
  });

  await test("The epic page's children table links to /?epic=1", async () => {
    const h = setup([]);
    await h.flush();
    h.ctx.location.pathname = "/epics/1";
    await h.ctx.showEpicsFromUrl();
    await h.flush();
    const links = all(h.$("epics-view")).filter(n => n.tagName === "A").map(n => n.getAttribute("href"));
    assert.ok(links.includes("/?epic=1"), links.join(" "));
  });

  process.exit(fails ? 1 : 0);
})();
JS

exit $status
