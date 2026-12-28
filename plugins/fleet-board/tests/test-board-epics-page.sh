#!/bin/bash
# The epics list and the epic page (card 569): the /api/epics routes of board-web.py (a real server
# process on a toy repo, epics built through the contract script) and the page code in board.js
# (the DOM harness, a fake fetch). Run: bash tests/test-board-epics-page.sh
set -eu
unset CDPATH
plugin_dir=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/epics-page.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
status=0

PYTHONDONTWRITEBYTECODE=1 PYTHONPATH="$plugin_dir/scripts:$plugin_dir/fixtures/supervisor" python3 - "$tmp" <<'PY' || status=1
import json
import subprocess
import sys
import unittest
from urllib.error import HTTPError
from urllib.request import Request, urlopen

import web_cases as wc  # pops the temp dir off sys.argv, as web_cases does when run directly

MARKER = "<!-- fleet-board:manager-note -->"


class EpicsApi(wc.SupervisorWebContract):

    def run_epic(self, *args):
        proc = subprocess.run(["bash", str(wc.SCRIPTS / "epic.sh")] + [str(a) for a in args],
                              cwd=str(self.repo), env=self.env, capture_output=True, text=True)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        return proc.stdout

    def text_file(self, name, text):
        path = self.case / name
        path.write_text(text, encoding="utf-8")
        return path

    def card(self, n, state="ready", **extra):
        data = {"number": n, "title": "card %d" % n, "state": state, "labels": [], "body": "",
                "updated_at": "2026-11-11T10:00:00Z"}
        data.update(extra)
        (self.repo / ".fleet-board" / "cards" / ("%d.json" % n)).write_text(json.dumps(data), encoding="utf-8")

    def make_epic(self, title, intent, design=None):
        args = ["create", "--title-file", self.text_file("t.txt", title), "--intent-file", self.text_file("i.txt", intent)]
        if design is not None:
            args += ["--design-file", self.text_file("d.txt", design)]
        return json.loads(self.run_epic(*args))["id"]

    def epic_dir(self, i):
        return self.repo / ".fleet-board" / "epics" / str(i)

    def world(self):
        """E1 at design revision 2 with children, a log and one attention entry; E2 closed."""
        one = self.make_epic("Billing", "Ship invoices", "# Design v1\n")
        self.run_epic("approve-design", one, self.text_file("d2.txt", "# Design v2\n"))
        note = MARKER + "\n```json\n" + json.dumps({"stack": {"parent": 4}}) + "\n```"
        self.card(3, "done", epic=one, pr_url="https://github.com/acme/toy/pull/30")
        self.card(4, "ready", epic=one)
        self.card(5, "backlog", epic=one, blocked_by=[4], comments=[
            {"author": "web-test", "body": note, "created_at": "2026-11-11T10:00:00Z"}])
        self.card(6, "done", epic=one, repo="other/lib", pr_url="https://github.com/other/lib/pull/9")
        rec = self.text_file("rec.json", json.dumps({"unrecorded": True, "pr": 30}))
        self.run_epic("record", one, 3, rec)
        two = self.make_epic("Old work", "Done long ago")
        self.run_epic("set-state", two, "closed")
        return one, two

    def raw(self, path):
        request = Request("http://127.0.0.1:%d%s" % (self.port, path), headers={"X-Fleet-Board": "1"})
        try:
            with urlopen(request, timeout=3) as response:
                return response.status, response.headers.get("Content-Type"), response.read().decode("utf-8")
        except HTTPError as exc:
            return exc.code, exc.headers.get("Content-Type"), exc.read().decode("utf-8")

    def test_api_epics_returns_one_row_per_open_epic_with_id_title_effective_state_progress_and_attention(self):
        self.world()
        self.start_web()
        code, rows = self.http("GET", "/api/epics")
        self.assertEqual(code, 200, rows)
        self.assertEqual([r["id"] for r in rows], [1])
        row = rows[0]
        self.assertEqual(row["title"], "Billing")
        self.assertEqual(row["effective_state"], "open")
        self.assertEqual(row["progress"]["done"], 2)
        self.assertEqual(row["attention"], 1)

    def test_api_epics_all_1_also_returns_a_closed_epic(self):
        self.world()
        self.start_web()
        code, rows = self.http("GET", "/api/epics?all=1")
        self.assertEqual(code, 200, rows)
        self.assertEqual([r["id"] for r in rows], [1, 2])

    def test_api_epics_1_returns_the_intent_the_design_the_log_and_the_children_each_with_url_and_stacked_on(self):
        self.world()
        self.start_web()
        code, epic = self.http("GET", "/api/epics/1")
        self.assertEqual(code, 200, epic)
        self.assertEqual(epic["intent"], "Ship invoices")
        self.assertEqual(epic["design"], "# Design v2\n")
        self.assertEqual(epic["design_rev"], 2)
        self.assertEqual(len(epic["log"]), 1)
        kids = {k["number"]: k for k in epic["children"]}
        self.assertEqual(sorted(kids), [3, 4, 5, 6])
        self.assertEqual(kids[5]["url"], "/cards/5")
        self.assertEqual(kids[5]["stacked_on"], 4)
        self.assertIsNone(kids[4]["stacked_on"])
        self.assertEqual(kids[3]["pr_url"], "https://github.com/acme/toy/pull/30")
        self.assertEqual(kids[6]["pr_url"], "https://github.com/other/lib/pull/9")

    def test_api_epics_9_returns_404_with_no_such_epic_E9(self):
        self.world()
        self.start_web()
        code, body = self.http("GET", "/api/epics/9")
        self.assertEqual(code, 404, body)
        self.assertEqual(body["error"], "no such epic: E9")

    def test_post_api_epics_with_a_title_and_an_intent_creates_an_epic_with_no_children_and_returns_its_id(self):
        self.start_web()
        code, body = self.http("POST", "/api/epics", {"title": "New thing", "intent": "Why we do it"})
        self.assertEqual(code, 200, body)
        code, epic = self.http("GET", "/api/epics/%d" % body["id"])
        self.assertEqual(code, 200, epic)
        self.assertEqual(epic["title"], "New thing")
        self.assertEqual(epic["intent"], "Why we do it")
        self.assertEqual(epic["children"], [])

    def test_patch_api_epics_1_with_a_new_intent_changes_intent_in_epic_json_and_leaves_design_md_byte_for_byte(self):
        self.world()
        self.start_web()
        before = (self.epic_dir(1) / "design.md").read_bytes()
        code, body = self.http("PATCH", "/api/epics/1", {"intent": "Ship invoices and receipts"})
        self.assertEqual(code, 200, body)
        stored = json.loads((self.epic_dir(1) / "epic.json").read_text(encoding="utf-8"))
        self.assertEqual(stored["intent"], "Ship invoices and receipts")
        self.assertEqual((self.epic_dir(1) / "design.md").read_bytes(), before)

    def test_patch_api_epics_1_with_state_closed_removes_the_epic_from_the_default_list(self):
        self.world()
        self.start_web()
        code, body = self.http("PATCH", "/api/epics/1", {"state": "closed"})
        self.assertEqual(code, 200, body)
        code, rows = self.http("GET", "/api/epics")
        self.assertEqual(rows, [])

    def test_post_api_epics_1_attention_0_clear_removes_the_first_attention_entry(self):
        self.world()
        self.start_web()
        code, body = self.http("POST", "/api/epics/1/attention/0/clear", {})
        self.assertEqual(code, 200, body)
        code, epic = self.http("GET", "/api/epics/1")
        self.assertEqual(epic["attention"], [])

    def test_get_api_epics_1_revisions_1_returns_the_text_of_revisions_1_md_as_plain_text_and_revision_7_returns_404(self):
        self.world()
        self.start_web()
        code, ctype, text = self.raw("/api/epics/1/revisions/1")
        self.assertEqual(code, 200, text)
        self.assertTrue(ctype.startswith("text/plain"), ctype)
        self.assertEqual(text, (self.epic_dir(1) / "revisions" / "1.md").read_text(encoding="utf-8"))
        self.assertEqual(text, "# Design v1\n")
        code, _, _ = self.raw("/api/epics/1/revisions/7")
        self.assertEqual(code, 404)

    def related(self):
        """E1 and E2 touch at src/a.js, and card 11 of E1 waits on card 21 of E2; E3 is alone."""
        for title in ("Billing", "Search", "Login"):
            self.make_epic(title, "Ship " + title)
        body = "## Scope\n- `src/a.js`\n"
        self.card(11, "ready", epic=1, body=body, blocked_by=[21])
        self.card(21, "ready", epic=2, body=body)

    def test_api_epics_rows_carry_touches_and_waits_on_as_lists_of_epic_ids(self):
        self.related()
        self.start_web()
        code, rows = self.http("GET", "/api/epics")
        self.assertEqual(code, 200, rows)
        self.assertEqual([(r["id"], r["touches"], r["waits_on"]) for r in rows],
                         [(1, [2], [2]), (2, [1], []), (3, [], [])])

    def test_api_epics_lists_the_epics_when_a_card_has_a_body_that_is_not_text(self):
        self.related()
        self.card(22, "blocked", epic=2, body=5)
        self.start_web()
        code, rows = self.http("GET", "/api/epics")
        self.assertEqual(code, 200, rows)
        self.assertEqual([(r["id"], r["touches"]) for r in rows], [(1, [2]), (2, [1]), (3, [])])

    def test_api_epics_all_1_gives_a_closed_epic_empty_touches_and_waits_on(self):
        self.related()
        self.run_epic("set-state", 2, "closed")
        self.start_web()
        code, rows = self.http("GET", "/api/epics?all=1")
        self.assertEqual(code, 200, rows)
        self.assertEqual([(r["id"], r["touches"], r["waits_on"]) for r in rows],
                         [(1, [], []), (2, [], []), (3, [], [])])

    def test_get_api_epics_1_relations_returns_what_the_script_prints_and_epic_9_returns_404(self):
        self.related()
        self.start_web()
        code, body = self.http("GET", "/api/epics/1/relations")
        self.assertEqual(code, 200, body)
        self.assertEqual(body, json.loads(self.run_epic("relations", 1)))
        self.assertEqual(body["touches"], [{"epic": 2, "paths": ["src/a.js"]}])
        code, body = self.http("GET", "/api/epics/9/relations")
        self.assertEqual(code, 404, body)

    def test_get_api_epics_1_report_returns_the_text_of_the_script_as_plain_text_and_epic_9_returns_404(self):
        self.related()
        self.start_web()
        code, ctype, text = self.raw("/api/epics/1/report")
        self.assertEqual(code, 200, text)
        self.assertTrue(ctype.startswith("text/plain"), ctype)
        self.assertEqual(text, self.run_epic("report", 1))
        self.assertIn("# E1: Billing", text)
        code, _, _ = self.raw("/api/epics/9/report")
        self.assertEqual(code, 404)

    def test_each_new_write_route_is_refused_without_the_X_Fleet_Board_header(self):
        self.world()
        self.start_web()
        before = (self.epic_dir(1) / "epic.json").read_bytes()
        for method, path, body in (("POST", "/api/epics", {"title": "x", "intent": "y"}),
                                   ("PATCH", "/api/epics/1", {"intent": "z"}),
                                   ("POST", "/api/epics/1/attention/0/clear", {})):
            code, _ = self.http(method, path, body, token=False)
            self.assertEqual(code, 403, "%s %s" % (method, path))
        self.assertEqual((self.epic_dir(1) / "epic.json").read_bytes(), before)

    def test_the_epic_pages_are_served_by_index_html(self):
        self.start_web()
        for path in ("/epics", "/epics/1"):
            code, ctype, text = self.raw(path)
            self.assertEqual(code, 200, path)
            self.assertTrue(ctype.startswith("text/html"), ctype)


suite = unittest.TestSuite(EpicsApi(n) for n in vars(EpicsApi) if n.startswith("test_"))
result = unittest.TextTestRunner(verbosity=2).run(suite)
sys.exit(0 if result.wasSuccessful() else 1)
PY

node - "$plugin_dir" <<'JS' || status=1
"use strict";
const assert = require("node:assert/strict");
const path = require("node:path");
const plugin = process.argv[2];
const loadBoard = require(path.join(plugin, "tests/supervisor-ui-harness"));
const boardPath = path.join(plugin, "scripts/board-web/static/board.js");

function response(status, data) { return {ok: status >= 200 && status < 300, status, json: async () => data}; }
function fakeFetch(routes) {
  const calls = [];
  async function fetch(url, init = {}) {
    calls.push({url, method: init.method || "GET"});
    if (url in routes) return response(200, routes[url]);
    if (url.split("?")[0] === "/api/board") return response(200, {repo: "acme/toy", states: [], cards: [], run: {state: "idle"}});
    return response(404, {error: "unexpected fake route " + url});
  }
  return {fetch, calls};
}
const zero = {waiting: 0, ready: 0, in_flight: 0, blocked: 0, done: 0, dropped: 0};
const text = node => node.textContent;
// the harness joins child nodes with a space
const flat = node => text(node).replace(/\s+/g, " ").replace(/ ([:,])/g, "$1").trim();
const links = root => [root, ...root.all()].filter(n => n.tagName === "A");
const withClass = (root, c) => root.all().filter(n => n.classList.contains(c));

const failures = [];
async function check(name, fn) {
  try { await fn(); console.log("ok - " + name); }
  catch (error) { failures.push(name); console.log("not ok - " + name + " - " + error.message); }
}
async function open(pathname, routes) {
  const fake = fakeFetch(routes);
  const ui = loadBoard(boardPath, fake.fetch);
  await ui.flush();
  ui.ctx.location.pathname = pathname;
  const errors = [];
  try { await ui.ctx.showEpicsFromUrl(); } catch (e) { errors.push(e); }
  await ui.flush();
  return {ui, fake, errors, view: ui.$("epics-view")};
}
const epic = extra => ({id: 2, title: "Billing", state: "open", effective_state: "open", repo: null,
  intent: "Ship invoices", design_rev: 2, design: "# Design heading\n\nSome **bold** words", conversation: null,
  attention: [{reason: "contradicts the intent: x", card: 3, at: "2026-11-11T10:00:00Z"}], exported: null,
  log: [], children: [], progress: zero, ...extra});

(async () => {
  await check("The list renders a bar whose segments match the epic's progress counts", async () => {
    const progress = {...zero, waiting: 2, ready: 1, done: 3};
    const {view, fake} = await open("/epics", {"/api/epics": [
      {id: 2, title: "Billing", effective_state: "open", progress, attention: 1},
      {id: 3, title: "Search", effective_state: "open", progress: zero, attention: 0}]});
    assert.ok(fake.calls.some(c => c.url === "/api/epics"));
    const rows = withClass(view, "epic-row");
    assert.equal(rows.length, 2);
    const segs = withClass(rows[0], "epic-seg").map(s => [s.dataset.state, Number(s.dataset.count)])
      .sort((a, b) => (a[0] < b[0] ? -1 : 1));
    assert.deepEqual(segs, [["done", 3], ["ready", 1], ["waiting", 2]]);
    assert.ok(text(rows[0]).includes("Billing"));
    assert.equal(withClass(rows[0], "epic-flag").length, 1);
    assert.equal(withClass(rows[1], "epic-flag").length, 0);
    assert.equal(withClass(rows[1], "epic-seg").length, 0);
  });

  const kids = [
    {number: 5, title: "Five", state: "ready", progress: "ready", pr_url: "https://github.com/acme/toy/pull/50", repo: null, blocked_by: [4], url: "/cards/5", stacked_on: 4},
    {number: 6, title: "Six", state: "done", progress: "done", pr_url: "https://github.com/other/lib/pull/9", repo: "other/lib", blocked_by: [], url: "/cards/6", stacked_on: null},
    {number: 7, title: "Seven", state: "backlog", progress: "waiting", pr_url: null, repo: null, blocked_by: [], url: "/cards/7", stacked_on: null}];

  await check("The epic page renders the design through md() and shows revision 2 for an epic at revision 2", async () => {
    const fake = fakeFetch({"/api/epics/2": epic({children: kids})});
    const ui = loadBoard(boardPath, fake.fetch);
    await ui.flush();
    const seen = [], real = ui.ctx.md;
    ui.ctx.md = t => { seen.push(t); return real(t); };
    ui.ctx.location.pathname = "/epics/2";
    await ui.ctx.showEpicsFromUrl(); await ui.flush();
    const view = ui.$("epics-view");
    assert.ok(seen.includes("# Design heading\n\nSome **bold** words"), "md() got the design: " + JSON.stringify(seen));
    assert.ok(text(view).includes("revision 2"));
    assert.ok(text(view).includes("Ship invoices"));
    assert.ok(text(view).includes("contradicts the intent"));
  });

  await check("The children table links each child to /cards/<n> and shows its pull request link when it has one", async () => {
    const {view} = await open("/epics/2", {"/api/epics/2": epic({children: kids})});
    const hrefs = links(view).map(a => a.getAttribute("href"));
    for (const h of ["/cards/5", "/cards/6", "/cards/7", "https://github.com/acme/toy/pull/50"]) assert.ok(hrefs.includes(h), h + " in " + hrefs);
    const rows = withClass(view, "epic-child");
    assert.equal(rows.length, 3);
    assert.equal(links(rows[2]).map(a => a.getAttribute("href")).filter(h => /\/pull\//.test(h)).length, 0);
    assert.ok(text(rows[0]).includes("4"));
  });

  await check("A child whose repo differs from board.repo links to that repository's pull request", async () => {
    const {view} = await open("/epics/2", {"/api/epics/2": epic({children: kids})});
    const six = withClass(view, "epic-child")[1];
    assert.ok(links(six).map(a => a.getAttribute("href")).includes("https://github.com/other/lib/pull/9"));
  });

  await check("An unrecorded log entry is shown with the text not recorded", async () => {
    const log = [{card: 5, pr: 50, at: "2026-11-11T10:00:00Z", unrecorded: true},
                 {card: 6, pr: 9, at: "2026-11-12T10:00:00Z", built: "Built the thing", decisions: ["chose A"], departures: ["skipped B"], design_rev: 2, merge_commit: null},
                 {card: 7, pr: null, at: "2026-11-10T10:00:00Z", skipped: "docs only"}];
    const {view} = await open("/epics/2", {"/api/epics/2": epic({children: kids, log})});
    const entries = withClass(view, "epic-log-entry");
    assert.equal(entries.length, 3);
    assert.ok(text(entries[0]).includes("Built the thing"), "newest first");
    assert.ok(text(entries[0]).includes("chose A") && text(entries[0]).includes("skipped B"));
    const unrec = entries.find(e => text(e).includes("not recorded"));
    assert.ok(unrec, "an entry says not recorded");
    assert.ok(unrec.classList.contains("epic-log-unrecorded"));
    assert.ok(text(entries[2]).includes("docs only"));
  });

  await check("An epic with no children renders No cards yet and raises no script error", async () => {
    const {view, errors} = await open("/epics/2", {"/api/epics/2": epic()});
    assert.deepEqual(errors, []);
    assert.ok(text(view).includes("No cards yet"));
    assert.equal(withClass(view, "epic-child").length, 0);
    const empty = withClass(view, "epic-empty").filter(e => text(e).includes("No cards yet"));
    assert.equal(empty.length, 1, "the children box shows the empty note");
    assert.ok(text(empty[0]).includes("No cards yet"));
    assert.equal(withClass(view, "epic-table").length, 0, "no children table in place of the note");
  });

  await check("The list row shows touches E2 and waits on E3, and no chip when there is neither", async () => {
    const {view} = await open("/epics", {"/api/epics": [
      {id: 1, title: "Billing", effective_state: "open", progress: zero, attention: 0, touches: [2], waits_on: [3]},
      {id: 2, title: "Search", effective_state: "open", progress: zero, attention: 0, touches: [], waits_on: []}]});
    const rows = withClass(view, "epic-row");
    assert.deepEqual(withClass(rows[0], "epic-rel").map(text), ["touches E2", "waits on E3"]);
    assert.equal(withClass(rows[1], "epic-rel").length, 0);
  });

  await check("The epic page shows the shared paths and the waits, each linked to the other epic", async () => {
    const {view, errors} = await open("/epics/2", {"/api/epics/2": epic({children: kids}),
      "/api/epics/2/relations": {touches: [{epic: 4, paths: ["src/a.js", "src/b.js"]}],
        waits_on: [{epic: 5, child: 7, on: 50}], waited_on_by: [{epic: 6, child: 60, on: 5}]}});
    assert.deepEqual(errors, []);
    const rows = withClass(view, "epic-relation");
    assert.deepEqual(rows.map(flat), ["touches E4: src/a.js, src/b.js", "C7 waits on C50 of E5", "C60 of E6 waits on C5"]);
    assert.deepEqual(rows.map(r => links(r).map(a => a.getAttribute("href")).filter(h => /^\/epics\//.test(h))),
      [["/epics/4"], ["/epics/5"], ["/epics/6"]]);
  });

  await check("The epic page says None when it touches and waits on nothing, and says so when the relations cannot be read", async () => {
    const none = await open("/epics/2", {"/api/epics/2": epic(),
      "/api/epics/2/relations": {touches: [], waits_on: [], waited_on_by: []}});
    assert.equal(flat(withClass(none.view, "epic-relations")[0]), "Other epics None");
    const gone = await open("/epics/2", {"/api/epics/2": epic()});
    assert.deepEqual(gone.errors, []);
    assert.ok(text(withClass(gone.view, "epic-relations")[0]).includes("unexpected fake route"));
  });

  await check("Report shows the report as literal text and Copy puts it on the clipboard", async () => {
    const report = "# E2: Billing\n\n<b>not bold</b>\n";
    const {ui, view} = await open("/epics/2", {"/api/epics/2": epic()});
    ui.ctx.fetch = async url => ({ok: url === "/api/epics/2/report", status: 200, text: async () => report});
    const copied = [];
    ui.ctx.navigator = {clipboard: {writeText: async t => { copied.push(t); }}};
    const button = label => view.all().find(n => n.tagName === "BUTTON" && text(n) === label);
    const panel = withClass(view, "epic-report")[0];
    assert.equal(panel.hidden, true, "hidden until asked for");
    await button("Report").fire("click");
    assert.equal(panel.hidden, false);
    assert.equal(text(withClass(panel, "epic-report-text")[0]), report);
    assert.equal(panel.all().filter(n => n.tagName === "B").length, 0);
    await button("Copy").fire("click");
    assert.deepEqual(copied, [report]);
  });

  if (failures.length) { console.log(failures.length + " failed"); process.exit(1); }
})().catch(e => { console.log("not ok - " + e.stack); process.exit(1); });
JS
exit $status
