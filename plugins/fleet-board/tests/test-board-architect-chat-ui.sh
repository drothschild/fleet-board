#!/usr/bin/env bash
#
# Plain-bash tests for the planner chat box on the board page: static markup
# checks on index.html plus a node DOM-harness run of board.js against a fake
# planner API. Needs node.
#
# Usage: bash plugins/fleet-board/tests/test-board-architect-chat-ui.sh

set -uo pipefail
unset CDPATH
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
STATIC="$(cd "$SCRIPT_DIR/../scripts/board-web/static" && pwd)"
command -v node >/dev/null 2>&1 || { echo "skipped: node not on PATH"; exit 0; }

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; printf '       %s\n' "$2"; }

echo "Case: index.html swaps the Import plan button for the planner chat panel"
if grep -q 'id="import-btn"' "$STATIC/index.html" || grep -c 'Import plan' "$STATIC/index.html" >/dev/null; then
  fail "index.html no longer contains the Import plan button" "found import-btn or the text Import plan"
else
  pass "index.html no longer contains the Import plan button"
fi
if grep -q 'id="plan-btn"' "$STATIC/index.html" && grep -q 'id="planner"' "$STATIC/index.html" \
  && grep -q 'id="pl-transcript"' "$STATIC/index.html" && grep -q 'id="pl-input"' "$STATIC/index.html" \
  && grep -q 'id="pl-draft"' "$STATIC/index.html"; then
  pass "index.html contains the Plan button and the planner chat panel"
else
  fail "index.html contains the Plan button and the planner chat panel" "plan-btn, planner, pl-transcript, pl-input or pl-draft missing"
fi

echo "Case: the chat box drives the planner API"
DRIVER="$(mktemp)"
trap 'rm -f "$DRIVER"' EXIT
cat > "$DRIVER" <<'JS'
"use strict";
const path = require("node:path");
const loadBoard = require(path.join(process.argv[2], "board-interaction-harness.js"));
const boardJs = path.join(process.argv[3], "board.js");
process.on("unhandledRejection", () => {});
const ok = (name, cond, info) => console.log((cond ? "ok   " : "FAIL ") + name + (cond ? "" : "\t" + info));
(async () => {
  const calls = [];
  let polls = 0, replyDone = false;
  const states = [{key: "backlog", name: "Backlog"}, {key: "ready", name: "Ready"}];
  const h = loadBoard(boardJs, async (url, opts) => {
    const body = opts.body && JSON.parse(opts.body);
    calls.push({url, method: opts.method, body});
    let data;
    if (url === "/api/board") data = {repo: "acme/toy", states, cards: [], run: {state: "idle"}};
    else if (url === "/api/architect" && opts.method === "POST") data = {id: "c1"};
    else if (url === "/api/architect/c1/messages") data = {ok: true};
    else if (url === "/api/architect/c1/draft") data = {import_id: "imp7"};
    else if (url === "/api/architect/c1") {
      polls++;
      data = replyDone
        ? {running: false, turns: [{role: "user", text: "pasted plan"}, {role: "assistant", text: "reply one"}]}
        : {running: true, turns: [{role: "user", text: "pasted plan"}]};
    } else if (url === "/api/import/imp7") {
      data = {state: "ready", elapsed_s: 2, table: "t", cards: {cards: [{key: "a", title: "A"}, {key: "b", title: "B"}]}};
    } else throw new Error("Unexpected request: " + opts.method + " " + url);
    return {ok: true, status: 200, json: async () => data};
  });
  const runTimers = async () => { const t = h.timers.splice(0); for (const fn of t) { try { await fn(); } catch (e) {} } await h.flush(); };
  await h.flush();
  try {
    await h.$("plan-btn").fire("click");
    ok("Plan button opens the chat and starts a conversation", calls.some(c => c.url === "/api/architect" && c.method === "POST") && h.$("planner").hidden === false, JSON.stringify(calls));
    h.$("pl-input").value = "pasted plan";
    await h.$("pl-send").fire("click");
    ok("sending posts to /api/architect/<id>/messages", calls.some(c => c.url === "/api/architect/c1/messages" && c.method === "POST" && c.body && c.body.text === "pasted plan"), JSON.stringify(calls));
    ok("the input is disabled while a reply is running", h.$("pl-input").disabled === true, "disabled=" + h.$("pl-input").disabled);
    ok("a running indicator shows while the reply streams", calls.some(c => c.url === "/api/architect/c1/messages") && h.$("pl-running").hidden === false, "hidden=" + h.$("pl-running").hidden);
    await runTimers();
    ok("the reply is absent while GET reports running true", !/reply one/.test(h.$("pl-transcript").textContent) && h.$("pl-input").disabled === true, h.$("pl-transcript").textContent);
    replyDone = true;
    await runTimers();
    ok("the reply appears in the transcript once GET reports running false", /reply one/.test(h.$("pl-transcript").textContent), h.$("pl-transcript").textContent);
    ok("the input is enabled again after the reply", h.$("pl-input").disabled === false, "disabled=" + h.$("pl-input").disabled);
    await h.$("pl-draft").fire("click");
    ok("Draft cards posts to /api/architect/<id>/draft", calls.some(c => c.url === "/api/architect/c1/draft" && c.method === "POST"), JSON.stringify(calls));
    await runTimers();
    const imp = h.ctx.__test.S.imp;
    ok("Draft cards hands the import id to the existing preview", !!imp && imp.id === "imp7" && calls.some(c => c.url === "/api/import/imp7"), JSON.stringify(imp && imp.id));
    ok("the preview plays the split animation for the returned import", !!imp && (imp.phase === "splitting" || imp.phase === "ready") && h.$("import").hidden === false, JSON.stringify(imp && imp.phase));
  } catch (e) {
    ok("chat box interaction ran without an error", false, String(e && e.message || e));
  }
})();
JS
OUT="$(node "$DRIVER" "$SCRIPT_DIR" "$STATIC" 2>&1)"
while IFS= read -r line; do
  case "$line" in
    "ok   "*) pass "${line#ok   }" ;;
    "FAIL "*) fail "${line#FAIL }" "" ;;
  esac
done <<EOF
$OUT
EOF
case "$OUT" in *"ok   "*) ;; *) fail "driver produced results" "$OUT" ;; esac

echo "Case: Enter sends, Shift+Enter adds a newline"
DRIVER2="$(mktemp)"
trap 'rm -f "$DRIVER" "$DRIVER2"' EXIT
cat > "$DRIVER2" <<'JS'
"use strict";
const path = require("node:path");
const loadBoard = require(path.join(process.argv[2], "board-interaction-harness.js"));
const boardJs = path.join(process.argv[3], "board.js");
process.on("unhandledRejection", () => {});
const ok = (name, cond, info) => console.log((cond ? "ok   " : "FAIL ") + name + (cond ? "" : "\t" + info));
(async () => {
  const calls = [];
  const states = [{key: "backlog", name: "Backlog"}, {key: "ready", name: "Ready"}];
  const h = loadBoard(boardJs, async (url, opts) => {
    calls.push({url, method: opts.method});
    let data;
    if (url === "/api/board") data = {repo: "acme/toy", states, cards: [], run: {state: "idle"}};
    else if (url === "/api/architect" && opts.method === "POST") data = {id: "c1"};
    else if (url === "/api/architect/c1/messages") data = {ok: true};
    else if (url === "/api/architect/c1") data = {running: false, turns: []};
    else throw new Error("Unexpected request: " + opts.method + " " + url);
    return {ok: true, status: 200, json: async () => data};
  });
  const runTimers = async () => { const t = h.timers.splice(0); for (const fn of t) { try { await fn(); } catch (e) {} } await h.flush(); };
  const sends = () => calls.filter(c => c.url === "/api/architect/c1/messages").length;
  // Press a key in the input; returns {sent, prevented}. Lets the reply finish afterwards.
  const press = async (value, extra) => {
    const before = sends();
    let prevented = false;
    h.$("pl-input").value = value;
    await h.$("pl-input").fire("keydown", Object.assign({key: "Enter", preventDefault() { prevented = true; }}, extra));
    const sent = sends() - before;
    await runTimers(); await runTimers();
    return {sent, prevented};
  };
  await h.flush();
  try {
    await h.$("plan-btn").fire("click");
    const plain = await press("hello", {});
    ok("Enter in the planner input with text sends the message", plain.sent === 1, JSON.stringify(plain));
    ok("Enter cancels the default action so no newline is added", plain.prevented === true, JSON.stringify(plain));
    const shift = await press("hello", {shiftKey: true});
    ok("Shift+Enter does not send and the newline is still added", shift.sent === 0 && shift.prevented === false, JSON.stringify(shift));
    const ime = await press("hello", {isComposing: true});
    ok("Enter during an IME composition does not send", ime.sent === 0, JSON.stringify(ime));
    const meta = await press("hello", {metaKey: true});
    ok("Cmd+Enter still sends", meta.sent === 1, JSON.stringify(meta));
    const ctrl = await press("hello", {ctrlKey: true});
    ok("Ctrl+Enter still sends", ctrl.sent === 1, JSON.stringify(ctrl));
    const empty = await press("", {});
    const blank = await press("   \n ", {});
    ok("Enter on an empty or whitespace-only input sends nothing", empty.sent === 0 && blank.sent === 0, JSON.stringify([empty, blank]));
  } catch (e) {
    ok("Enter key interaction ran without an error", false, String(e && e.message || e));
  }
})();
JS
OUT="$(node "$DRIVER2" "$SCRIPT_DIR" "$STATIC" 2>&1)"
while IFS= read -r line; do
  case "$line" in
    "ok   "*) pass "${line#ok   }" ;;
    "FAIL "*) fail "${line#FAIL }" "" ;;
  esac
done <<EOF
$OUT
EOF
case "$OUT" in *"ok   "*) ;; *) fail "enter driver produced results" "$OUT" ;; esac

echo "Case: assistant replies render as markdown, user turns stay plain"
DRIVER3="$(mktemp)"
trap 'rm -f "$DRIVER" "$DRIVER2" "$DRIVER3"' EXIT
cat > "$DRIVER3" <<'JS'
"use strict";
const path = require("node:path");
const loadBoard = require(path.join(process.argv[2], "board-interaction-harness.js"));
const boardJs = path.join(process.argv[3], "board.js");
process.on("unhandledRejection", () => {});
const ok = (name, cond, info) => console.log((cond ? "ok   " : "FAIL ") + name + (cond ? "" : "\t" + info));
// Open the chat with one turn and return the rendered turn element.
async function render(role, text) {
  const states = [{key: "backlog", name: "Backlog"}];
  const h = loadBoard(boardJs, async (url, opts) => {
    let data;
    if (url === "/api/board") data = {repo: "acme/toy", states, cards: [], run: {state: "idle"}};
    else if (url === "/api/architect" && opts.method === "POST") data = {id: "c1"};
    else if (url === "/api/architect/c1/messages") data = {ok: true};
    else if (url === "/api/architect/c1") data = {running: false, turns: [{role, text}]};
    else throw new Error("Unexpected request: " + opts.method + " " + url);
    return {ok: true, status: 200, json: async () => data};
  });
  await h.flush();
  await h.$("plan-btn").fire("click");
  h.$("pl-input").value = "hi";
  await h.$("pl-send").fire("click");
  const t = h.timers.splice(0); for (const fn of t) { try { await fn(); } catch (e) {} } await h.flush();
  const turn = h.$("pl-transcript").children[0];
  const all = turn ? turn.all() : [];
  return {turn, all, tags: all.map(n => n.tagName)};
}
(async () => {
  try {
    let r = await render("assistant", "**bold** and a list:\n- one\n- two");
    const ul = r.all.find(n => n.tagName === "UL");
    ok("An assistant turn with bold and a list renders a strong element and a list with two items",
      r.tags.includes("STRONG") && !!ul && ul.children.filter(c => c.tagName === "LI").length === 2, JSON.stringify(r.tags));
    ok("An assistant turn renders inside an element with the classes pl-turn and md",
      !!r.turn && r.turn.classList.contains("pl-turn") && r.turn.classList.contains("md"), r.turn && r.turn.className);
    r = await render("assistant", "```js\nconst a = 1;\n```");
    const pre = r.all.find(n => n.tagName === "PRE");
    ok("An assistant turn with a fenced code block renders a pre element with the code as its text",
      !!pre && pre.textContent === "const a = 1;", pre ? JSON.stringify(pre.textContent) : JSON.stringify(r.tags));
    r = await render("assistant", "<img src=x onerror=alert(1)>");
    ok("An assistant turn holding an img tag renders that text literally and creates no img element",
      !r.tags.includes("IMG") && r.turn.textContent.includes("<img src=x onerror=alert(1)>"), JSON.stringify([r.tags, r.turn && r.turn.textContent]));
    r = await render("user", "**not bold**");
    ok("A user turn renders the asterisks as text and no strong element",
      !r.tags.includes("STRONG") && r.turn.textContent === "**not bold**" && !r.turn.classList.contains("md"), JSON.stringify([r.tags, r.turn && r.turn.textContent]));
    r = await render("assistant", "[error] **claude** exited 1");
    ok("An assistant turn starting with [error] renders as plain text in a pl-turn element",
      !r.tags.includes("STRONG") && r.turn.textContent === "[error] **claude** exited 1" && r.turn.classList.contains("pl-turn") && !r.turn.classList.contains("md"), JSON.stringify([r.tags, r.turn && r.turn.className]));
    r = await render("assistant", "see [docs](https://example.com/x)");
    const a = r.all.find(n => n.tagName === "A");
    ok("A link in an assistant turn opens in a new tab with rel noopener",
      !!a && a.target === "_blank" && /noopener/.test(a.rel || ""), a ? JSON.stringify([a.target, a.rel]) : JSON.stringify(r.tags));
  } catch (e) {
    ok("markdown chat render ran without an error", false, String(e && e.message || e));
  }
})();
JS
OUT="$(node "$DRIVER3" "$SCRIPT_DIR" "$STATIC" 2>&1)"
while IFS= read -r line; do
  case "$line" in
    "ok   "*) pass "${line#ok   }" ;;
    "FAIL "*) fail "${line#FAIL }" "" ;;
  esac
done <<EOF
$OUT
EOF
case "$OUT" in *"ok   "*) ;; *) fail "markdown driver produced results" "$OUT" ;; esac

echo "Case: chat and import labels say Architect, not Claude or Planner"
TITLE="$(grep -o '<h2 id="pl-h"[^>]*>[^<]*</h2>' "$STATIC/index.html" | sed 's/<[^>]*>//g')"
if [ "$TITLE" = "Architect" ] && ! printf '%s' "$TITLE" | grep -ci claude >/dev/null; then pass "The chat panel heading reads Architect and doesn't contain Claude"; else fail "The chat panel heading reads Architect and doesn't contain Claude" "title: '$TITLE'"; fi
BTN="$(tr '\n' ' ' < "$STATIC/index.html" | grep -o '<button[^>]*id="plan-btn"[^>]*>.*</button>' | sed 's/<\/button>.*//; s/<[^>]*>//g' | tr -s ' ' | sed 's/^ //; s/ $//')"
if [ "$BTN" = "Architect" ]; then pass "The chat button reads Architect"; else fail "The chat button reads Architect" "button text: '$BTN'"; fi
VISIBLE="$(sed 's/<[^>]*>/ /g' "$STATIC/index.html" | grep -c 'Planner')"
if [ "$VISIBLE" = 0 ]; then pass "The page holds no visible text Planner"; else fail "The page holds no visible text Planner" "$VISIBLE lines"; fi
if grep -q '<span>Architect is replying</span>' "$STATIC/index.html"; then pass "The running indicator reads Architect is replying"; else fail "The running indicator reads Architect is replying" "$(grep -o 'pl-running.*' "$STATIC/index.html" | head -1)"; fi
if grep -q '"Reading the plan"' "$STATIC/board.js" && grep -q '"Finished without grouping the plan into any cards."' "$STATIC/board.js" && grep -q '"Grouped in " + elapsed + " s"' "$STATIC/board.js"; then pass "The import status lines read Reading the plan, Finished without grouping the plan into any cards. and Grouped in N s"; else fail "The import status lines read Reading the plan, Finished without grouping the plan into any cards. and Grouped in N s" "$(grep -n 'imp-last").textContent\|without grouping\|rouped ' "$STATIC/board.js")"; fi
if grep -qi 'claude' "$STATIC/index.html"; then fail "No text node or placeholder/aria-label attribute in index.html contains Claude" "$(grep -ni claude "$STATIC/index.html" | head -3)"; else pass "No text node or placeholder/aria-label attribute in index.html contains Claude"; fi
if grep -i 'claude' "$STATIC/board.js" | grep -c '"[^"]*Claude[^"]*"' >/dev/null; then fail "board.js has no user-facing string containing Claude" "$(grep -ni '"[^"]*Claude[^"]*"' "$STATIC/board.js" | head -3)"; else pass "board.js has no user-facing string containing Claude"; fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
