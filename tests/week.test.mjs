import test from "node:test";
import assert from "node:assert/strict";
import vm from "node:vm";
import fs from "node:fs";
import { fileURLToPath } from "node:url";
import crypto from "node:crypto";
import zlib from "node:zlib";
import { spawnSync } from "node:child_process";

const html = fs.readFileSync(new URL("../week.html", import.meta.url), "utf8").replace(/\r\n?/g, "\n");
const script = html.match(/<script>([\s\S]*?)<\/script>/i)[1];
const NOW = Date.parse("2026-10-04T12:00:00Z"), T = NOW / 1000, H = 3600, RESET = Date.parse("2026-10-05T16:00:00Z") / 1000;
class FakeDate extends Date {
  constructor(...a) { if (a.length) super(...a); else super(NOW); }
  static now() { return NOW; }
}
const A = "a".repeat(20), KEY = crypto.randomBytes(32).toString("base64url"), OTHER = crypto.randomBytes(32).toString("base64url");

// One row: [t, session, agent, model, effort, calls, input, w5, w1, read, output, points, assumed share, tools]
const row = (t, points, extra = {}) => [t, 0, extra.agent ?? -1, 0, 0, 1, 10, 20, 30, 1000, 100, points, extra.assumed ?? 0.1, [["Bash", 2]]];
const doc = (over = {}) => ({
  schema: 1, generated_at: new Date(NOW - 6e4).toISOString(), usd_per_point: 10, weights: "sample", complete: true,
  roots: [{ name: "windows", ok: true }], meter: [[T - 2 * H, 10, 1, RESET], [T - H, 15, 1, RESET]],
  models: ["claude-opus-5-5"], efforts: ["high"],
  sessions: [{ id: "abc", title: "Sample work", surface: "thread", repo: "sample-repo", root: "wsl", remote: false, prs: ["example/sample-repo#4"] }],
  agents: [], rows: [row(T - 2 * H + 300, 2)], cloud: [], routines: [], ...over,
});

// The browser's history for one tab: pushState adds a step, back() returns to the one before and says so.
function fakeHistory(listeners) {
  const steps = [null];
  let at = 0;
  return {
    get state() { return steps[at]; },
    get length() { return steps.length; },
    pushState(st) { steps.splice(at + 1); steps.push(structuredClone(st)); at++; },
    back() { if (at > 0) { at--; listeners["win:popstate"]?.({ state: steps[at] }); } },
  };
}
async function boot({ hash = "#" + A + "." + KEY, saved = {}, file, status = 200, truncated } = {}) {
  const els = {}, fetched = [], warned = [], store = new Map(Object.entries(saved)), listeners = {};
  const el = () => ({ textContent: "", innerHTML: "", disabled: false, style: {}, clientWidth: 900, addEventListener(t, f) { this["on" + t] = f; } });
  const ctx = {
    document: { querySelector: (s) => (els[s] ||= el()), querySelectorAll: () => [], addEventListener(t, f) { listeners[t] = f; }, hidden: false },
    addEventListener(t, f) { listeners["win:" + t] = f; }, history: fakeHistory(listeners), setInterval() {}, setTimeout, clearTimeout, console: { ...console, warn: (...a) => warned.push(a) }, Date: FakeDate, Intl, atob, TextDecoder, Response, DecompressionStream,
    crypto: globalThis.crypto, URL, location: { hash },
    localStorage: { getItem: (k) => (store.has(k) ? store.get(k) : null), setItem: (k, v) => store.set(k, String(v)) },
    fetch: async (url) => {
      fetched.push(url);
      if (!url.startsWith("https://api.github.com/")) return new Response(file[url.split("/").pop()]);
      const entries = Object.entries(file || {}).map(([name, content]) => [name, truncated ? { truncated: true, raw_url: truncated + name } : { content }]);
      return new Response(JSON.stringify({ files: Object.fromEntries(entries) }), { status });
    },
  };
  vm.createContext(ctx);
  vm.runInContext(script, ctx);
  const text = () => els["#app"]?.innerHTML ?? "";
  for (let i = 0; i < 20000 && !text(); i++) await new Promise((r) => setImmediate(r));
  // Test data goes into the page as a value, never as source text.
  const run = (code, input) => { ctx.input = input; return vm.runInContext(code, ctx); };
  return { ctx, els, fetched, warned, store, listeners, app: text, run };
}
// Objects made inside the page have another realm's prototypes; a JSON round trip makes them comparable.
const plain = (v) => JSON.parse(JSON.stringify(v));

function sealOne(d, key) {
  const iv = crypto.randomBytes(12), c = crypto.createCipheriv("aes-256-gcm", Buffer.from(key, "base64url"), iv);
  const ct = Buffer.concat([c.update(zlib.gzipSync(JSON.stringify(d))), c.final(), c.getAuthTag()]);
  return JSON.stringify({ v: 1, enc: "A256GCM", zip: "gzip", iv: iv.toString("base64url"), ct: ct.toString("base64url") });
}
// The gist's files: the index and its daily documents.
function seal(d, key = KEY, parts = [d]) {
  const days = parts.map((_, i) => `timeline-2026-10-0${i + 1}.json`);
  const files = { "timeline.json": sealOne({ schema: 1, index: true, generated_at: d.generated_at, complete: d.complete, roots: d.roots, days }, key) };
  parts.forEach((part, i) => { files[days[i]] = sealOne(part, key); });
  return files;
}

test("the page's script is the one its content security policy allows", () => {
  const csp = html.match(/http-equiv="Content-Security-Policy" content="([^"]*)"/)[1];
  // Beside its own script, the page may run only files from its own origin: the three.js kept under vendor/.
  assert.ok(csp.includes(`script-src 'sha256-${crypto.createHash("sha256").update(script, "utf8").digest("base64")}' 'self';`));
  assert.ok(csp.startsWith("default-src 'none'"));
  assert.doesNotMatch(csp, /unsafe-eval|script-src[^;]*(https?:|\*|unsafe-inline)/);
  assert.ok(html.indexOf("Content-Security-Policy") < html.indexOf("<script"));
});

test("an encrypted, gzipped timeline is drawn with its work, model, effort and confidence", async () => {
  const p = await boot({ file: seal(doc()) });
  assert.match(p.app(), /Sample work/);
  p.listeners.keydown({ key: "ArrowRight", preventDefault() {} });
  p.run("state.bucket = null; state.open = true; state.from = input; render()", T - 2 * H);
  assert.match(p.app(), /opus-5-5/);
  assert.match(p.app(), /high effort/);
  assert.match(p.app(), /class="conf high"/);
  const links = [...p.app().matchAll(/href="([^"]*)"/g)].map((m) => m[1]);
  assert.ok(links.some((h) => h === "https://github.com/example/sample-repo/pull/4"));
  assert.equal(p.store.size, 0, "this page never saves a link");
});

test("hostile strings are escaped and a hostile number is refused", async () => {
  const bad = doc();
  bad.sessions[0].title = '"><img src=x onerror=1>';
  bad.sessions[0].prs = ["javascript:alert(1)#1"];
  const p = await boot({ file: seal(bad) });
  assert.doesNotMatch(p.app(), /<img|href="javascript/);
  assert.match(p.app(), /&lt;img/);
  const worse = doc();
  worse.rows[0][5] = "<img src=x>";
  const q = await boot({ file: seal(worse) });
  assert.doesNotMatch(q.app(), /<img/);
  assert.match(q.app(), /timeline\.json is malformed: rows\[0\]/);
});

test("a wrong key, a missing file and a link unlike the saved one are explained, and nothing else is fetched", async () => {
  assert.match((await boot({ file: seal(doc(), OTHER) })).app(), /key does not match/);
  assert.match((await boot({})).app(), /No timeline in the gist yet/);
  const p = await boot({ saved: { gist: "b".repeat(20) + "." + OTHER }, file: seal(doc()) });
  assert.match(p.app(), /differs from the one saved/);
  assert.equal(p.fetched.length, 0);
});

const split = (p, d) => plain(p.run("infer(input, entries(input))", d));
const total = (a) => a.reduce((t, e) => t + e.points, 0);

test("the meter's rise splits into what the logs cover and what is inferred, and the two add up to it", async () => {
  const p = await boot({ file: seal(doc()) });
  const s = split(p, doc());
  assert.equal(total(s.covered).toFixed(9), "2.000000000");
  assert.equal(total(s.extra).toFixed(9), "3.000000000");
  assert.ok(s.extra.every((e) => e.surface === "unlogged" && e.confidence === "low" && e.inferred));
  // Logs that estimate more than the meter rose cover all of it and no more.
  const over = split(p, doc({ rows: [row(T - 2 * H + 300, 6)] }));
  assert.equal(total(over.covered), 5);
  assert.deepEqual(over.extra, []);
});

test("unexplained use is called cloud only within 15 minutes of a trace, not across a session's idle days", async () => {
  const p = await boot({ file: seal(doc()) });
  // One session with a trace two days before the rise and one inside it: only the buckets near the latter count.
  const s = split(p, doc({ rows: [], meter: [[T - 3 * H, 10, 1, RESET], [T - H, 15, 1, RESET]], cloud: [["remote_projects", [T - 50 * H, T - 2 * H], []]] }));
  const cloud = s.extra.filter((e) => e.surface === "guess"), none = s.extra.filter((e) => e.surface === "unlogged");
  assert.ok(cloud.length > 0 && none.length > 0);
  assert.ok(cloud.every((e) => Math.abs(e.t - (T - 2 * H)) <= 900));
  assert.equal((total(cloud) + total(none)).toFixed(9), "5.000000000");
});

test("a rise is matched with logged use hours either side before it is called inferred, but not across a reset", async () => {
  const p = await boot({ file: seal(doc()) });
  const meter = [[T - 8 * H, 10, 1, RESET], [T - 7 * H, 13, 1, RESET]];
  // The call that explains the rise is logged two hours after the meter showed it.
  assert.deepEqual(split(p, doc({ meter: [...meter, [T - H, 13, 1, RESET]], rows: [row(T - 5 * H, 3)] })).extra, []);
  const next = RESET + 7 * 86400;
  const s = split(p, doc({ meter: [...meter, [T - 6 * H, 0, 0, next], [T - H, 0, 0, next]], rows: [row(T - 5 * H, 3)] }));
  assert.equal(total(s.extra).toFixed(9), "3.000000000");
});

test("an estimate the meter shows later is not counted twice, and a weekly reset starts over", async () => {
  const p = await boot({ file: seal(doc()) });
  assert.deepEqual(split(p, doc({ meter: [[T - 2 * H, 10, 0, RESET], [T - 2 * H + 600, 10, 0, RESET], [T - H, 12, 0, RESET]] })).extra, []);
  const next = RESET + 7 * 86400;
  const s = split(p, doc({ rows: [], meter: [[T - 2 * H, 90, 0, RESET], [T - H, 4, 0, next]] }));
  assert.equal(total(s.extra).toFixed(9), "4.000000000");
  assert.deepEqual(s.resets, [T - H]);
});

test("unexplained rise lands between its two readings, and after a reset in the new week", async () => {
  const p = await boot({ file: seal(doc()) });
  const s = split(p, doc({ rows: [], meter: [[T - 3 * H + 10, 10, 1, RESET], [T - 3 * H + 910, 13, 1, RESET]] }));
  assert.ok(s.extra.every((e) => e.t > T - 3 * H + 10 && e.t < T - 3 * H + 910));
  assert.equal(total(s.extra).toFixed(9), "3.000000000");
  // A first reading of 2 after the reset belongs to the new week, in one bucket just before that reading.
  const next = RESET + 7 * 86400;
  const r = split(p, doc({ rows: [], meter: [[RESET - 300, 90, 0, RESET], [RESET + 310, 2, 0, next]] }));
  assert.deepEqual(r.extra.map((e) => [e.t, e.points]), [[RESET + 300, 2]]);
});

test("the week's steepest rises are labelled with the work behind them", async () => {
  const meter = [[T - 20 * H, 1, 0, RESET], [T - 19 * H, 9, 0, RESET], [T - 5 * H, 9, 0, RESET], [T - 4 * H, 14, 0, RESET]];
  const p = await boot({ file: seal(doc({ meter, rows: [row(T - 20 * H + 300, 7)] })) });
  const found = plain(p.run("state.rises.map((r) => [r.up, r.what])"));
  assert.deepEqual(found, [[8, "Sample work"], [5, "mostly not logged here"]]);
  assert.match(p.app(), /\+8% ·/);
});

test("the projection carries the week's average pace to the reset, or to when it runs out", async () => {
  const p = await boot({ file: seal(doc()) });
  const run = (used, elapsed) => plain(p.run("projection(input, input.at)", { used, at: 1000000 + elapsed, week: { start: 1000000, end: 1000000 + 7 * 86400 } }));
  assert.deepEqual(run(20, 86400), { atReset: 140, full: 1000000 + 5 * 86400 });
  assert.deepEqual(run(10, 86400), { atReset: 70, full: null });
  assert.equal(run(1, 3600), null);
});

const click = (p, dataset, tag = "button") => p.listeners["doc:click"] ? p.listeners["doc:click"]({ target: { closest: () => ({ dataset, matches: (q) => q === tag }) } })
  : p.listeners.click({ target: { closest: () => ({ dataset, matches: (q) => q === tag }) } });

test("what may also have been running is listed with how likely it was", async () => {
  const p = await boot({ file: seal(doc({ cloud: [["remote_projects", [T - 2 * H + 300], ["sample-skill"]]] })) });
  click(p, { all: "1" });
  assert.match(p.app(), /May also have been running/);
  assert.match(p.app(), /Cloud project thread/);
  assert.match(p.app(), /sample-skill/);
  assert.match(p.app(), />likely</);
});

// Two threads, one run on the laptop and one in the cloud, in different projects, plus a scheduled headless run.
const mixed = () => {
  const d = doc();
  d.sessions = [
    { id: "l", title: "Laptop thread", surface: "thread", repo: "repos", root: "wsl", prs: ["example/alpha#1"], project: "Project A", scheduled: false },
    { id: "c", title: "Cloud thread", surface: "cloud", kind: "Project thread", repo: "beta", root: "cloud", prs: [], project: "Project B" },
    { id: "h", title: "Nightly run", surface: "headless", repo: "gamma", root: "windows", prs: [], scheduled: true },
  ];
  d.agents = [{ id: "a", type: "Explore", desc: "Look around" }];
  const at = (s, points, agent = -1) => { const r = row(T - 2 * H + 300, points, { agent }); r[1] = s; return r; };
  d.sessions[0].entry = "sdk-cli";
  d.sessions[2].entry = "sdk-cli";
  d.rows = [at(0, 2), at(1, 1), at(2, 0.5), at(0, 0.25, 0)];
  for (const [i, client, trigger] of [[0, "ios", "human"], [2, "", "scheduled"], [3, "ios", "human"]]) d.rows[i].push([], client, trigger);
  for (const r of d.rows) if (r.length === 14 + 3) r.splice(14, r.length - 14, r[r.length - 3], r[r.length - 2], r[r.length - 1]);
  return d;
};

test("project threads count as project threads wherever they ran, and where they ran is its own slice", async () => {
  const p = await boot({ file: seal(mixed()) });
  const by = (dim) => plain(p.run("(() => { const o = {}; for (const e of state.all) if (!e.inferred) { const k = keyOf(e, input); o[k] = (o[k] || 0) + e.points; } return o; })()", dim));
  assert.deepEqual(by("parent"), { thread: 3.25, headless: 0.5 });
  assert.deepEqual(by("surface"), { thread: 3, headless: 0.5, subagent: 0.25 });
  assert.deepEqual(by("where"), { WSL: 2.25, Cloud: 1, Windows: 0.5 });
  assert.deepEqual(by("client"), { "iPhone app": 2.25, "No person": 0.5, "Not recorded": 1 });
  assert.deepEqual(by("trigger"), { "A person": 2.25, "A schedule": 0.5, "Not recorded": 1 });
  assert.deepEqual(by("app"), { "Project thread runner": 2.25, "Cloud container": 1, "Headless": 0.5 });
  assert.deepEqual(by("project"), { "Project A": 2.25, "Project B": 1, "No project": 0.5 });
  assert.deepEqual(by("repo"), { alpha: 2.25, beta: 1, gamma: 0.5 });
  assert.deepEqual(by("sched"), { "On demand": 3.25, Scheduled: 0.5 });
});

test("choosing a slice regroups the page, and choosing a group shows only it", async () => {
  const p = await boot({ file: seal(mixed()) });
  click(p, { dim: "project" });
  assert.match(p.app(), /data-only="Project A"/);
  assert.match(p.app(), /Nightly run/);
  click(p, { only: "Project B" });
  assert.match(p.app(), /Cloud thread/);
  assert.doesNotMatch(p.app(), /Nightly run|Laptop thread/);
  click(p, { only: "Project B" });
  assert.match(p.app(), /Laptop thread/);
});

test("week totals and the headline are parts of the meter's rise, also under a filter", async () => {
  const p = await boot({ file: seal(mixed()) });
  const total = () => p.run("meterParts(state.model).reduce((t, e) => t + e.points, 0)");
  assert.equal(total().toFixed(9), "5.000000000");
  click(p, { only: "thread" });
  assert.ok(total() < 5 && total() > 0);
});

test("the logs' own labels read in words", async () => {
  const p = await boot({ file: seal(doc()) });
  assert.deepEqual(plain(p.run('[named(CLIENTS, "claude-in-hearth"), named(TRIGGERS, "system"), named(CLIENTS, "something_new"), named(CLIENTS, "")]')),
    ["Project chat", "The system", "something_new", "Not recorded"]);
});

test("a coordinator is its own surface, apart from project threads", async () => {
  const d = mixed();
  d.sessions[1].kind = "Project coordinator";
  const p = await boot({ file: seal(d) });
  assert.deepEqual(plain(p.run("[...new Set(state.all.filter((e) => !e.inferred).map((e) => keyOf(e, 'parent')))].sort()")), ["coordinator", "headless", "thread"]);
});

test("on a narrow screen each numbered rise on the chart is described under it", async () => {
  const meter = [[T - 20 * H, 1, 0, RESET], [T - 19 * H, 9, 0, RESET], [T - 5 * H, 9, 0, RESET], [T - 4 * H, 14, 0, RESET]];
  const p = await boot({ file: seal(doc({ meter, rows: [row(T - 20 * H + 300, 7)] })) });
  p.els["#app"].clientWidth = 416;
  p.run("render()");
  const list = p.app().slice(p.app().indexOf('class="bars risers"'));
  assert.match(list, /data-rise="0"[\s\S]*Sample work[\s\S]*\+8%/);
  assert.match(list, /data-rise="1"[\s\S]*mostly not logged here[\s\S]*\+5%/);
});

test("logged figures are scaled to what the meter holds, with the coefficient shown", async () => {
  // The logs price 8 points; the meter rose 5.
  const p = await boot({ file: seal(doc({ rows: [row(T - 2 * H + 300, 8)] })) });
  const sum = p.run("state.model.list.filter((e) => !e.inferred).reduce((t, e) => t + e.points, 0)");
  assert.equal(sum.toFixed(9), "5.000000000");
  assert.equal(p.run("state.model.scale").toFixed(9), "0.625000000");
  assert.match(p.app(), /Scaled <b>×0\.63<\/b>/);
  assert.match(p.app(), /×0\.63 this week/);
  assert.doesNotMatch(p.app(), /Logs price at/);
  // Logs that explain less than the meter are left as they are.
  const q = await boot({ file: seal(doc()) });
  assert.equal(q.run("state.model.scale"), 1);
  assert.doesNotMatch(q.app(), /Scaled <b>/);
});

test("a filter stays when the slice changes, and the two-way table reads one slice against another", async () => {
  const p = await boot({ file: seal(mixed()) });
  click(p, { dim: "project" });
  const table = () => p.app().slice(p.app().indexOf('class="cross"'), p.app().indexOf("</table>"));
  // Projects down, where they ran across.
  assert.match(table(), /WSL[\s\S]*Cloud[\s\S]*Windows/);
  assert.match(table(), /data-cell="Project A" data-col="WSL"/);
  assert.doesNotMatch(table(), /data-cell="Project A" data-col="Cloud"/);
  click(p, { only: "Project A" });
  click(p, { dim: "where" });
  assert.deepEqual(plain(p.run("state.filters")), { project: "Project A" });
  assert.deepEqual(plain(p.run("[...new Set(shownOnly(meterParts(state.model)).map((e) => keyOf(e, 'where')))]")), ["WSL"]);
  assert.match(p.app(), /data-drop="project">Project: Project A/);
  assert.doesNotMatch(p.app(), /Nightly run/);
  click(p, { drop: "" });
  assert.deepEqual(plain(p.run("state.filters")), {});
  p.listeners.change({ target: { dataset: { cross: "" }, value: "model" } });
  assert.equal(p.run("state.cross"), "model");
  click(p, { cell: "WSL", col: "opus-5-5" });
  assert.deepEqual(plain(p.run("state.filters")), { where: "WSL", model: "opus-5-5" });
});

const pick = (p, dataset, value) => p.listeners.change({ target: { dataset, value } });
const settle = async () => { for (let i = 0; i < 20; i++) await new Promise((r) => setImmediate(r)); };

test("skill is a slice: one, several or none each a group that filters, crosses and stacks, adding up to the meter", async () => {
  const d = mixed();
  d.rows[0][14] = ["plugin:writing-adrs"];
  d.rows[1][14] = ["writing-adrs", "plugin:dataviz"];
  d.routines = [[T - 2 * H + 300, T - 2 * H + 600, "Sample routine", "claude-opus-5-5", 1]];
  const p = await boot({ file: seal(d) });
  const keys = plain(p.run("state.all.filter((e) => !e.inferred).map((e) => [e.routine ? 'routine' : e.lane, keyOf(e, 'skill')])"));
  assert.deepEqual(Object.fromEntries(keys), { "0/-1": "writing-adrs", "1/-1": "dataviz + writing-adrs", "2/-1": "No skill", "0/0": "No skill", routine: "Not recorded" });
  click(p, { dim: "skill" });
  assert.match(p.app(), /data-dim="skill" aria-pressed="true">Skill</);
  assert.match(p.app(), /data-only="dataviz \+ writing-adrs"/);
  const sums = plain(p.run("[...crossed(meterParts(state.model), 'skill', 'where').rows]"));
  assert.ok(Math.abs(sums.reduce((a, [, v]) => a + v, 0) - 5) < 1e-9);
  click(p, { only: "writing-adrs" });
  assert.match(p.app(), /data-drop="skill">Skill: writing-adrs/);
  assert.doesNotMatch(p.app(), /Cloud thread|Nightly run/);
  click(p, { drop: "" });
  click(p, { dim: "project" });
  assert.match(p.app(), /<select data-cross[\s\S]*?<option value="skill">Skill</);
  pick(p, { depth: "" }, "skill");
  const cb = plain(p.run("state.cube"));
  for (const label of ["writing-adrs", "dataviz + writing-adrs", "No skill"]) assert.ok(cb.layers.some((l) => l.label === label), label);
});

test("a third slice turns each cell of the table into a stack whose blocks add up to it", async () => {
  const p = await boot({ file: seal(mixed()) });
  click(p, { dim: "project" });
  assert.match(p.app(), /<select data-depth aria-label="Third slice"><option value="">Add a third<\/option>/);
  assert.doesNotMatch(p.app(), /id="cube"/);
  assert.equal(p.run("state.cube"), null);
  // Neither slice already in the table is offered as the third.
  const offered = () => p.app().match(/<select data-depth[\s\S]*?<\/select>/)[0];
  assert.doesNotMatch(offered(), /value="(project|where)"/);
  pick(p, { depth: "" }, "surface");
  assert.equal(p.run("state.depth"), "surface");
  assert.match(p.app(), /id="cube"/);
  assert.match(offered(), /<option value="">Flat<\/option>/);
  assert.match(p.app(), /class="cross"/);
  const cb = plain(p.run("state.cube"));
  assert.deepEqual(cb.rows.map((r) => r.label), ["Project A", "Project B", "No project", "Not logged"]);
  assert.deepEqual(cb.layers.map((l) => l.label), ["Project threads", "Subagents", "Headless", "Not logged"]);
  // Project A on WSL is a thread with its subagent on top, in the surface slice's own order and colors.
  const stack = cb.towers.find((t) => cb.rows[t.r].key === "Project A" && cb.cols[t.c].key === "WSL");
  assert.deepEqual(stack.parts.map((x) => x.k), ["thread", "subagent"]);
  assert.equal(cb.layers[0].color, "var(--c0)");
  const cells = plain(p.run("[...crossed(meterParts(state.model), state.dim, state.cross).cells]"));
  assert.equal(cb.towers.length, cells.length);
  for (const t of cb.towers) {
    const cell = cells.find(([k]) => k === cb.rows[t.r].key + "\u0000" + cb.cols[t.c].key)[1];
    assert.ok(Math.abs(t.total - cell) < 1e-9 && Math.abs(t.parts.reduce((a, x) => a + x.v, 0) - cell) < 1e-9);
  }
  for (const l of cb.layers) assert.match(p.app(), new RegExp(`data-layer="${l.key}" aria-pressed="false"`));
});

test("three.js is asked for only once a third slice is chosen, and the table stays when it does not come", async () => {
  const p = await boot({ file: seal(mixed()) });
  click(p, { dim: "project" });
  pick(p, { cross: "" }, "model");
  assert.equal(p.run("THREE_URL"), "./vendor/three.module.js");
  // This harness refuses every import(), and the page reports each refusal once: that is how a request is seen here.
  await settle();
  assert.deepEqual(p.warned, []);
  pick(p, { depth: "" }, "surface");
  assert.equal(p.els["#cube"].textContent, "Building the model…");
  await settle();
  assert.equal(p.warned.length, 1);
  assert.equal(p.warned[0][0], "three.js did not load:");
  assert.equal(p.els["#cube"].textContent, "The 3D view could not load. The table below still works.");
  assert.match(p.app(), /class="cross"/);
  click(p, { dim: "repo" });
  await settle();
  assert.equal(p.warned.length, 1);
  // Choosing a third slice again tries once more.
  pick(p, { depth: "" }, "effort");
  await settle();
  assert.equal(p.warned.length, 2);
  pick(p, { depth: "" }, "");
  assert.equal(p.run("state.depth"), null);
  assert.doesNotMatch(p.app(), /id="cube"/);
});

test("a block of the model filters by all three slices, and one group can be lifted out of the stacks", async () => {
  const p = await boot({ file: seal(mixed()) });
  click(p, { dim: "project" });
  pick(p, { depth: "" }, "surface");
  // What a tap on the thread block of Project A on WSL leaves behind.
  p.run("state.tower = input", { r: "Project A", c: "WSL", k: "thread" });
  const said = p.run("pickout(state.cube)");
  assert.match(said, /<b>Project A<\/b> × <b>WSL<\/b> × <b>.*Project threads<\/b>/);
  assert.match(said, /of a [\d.]+% stack/);
  assert.match(said, /data-cell="Project A" data-col="WSL" data-deep="thread"/);
  click(p, { layer: "subagent" });
  assert.equal(p.run("state.layer"), "subagent");
  assert.equal(p.run("state.tower"), null);
  assert.match(p.app(), /data-layer="subagent" aria-pressed="true"/);
  assert.match(p.app(), /data-layer="thread" aria-pressed="false" class="off"/);
  click(p, { layer: "subagent" });
  assert.equal(p.run("state.layer"), null);
  click(p, { cell: "Project A", col: "WSL", deep: "thread" });
  assert.deepEqual(plain(p.run("state.filters")), { project: "Project A", where: "WSL", surface: "thread" });
  // A slice cannot be crossed with itself: slicing by the third one returns the table to two.
  click(p, { drop: "" });
  click(p, { dim: "surface" });
  assert.equal(p.run("state.depth"), null);
  // An unknown slice is refused.
  pick(p, { depth: "" }, "constructor");
  assert.equal(p.run("state.depth"), null);
});

test("a filter is undone by the Undo chip or Back, step by step, and Show all clears it", async () => {
  const p = await boot({ file: seal(mixed()) });
  click(p, { dim: "project" });
  assert.doesNotMatch(p.app(), /data-undo/);
  click(p, { only: "Project B" });
  click(p, { cell: "Project B", col: "Cloud" });
  assert.deepEqual(plain(p.run("state.filters")), { project: "Project B", where: "Cloud" });
  // The filters and the way back sit in the sticky bar at the top, which stays on screen as the page scrolls.
  const slicer = () => p.app().slice(p.app().indexOf('class="slicer"'), p.app().indexOf('aria-label="Show only"'));
  assert.match(slicer(), /data-undo="1"/);
  assert.match(slicer(), /data-drop="where">Ran on: Cloud/);
  assert.match(slicer(), /data-drop="">Show all/);
  click(p, { undo: "1" });
  assert.deepEqual(plain(p.run("state.filters")), { project: "Project B" });
  p.ctx.history.back();
  assert.deepEqual(plain(p.run("state.filters")), {});
  assert.match(p.app(), /Laptop thread/);
  assert.doesNotMatch(p.app(), /data-undo/);
  // Show all is itself a step: Undo brings the filters back.
  click(p, { cell: "Project A", col: "WSL" });
  click(p, { drop: "" });
  assert.deepEqual(plain(p.run("state.filters")), {});
  click(p, { undo: "1" });
  assert.deepEqual(plain(p.run("state.filters")), { project: "Project A", where: "WSL" });
  // A state from history is checked: an unknown slice or a non-string group is dropped.
  p.listeners["win:popstate"]({ state: { filters: { constructor: "x", project: 5, where: "WSL" }, layer: 7 } });
  assert.deepEqual(plain(p.run("state.filters")), { where: "WSL" });
  assert.equal(p.run("state.layer"), null);
});

test("the model has a full-screen view with its own way back, and leaves it when the third slice goes", async () => {
  const p = await boot({ file: seal(mixed()) });
  click(p, { dim: "project" });
  pick(p, { depth: "" }, "surface");
  assert.match(p.app(), /class="cubebox"/);
  assert.match(p.app(), /data-full="1" aria-label="Full screen"/);
  click(p, { full: "1" });
  assert.equal(p.run("state.full"), true);
  assert.match(p.app(), /class="cubebox full"/);
  assert.match(p.app(), /data-full="0" aria-label="Leave full screen"/);
  // A filter set in full screen can be taken back without leaving it.
  click(p, { cell: "Project A", col: "WSL", deep: "thread" });
  const box = () => p.app().slice(p.app().indexOf('class="cubebox full"'));
  assert.match(box(), /data-undo="1"/);
  assert.match(box(), /data-drop="">Show all/);
  click(p, { undo: "1" });
  assert.deepEqual(plain(p.run("state.filters")), {});
  p.listeners.keydown({ key: "Escape", target: {}, preventDefault() {} });
  assert.equal(p.run("state.full"), false);
  assert.match(p.app(), /class="cubebox"/);
  click(p, { full: "1" });
  pick(p, { depth: "" }, "");
  assert.equal(p.run("state.full"), false);
  assert.doesNotMatch(p.app(), /cubebox/);
});

test("past eight groups in the third slice the smallest are stacked as one, and a phone's model holds fewer stacks", async () => {
  // The meter rises 60 points over 59.4 logged: every row is covered, and the rest is one more stack with no log.
  const d = doc({ meter: [[T - 2 * H, 10, 1, RESET], [T - H, 70, 1, RESET]], models: Array.from({ length: 11 }, (_, i) => "claude-model-" + String.fromCharCode(97 + i)) });
  d.sessions = Array.from({ length: 9 }, (_, i) => ({ id: "s" + i, title: "Work " + i, surface: "thread", repo: "repo-" + i, root: "wsl", prs: [], project: "Project " + i }));
  d.rows = [];
  d.sessions.forEach((_, s) => d.models.forEach((_, m) => { const r = row(T - 2 * H + 300, 0.02 * (m + 1) * (s + 1)); r[1] = s; r[3] = m; d.rows.push(r); }));
  const p = await boot({ file: seal(d) });
  click(p, { dim: "project" });
  pick(p, { depth: "" }, "model");
  const cb = plain(p.run("state.cube"));
  assert.equal(cb.layers.length, 9);
  assert.deepEqual(cb.layers[8].key, "~rest");
  assert.equal(cb.layers[8].label, "4 smaller");
  assert.equal(cb.towers.length, 10);
  const whole = cb.towers.reduce((a, t) => a + t.total, 0);
  assert.ok(Math.abs(cb.layers.reduce((a, l) => a + l.total, 0) - whole) < 1e-9);
  for (const t of cb.towers) assert.ok(Math.abs(t.parts.reduce((a, x) => a + x.v, 0) - t.total) < 1e-9);
  // The rest is not one group, so its block filters by row and column only.
  p.run("state.tower = input", { r: cb.rows[0].key, c: cb.cols[0].key, k: "~rest" });
  assert.doesNotMatch(p.run("pickout(state.cube)"), /data-deep/);
  assert.equal(cb.cut, false);
  const small = plain(p.run("cube(state.model, 8, 6)"));
  assert.equal(small.rows.length, 8);
  assert.equal(small.cut, true);
});

test("the three.js files are the ones three@0.187.0 published, and load nothing else", () => {
  const read = (name) => fs.readFileSync(new URL("../vendor/" + name, import.meta.url));
  const sha = (name) => crypto.createHash("sha256").update(read(name)).digest("hex");
  assert.equal(sha("three.module.js"), "104f56145899722094556490d787aae0617cc2fc3382f31df02d724ea1aee341");
  assert.equal(sha("three.core.js"), "613e370f76638fdef83926642bf256dc9615684922de1ce1f63a8583e5d78578");
  for (const name of ["three.module.js", "three.core.js"]) {
    const text = read(name).toString("utf8");
    assert.deepEqual([...new Set([...text.matchAll(/^(?:import|export)\b[^;]*?\bfrom\s*['"]([^'"]+)['"]/gm)].map((m) => m[1]))], name === "three.module.js" ? ["./three.core.js"] : []);
    assert.doesNotMatch(text, /\bimport\s*\(/);
  }
});

test("Duet's channels are marked as Duet's among the projects", async () => {
  const d = mixed();
  d.sessions[0] = { ...d.sessions[0], surface: "duet", kind: "Claude Duet", root: "cloud", project: "Claude" };
  d.sessions[1] = { ...d.sessions[1], surface: "duet", kind: "Claude Duet", project: "meta" };
  const p = await boot({ file: seal(d) });
  assert.deepEqual(plain(p.run("[...new Set(state.all.filter((e) => !e.inferred).map((e) => keyOf(e, 'project')))].sort()")), ["Claude Duet", "Duet · meta", "No project"]);
  assert.ok(plain(p.run("[...new Set(state.all.filter((e) => !e.inferred).map((e) => keyOf(e, 'parent')))]")).includes("duet"));
});

test("tapping a week chart reads out the hour and leaves the zoom where it is", async () => {
  const p = await boot({ file: seal(doc()) });
  const from = p.run("state.from");
  const out = { textContent: "" };
  const svg = { dataset: {}, matches: (q) => q === "svg.pick", getBoundingClientRect: () => ({ left: 0, width: 900 }), parentElement: { querySelector: () => out } };
  p.listeners.click({ clientX: 800, target: { closest: () => svg } });
  assert.equal(p.run("state.from"), from);
  assert.match(out.textContent, /meter/);
  assert.equal(p.listeners.pointerdown, undefined);
});

test("the rate chart toggles between hourly and daily bars and keeps the choice", async () => {
  const p = await boot({ file: seal(doc()) });
  assert.match(p.app(), /% per hour/);
  const button = { dataset: { rate: "day" }, matches: () => false, closest: () => button };
  p.listeners.click({ target: { closest: () => button } });
  assert.match(p.app(), /% per day/);
  assert.match(p.app(), /data-by="day"/);
  assert.match(p.app(), /class="total"/);
  assert.equal(p.store.get("rateBy"), "day");
  // The days cover the week without gap or overlap, and hold the same use as the hours.
  const [hours, daily, edges] = plain(p.run("[state.hours.slots.reduce((a, s) => a + s.total, 0), state.hours.days.reduce((a, s) => a + s.total, 0), [state.hours.week.start, ...state.hours.days.map((d) => d.end)]]"));
  assert.ok(hours > 0 && Math.abs(hours - daily) < 1e-9);
  assert.deepEqual(plain(p.run("[...state.hours.days.map((d) => d.t), state.hours.week.end]")), edges);
  const out = { textContent: "" };
  const svg = { dataset: { by: "day" }, matches: (q) => q === "svg.pick", getBoundingClientRect: () => ({ left: 0, width: 900 }), parentElement: { querySelector: () => out } };
  p.listeners.click({ clientX: 450, target: { closest: () => svg } });
  assert.match(out.textContent, /^\w{3}, \w{3} \d+/);
  const again = await boot({ file: seal(doc()), saved: { rateBy: "day" } });
  assert.match(again.app(), /% per day/);
});

test("Both draws the hours over a box for each day and says the day with a tapped hour", async () => {
  const p = await boot({ file: seal(doc()), saved: { rateBy: "both" } });
  assert.match(p.app(), /% per hour, day</);
  assert.match(p.app(), /class="daybox"/);
  assert.equal(p.app().match(/class="right"/g).length, 4, "three figures and a caption on the right-hand axis");
  const out = { textContent: "" };
  const svg = { dataset: { by: "both" }, matches: (q) => q === "svg.pick", getBoundingClientRect: () => ({ left: 0, width: 900 }), parentElement: { querySelector: () => out } };
  p.listeners.click({ clientX: 450, target: { closest: () => svg } });
  assert.match(out.textContent, /\(day [\d.<]+%\)/);
  const bad = await boot({ file: seal(doc()), saved: { rateBy: "<b>" } });
  assert.match(bad.app(), /% per hour</);
});

test("a tap on Refresh says it is working, then that it checked, then goes back", async () => {
  const p = await boot({ file: seal(doc()) });
  const later = [];
  p.ctx.setTimeout = (f) => later.push(f);
  const button = p.els["#refresh"], range = p.els["#range"], usual = range.textContent;
  const done = button.onclick();
  assert.equal(button.className, "busy");
  assert.equal(button.disabled, true);
  assert.equal(range.textContent, "Refreshing…");
  await done;
  assert.equal(button.className, "done");
  assert.equal(button.disabled, false);
  assert.match(range.textContent, /^✓ Checked · updated /);
  later.at(-1)();
  assert.equal(button.className, "");
  assert.equal(range.textContent, usual);
});

test("the zoom names its date and Eastern, and its gridlines fall on round Eastern hours", async () => {
  const p = await boot({ file: seal(doc()) });
  p.run("state.span = 12 * HOUR; state.from = null; render(); state.from = state.hours.week.start; render()");
  const zoom = p.app().slice(p.app().indexOf('id="drill"'));
  assert.match(zoom, /<h2>Zoom · \w{3}, \w{3} \d+.* to .* ET<\/h2>/);
  const hours = [...zoom.slice(0, zoom.indexOf("</svg></div>")).matchAll(/text-anchor="middle">(\d+)\s([AP]M)</g)].map(([, h, half]) => (Number(h) % 12) + (half === "PM" ? 12 : 0));
  assert.ok(hours.length >= 3, "labels were read");
  assert.deepEqual(hours.filter((h) => h % 2 !== 0), []);
});

test("rate comes before the climb, the zoom is its own marked section, and the old figures are gone", async () => {
  const p = await boot({ file: seal(doc()) });
  const html_ = p.app();
  assert.ok(html_.indexOf(">Rate ") < html_.indexOf(">The climb "));
  assert.match(html_, /class="zoom" id="drill"/);
  assert.doesNotMatch(html_, />ZOOM<\/text>|class="sel"/);
  assert.doesNotMatch(html_, /Against even pace|>Used</);
});

test("arrow keys step through five-minute buckets", async () => {
  const p = await boot({ file: seal(doc()) });
  const press = (key) => p.listeners.keydown({ key, preventDefault() {} });
  press("ArrowRight");
  assert.equal(p.run("state.bucket === state.from"), true);
  press("ArrowRight");
  assert.equal(p.run("state.bucket - state.from"), 300);
  press("Escape");
  assert.equal(p.run("state.bucket"), null);
});

test("a routine's logged cost becomes cloud points spread over the minutes it ran", async () => {
  const p = await boot({ file: seal(doc()) });
  const list = plain(p.run("entries(input)", doc({ rows: [], routines: [[T - H, T - H + 600, "Sample routine", "claude-sonnet-5-5", 5]] })));
  assert.equal(list.length, 2);
  assert.ok(list.every((e) => e.surface === "routine" && e.confidence === "medium" && e.points === 0.25));
});

test("confidence follows the share of assumed weights", async () => {
  const p = await boot({ file: seal(doc()) });
  assert.deepEqual(plain(p.run("[rowConfidence(1, 0.1), rowConfidence(1, 0.5), rowConfidence(1, 0.9), rowConfidence(null, null)]")), ["high", "medium", "low", "low"]);
});

test("a merged card says how much of its estimate rests on assumed weights, and its label follows that", async () => {
  const p = await boot({ file: seal(doc({ rows: [row(T - 2 * H + 300, 3, { assumed: 0.9 }), row(T - 2 * H + 600, 1, { assumed: 0.1 })] })) });
  p.run("state.open = true; state.from = input; render()", T - 2 * H);
  assert.match(p.app(), /70% of this estimate rests on assumed weights/);
  assert.match(p.app(), /class="conf medium" title="Confidence in the percent of week\. 70% of [^"]*">medium confidence</);
  assert.deepEqual(plain(p.run("[assumedText(0), assumedText(0.0006), assumedText(0.749)]")), ["0%", "<1%", "74%"]);
  assert.deepEqual(plain(p.run("[why({ inferred: true }), why({ routine: {}, weighted: true }), why({ weighted: false })]")),
    ["Inferred from the meter, not logged", "Estimated from the routine’s dollar cost", "No weight for this model"]);
});

test("a zoom window never runs past the hour the data runs to", async () => {
  const p = await boot({ file: seal(doc()) });
  const end = Math.ceil((NOW / 1000 - 60) / H) * H;
  for (const move of ["show(input, 24 * HOUR)", "show(input, 3 * HOUR); show(state.from + state.span, state.span)"]) {
    p.run(move, end - H);
    assert.equal(p.run("state.from + state.span"), end, move);
  }
  p.run("state.bucket = state.from + state.span - BUCKET; stepBucket(1)");
  assert.equal(p.run("state.from + state.span - state.bucket"), 300);
});

test("the week starts a week before the meter's reset, and times are US Eastern", async () => {
  const p = await boot({ file: seal(doc()) });
  assert.deepEqual(plain(p.run("weeks(state.doc)")), [{ start: RESET - 7 * 86400, end: RESET }]);
  assert.match(p.els["#range"].textContent, /^Mon, Sep 28 – Mon, Oct 5 · updated 1m ago$/);
});

test("a long file is downloaded from GitHub's raw host only", async () => {
  const files = seal(doc());
  const p = await boot({ truncated: "https://gist.githubusercontent.com/example/raw/", file: files });
  assert.match(p.app(), /Sample work/);
  assert.equal(p.fetched[1], "https://gist.githubusercontent.com/example/raw/timeline.json");
  const q = await boot({ truncated: "https://example.com/", file: files });
  assert.match(q.app(), /no usable download link/);
  assert.equal(q.fetched.length, 1);
});

test("daily files are joined, with a session kept as one across days", async () => {
  const one = doc(), two = doc({ meter: [], rows: [row(T - H + 300, 1)] });
  one.sessions[0].key = two.sessions[0].key = "k1";
  two.sessions[0].title = "Sample work, renamed";
  two.models = ["claude-sonnet-5-5"];
  const p = await boot({ file: seal(one, KEY, [one, two]) });
  assert.deepEqual(plain(p.run("[state.doc.sessions.length, state.doc.rows.length, state.doc.models, state.doc.rows.map((r) => r[3])]")),
    [1, 2, ["claude-opus-5-5", "claude-sonnet-5-5"], [0, 1]]);
  assert.match(p.app(), /Sample work, renamed/);
  const gone = seal(one, KEY, [one, two]);
  delete gone["timeline-2026-10-02.json"];
  assert.match((await boot({ file: gone })).app(), /timeline-2026-10-02\.json is missing/);
});

test("a cloud session split across daily files is counted once, and the backfill says what is left", async () => {
  const one = doc({ cloud: [["remote_projects", [T - 2 * H + 300], [], "c1"]] }), two = doc({ meter: [], rows: [], cloud: [["remote_projects", [T - H], [], "c1"]] });
  const p = await boot({ file: seal(doc({ complete: false }), KEY, [one, two]) });
  assert.equal(p.run("state.doc.cloud.length"), 1);
  assert.match(p.app(), /Still reading older logs/);
});

test("#demo draws sample data without fetching", async () => {
  const p = await boot({ hash: "#demo" });
  assert.match(p.app(), /Sample:/);
  assert.equal(p.fetched.length, 0);
});

test("a timeline split and encrypted by the PowerShell collector opens in the page", async (t) => {
  const psm1 = fileURLToPath(new URL("../collector/Timeline.psm1", import.meta.url));
  const script = `Import-Module $env:T_MODULE -Force
    $d = $env:T_JSON | ConvertFrom-Json -AsHashtable -Depth 12
    $parts = Split-TimelineDocument $d
    $files = @{ 'timeline.json' = Protect-TimelineJson -Json (@{ schema = 1; generated_at = '2026-10-04T11:59:00Z'; complete = $true; roots = @(); days = @($parts.Keys) } | ConvertTo-Json -Depth 4 -Compress) -Key $env:T_KEY }
    foreach ($n in $parts.Keys) { $files[$n] = Protect-TimelineJson -Json ($parts[$n] | ConvertTo-Json -Depth 12 -Compress) -Key $env:T_KEY }
    $files | ConvertTo-Json -Compress`;
  const d = doc({ cloud: [["remote_projects", [T - 26 * H, T - H], []]] });
  const r = spawnSync("pwsh", ["-NoProfile", "-Command", script], { encoding: "utf8", env: { ...process.env, T_MODULE: psm1, T_KEY: KEY, T_JSON: JSON.stringify(d) } });
  if (r.error?.code === "ENOENT") return t.skip("pwsh is not on PATH");
  assert.equal(r.status, 0, r.stderr);
  const files = JSON.parse(r.stdout);
  assert.ok(Object.keys(files).length >= 3, "an index and one file for each of two days");
  const p = await boot({ file: files });
  assert.match(p.app(), /Sample work/);
});

// A row with the two context sizes the collector adds last: the largest prompt in the bucket and the last one.
const ctxRow = (t, ctx, last, extra = {}) => [...row(t, 1, extra), [], "", "", ctx, last];
const zoomOf = async (d) => {
  const p = await boot({ file: seal(d) });
  p.run("state.span = 3 * HOUR; state.bucket = null; state.from = input; render()", Math.floor((T - 3 * H) / 300) * 300);
  return { p, zoom: p.app().slice(p.app().indexOf('id="drill"')) };
};

test("a session's lane draws its fullness, and the lists flag work past 80% of a 1M window", async () => {
  const t = Math.floor((T - 2 * H) / 300) * 300;
  const { zoom } = await zoomOf(doc({ rows: [ctxRow(t, 450000, 450000), ctxRow(t + 300, 850000, 825000), ctxRow(t + 600, 875000, 850000)] }));
  assert.match(zoom, /<svg class="fill"/);
  assert.match(zoom, /Context fullness/);
  assert.doesNotMatch(zoom.slice(zoom.indexOf("Context fullness"), zoom.indexOf("<h2>Work")), /inferred|infers/);
  assert.match(zoom, /1M, or 200k for claude-haiku-4-5/);
  assert.match(zoom, /class="ctxrow hot"/);
  assert.match(zoom, /near full · of 1M/);
  assert.match(zoom, /Fullest at the end of this window/);
  assert.match(zoom, /Peak in this window/);
  assert.match(zoom, /<span class="num">85%<\/span>/);
  assert.match(zoom, /<span class="num">88%<\/span>/);
  assert.doesNotMatch(zoom, /compacted/);
});

test("a lane's context chart explains itself: a key, a scale from 0 to the window, gridlines and a reading", async () => {
  const t = Math.floor((T - 2 * H) / 300) * 300;
  const { p, zoom } = await zoomOf(doc({ rows: [ctxRow(t, 450000, 450000), ctxRow(t + 300, 850000, 825000), ctxRow(t + 600, 875000, 850000)] }));
  assert.match(zoom, /<p class="key">.*use per five minutes.*context fullness.*80% full/);
  assert.match(zoom, /<span class="scale" data-top="1M" aria-hidden="true"><b>1M<\/b><b>0<\/b><\/span>/);
  const chart = zoom.match(/<svg class="fill"[\s\S]*?<\/svg>/)[0];
  // Full and half across, a floor at empty, the shaded area, and one upright line per clock tick of the bar chart.
  assert.equal(chart.match(/class="grid"/g).length, 2 + zoom.match(/text-anchor="middle"/g).length);
  assert.match(chart, /y1="22" y2="22" class="floor"/);
  assert.match(chart, /<path d="M[^"]+ 22L[^"]+ 22Z" class="area"\/>/);
  assert.match(zoom, /title="Context 85% of 1M at [\d:]+ [AP]M, peak 88%"/);
  // The reading nearest a moment, and none where the lane was quiet.
  assert.deepEqual(plain(p.run("const f = [...state.ctx.values()][0]; [ctxAt(f, input + 400).last, ctxAt(f, input + 760).last, ctxAt(f, input + 2 * HOUR)]", t)), [0.825, 0.85, null]);
  // The details of a picked lane say where its context stands.
  p.run("state.lane = [...state.ctx.keys()][0]; render()");
  assert.match(p.app(), /class="sheet"[\s\S]*Context 85% of 1M at [\d:]+ [AP]M · peak 88%<\/p>/);
});

test("a drop by half is called a compaction, and a call past 200k is not a full window", async () => {
  const t = Math.floor((T - 2 * H) / 300) * 300;
  const { zoom } = await zoomOf(doc({ rows: [ctxRow(t, 400000, 400000), ctxRow(t + 300, 600000, 600000), ctxRow(t + 600, 800000, 30000)] }));
  assert.match(zoom, /of 1M · compacted 1×/);
  assert.match(zoom, /<span class="num">80%<\/span>/);
  assert.match(zoom, /<span class="num">3\.0%<\/span>/);
  const small = await zoomOf(doc({ rows: [ctxRow(t, 250000, 250000)] }));
  assert.match(small.zoom, /<span class="num">25%<\/span>/);
  assert.doesNotMatch(small.zoom, /of 200k/);
});

test("claude-haiku-4-5 has a 200k window, whatever its dated name, and every other model 1M", async () => {
  const t = Math.floor((T - 2 * H) / 300) * 300;
  const { zoom } = await zoomOf(doc({ models: ["claude-haiku-4-5-20251001"], rows: [ctxRow(t, 100000, 100000)] }));
  assert.match(zoom, /<span class="num">50%<\/span>/);
  assert.match(zoom, /of 200k/);
  const { p } = await zoomOf(doc({ models: ["claude-haiku-5-5"], rows: [ctxRow(t, 100000, 100000)] }));
  assert.deepEqual(plain(p.run("[windowFor({ model: 'claude-haiku-4-5' }), windowFor({ model: 'claude-haiku-5-5' }), windowFor({ model: 'claude-opus-4-8' }), windowFor({ model: 'claude-haiku-4-5-20251001' }, { 'claude-haiku-4-5': 300000 })]")), [200000, 1000000, 1000000, 300000]);
});

test("a model named in contextWindows takes that size, the longest name prefix first", async () => {
  const t = Math.floor((T - 2 * H) / 300) * 300;
  const rows = [ctxRow(t, 100000, 100000)];
  const named = await zoomOf(doc({ rows, context_windows: { "claude-opus": 500000, "claude-opus-5": 250000 } }));
  assert.match(named.zoom, /<span class="num">40%<\/span>/);
  assert.match(named.zoom, /of 250k/);
  const exact = await zoomOf(doc({ rows, context_windows: { "claude-opus-5-5": 400000, "claude-opus-5": 250000 } }));
  assert.match(exact.zoom, /<span class="num">25%<\/span>/);
  assert.match(exact.zoom, /of 400k/);
});

test("a timeline from before context sizes were collected draws no fullness, and bad sizes are refused", async () => {
  const { zoom } = await zoomOf(doc());
  assert.doesNotMatch(zoom, /Context fullness|class="fill"|class="key"|class="scale"/);
  for (const bad of [{ rows: [[...ctxRow(T - 7200, 1, 1).slice(0, 17), "big", 1]] }, { context_windows: { "claude-opus-5-5": "big" } }, { context_windows: [1] }]) {
    const p = await boot({ file: seal(doc(bad)) });
    assert.match(p.app(), /malformed/);
  }
});

test("each day's context windows are joined into one table", async () => {
  const t = Math.floor((T - 2 * H) / 300) * 300;
  const a = doc({ rows: [ctxRow(t, 100000, 100000)], context_windows: { "claude-opus-5-5": 400000 } });
  const b = doc({ rows: [ctxRow(t + 86400, 100000, 100000)] });
  const p = await boot({ file: seal(a, KEY, [a, b]) });
  assert.deepEqual(plain(p.run("state.doc.context_windows")), { "claude-opus-5-5": 400000 });
});

test("prompt size is a slice: bands of 100k in size order, a filter, the two-way table and the model's layers", async () => {
  const t = Math.floor((T - 2 * H) / 300) * 300;
  const rows = [ctxRow(t, 250000, 250000), ctxRow(t + 300, 40000, 40000), ctxRow(t + 600, 130000, 99000), ctxRow(t + 900, 999000, 999000), row(t - 300, 1)];
  const p = await boot({ file: seal(doc({ rows })) });
  click(p, { dim: "band" });
  assert.deepEqual(plain(p.run("state.groups.filter((g) => !g.hatch).map((g) => g.label)")), ["0-99k", "100-199k", "200-299k", "900-999k", "Not recorded"]);
  assert.equal(p.run("state.groups[0].color"), "var(--c0)");
  assert.equal(p.run("state.groups[4].color"), "var(--other)");
  assert.deepEqual(plain(p.run("[250000, 99999, 100000, 0].map((c) => keyOf({ ctx: c, session: {} }, 'band'))")), ["200-299k", "0-99k", "100-199k", "Not recorded"]);
  click(p, { only: "200-299k" });
  assert.deepEqual(plain(p.run("state.filters")), { band: "200-299k" });
  assert.deepEqual(plain(p.run("[...new Set(shownOnly(meterParts(state.model)).map((e) => e.ctx))]")), [250000]);
  click(p, { drop: "" });
  p.listeners.change({ target: { dataset: { cross: "" }, value: "model" } });
  assert.match(p.app(), /data-cell="200-299k" data-col="opus-5-5"/);
  pick(p, { depth: "" }, "effort");
  assert.deepEqual(plain(p.run("state.cube.rows.map((r) => r.label)")).sort(), ["0-99k", "100-199k", "200-299k", "900-999k", "Not recorded"]);
});

test("the week opens sliced by parent surface, subagents counted with their session", async () => {
  const p = await boot({ file: seal(doc()) });
  assert.equal(p.run("state.dim"), "parent");
  assert.match(p.app(), /<button data-dim="parent" aria-pressed="true">Parent surface<\/button>/);
  assert.match(p.app(), /<button data-dim="surface" aria-pressed="false">Surface<\/button>/);
});

test("a span that crosses midnight says the day at both ends", async () => {
  const p = await boot({ file: { "timeline.json": sealOne(doc(), KEY) } });
  const range = (from, to) => p.run("fRange(input.from, input.to)", { from: Date.parse(from) / 1000, to: Date.parse(to) / 1000 });
  assert.match(range("2026-10-03T18:00:00Z", "2026-10-04T18:00:00Z"), /^Sat, Oct 3, 2:00\sPM to Sun, Oct 4, 2:00\sPM$/);
  assert.match(range("2026-10-04T14:00:00Z", "2026-10-04T17:00:00Z"), /^10:00\sAM to 1:00\sPM$/);
});

test("a stack's blocks add up to its total on the model's scale, however many tiny parts it has", async () => {
  const p = await boot({ file: seal(mixed()) });
  const place = (values) => plain(p.run("stackBlocks(input, 50, 4.6)", values));
  const top = (blocks) => blocks.at(-1)[0] + blocks.at(-1)[1];
  const values = [22, 15, 3.75, 0.2, 0.01, 0.01, 0.01, 0.02], blocks = place(values);
  assert.ok(Math.abs(top(blocks) - (41 / 50) * 4.6) < 1e-9);
  blocks.forEach(([, h], i) => assert.ok(Math.abs(h - (values[i] / 50) * 4.6) < 1e-9));
  // Only a whole stack too low to see is raised, and its parts keep their shares.
  const low = place([0.003, 0.001]);
  assert.ok(Math.abs(top(low) - 0.03) < 1e-9 && Math.abs(low[0][1] - 3 * low[1][1]) < 1e-9);
  assert.deepEqual(place([0, 0]), [[0, 0], [0, 0]]);
});

test("cost per call is a slice: dollar bands cheapest first, from the estimate before it is scaled to the meter", async () => {
  const t = Math.floor((T - 2 * H) / 300) * 300;
  // usd_per_point is 10: a row's points over its calls, times 10, is its dollars a call.
  const calls = (at, points, n) => { const r = row(at, points); r[5] = n; return r; };
  const rows = [calls(t, 20, 1), calls(t + 300, 0.3, 100), calls(t + 600, 0.0009, 1), calls(t + 900, 0.5, 5), calls(t + 1200, null, 1)];
  const p = await boot({ file: seal(doc({ rows, routines: [[t, t + 300, "Sample routine", "claude-opus-5-5", 3]] })) });
  click(p, { dim: "cost" });
  assert.deepEqual(plain(p.run("state.groups.filter((g) => !g.hatch).map((g) => [g.label, g.color])")),
    [["Under 1¢", "var(--c0)"], ["1¢ to 5¢", "var(--c1)"], ["$1 to $5", "var(--c4)"], ["$5 or more", "var(--c5)"], ["Not recorded", "var(--other)"]]);
  assert.deepEqual(plain(p.run("[0, 0.0099, 0.01, 0.05, 0.25, 1, 4.99, 5, 1e9, null, undefined].map((c) => keyOf({ cost: c, session: {} }, 'cost'))")),
    ["Under 1¢", "Under 1¢", "1¢ to 5¢", "5¢ to 25¢", "25¢ to $1", "$1 to $5", "$1 to $5", "$5 or more", "$5 or more", "Not recorded", "Not recorded"]);
  // The meter holds 5 points and the rows estimate more, so every figure is scaled down; the bands are not.
  assert.ok(p.run("state.model.scale") < 1);
  assert.deepEqual(plain(p.run("state.all.filter((e) => e.t === input).map((e) => keyOf(e, 'cost'))", t)), ["$5 or more", "Not recorded"]);
  click(p, { only: "$5 or more" });
  assert.deepEqual(plain(p.run("state.filters")), { cost: "$5 or more" });
  assert.deepEqual(plain(p.run("[...new Set(shownOnly(meterParts(state.model)).map((e) => e.cost))]")), [200]);
  click(p, { drop: "" });
  p.listeners.change({ target: { dataset: { cross: "" }, value: "model" } });
  assert.match(p.app(), /data-cell="\$5 or more" data-col="opus-5-5"/);
  assert.match(p.app(), /in dollars at \$10\.00 for 1% of the week/);
});

test("sliced by parent surface, a project's threads (and their subagents) are listed under its coordinator", async () => {
  const d = mixed();
  d.sessions.push({ id: "k", title: "Coord A", surface: "cloud", kind: "Project coordinator", repo: "repos", root: "cloud", prs: [], project: "Project A" });
  d.sessions.push({ id: "u", title: "Duet coord", surface: "duet", kind: "Claude Duet", repo: "repos", root: "cloud", prs: [], project: "Project B" });
  const r = row(T - 2 * H + 300, 0.75); r[1] = 3; d.rows.push(r);
  const r2 = row(T - 2 * H + 300, 0.5); r2[1] = 4; d.rows.push(r2);
  const { zoom } = await zoomOf(d);
  const order = [...zoom.matchAll(/<span class="name">(↳ )?([^<]*)<\/span>/g)].map((m) => (m[1] ? "  " : "") + m[2]);
  const at = order.indexOf("Coord A");
  assert.ok(at >= 0);
  // The coordinator is followed by Project A's thread and that thread's subagent; the laptop thread is not a root.
  assert.deepEqual(order.slice(at, at + 3), ["Coord A", "  Laptop thread", "  Look around"]);
  assert.match(zoom, /class="lane child deep"/);
  // The coordinator (0.75) and its thread (2 + the thread's subagent 0.25) in one number; the thread itself has none.
  assert.match(zoom, /class="lane rolled"[^>]*><span class="name">Coord A<\/span><span class="num">[\d.]+%<\/span><span class="with">with threads [\d.]+%<\/span>/);
  assert.equal((zoom.match(/class="with"/g) || []).length, 1);
  // Project B's thread is not taken by a Duet channel of the same name: it stays a root, in its own group.
  assert.ok(order.indexOf("Cloud thread") < at && order.includes("Duet coord"));
});

test("index.html and week.html carry the same ordering lines", () => {
  const index = fs.readFileSync(new URL("../index.html", import.meta.url), "utf8").replace(/\r\n?/g, "\n");
  const block = (text) => text.slice(text.indexOf("// ---------- the one order"), text.indexOf("// ---------- end of the one order"));
  assert.match(block(html), /function inOrder\([\s\S]*function compareModels\(/);
  assert.equal(block(index), block(html));
});

test("known values come first in their order, then the others by name, then the buckets for no value", async () => {
  const p = await boot({ file: seal(doc()) });
  const run = (code, input) => plain(p.run(code, input));
  assert.deepEqual(run("inOrder(input, ORDERS.effort)", ["None", "zeta", "max", "high", "alpha", "xhigh", "low", "medium"]),
    ["low", "medium", "high", "xhigh", "max", "alpha", "zeta", "None"]);
  assert.deepEqual(run("inOrder(input, ORDERS.model)", ["Unknown", "fable-5-2", "opus-5-5", "mystery", "sonnet-5-5", "opus-4-10", "haiku-5-5", "opus-5", "opus-4-8", "haiku-4-5-20251001", "3-5-sonnet-20241022"]),
    ["haiku-4-5-20251001", "haiku-5-5", "3-5-sonnet-20241022", "sonnet-5-5", "opus-4-8", "opus-4-10", "opus-5", "opus-5-5", "fable-5-2", "mystery", "Unknown"]);
  assert.deepEqual(run("inOrder(input, ORDERS.conf)", ["high", "low", "medium"]), ["low", "medium", "high"]);
  assert.deepEqual(run("inOrder(input, ORDERS.where)", ["Not recorded", "Cloud", "WSL", "Windows"]), ["Windows", "WSL", "Cloud", "Not recorded"]);
  // A key with no group of its own still comes before the buckets for what was not logged.
  assert.deepEqual(run("sortKeys('surface', input)", ["~none", "~cloud", "teams", "cli"]), ["cli", "teams", "~cloud", "~none"]);
});

test("the legend, totals, two-way table, model and top work all list a dimension's values in one order", async () => {
  const t = Math.floor((T - 2 * H) / 300) * 300;
  // Use runs against the order: the top of each scale used most.
  const models = ["claude-fable-5-2", "claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5"], efforts = ["max", "high", "low", "medium"];
  const rows = models.map((_, i) => { const r = row(t + 300 * i, 2 - 0.4 * i); r[3] = i; r[4] = i; return r; });
  const p = await boot({ file: seal(doc({ rows, models, efforts, meter: [[T - 3 * H, 0, 0, RESET], [T - H, 15, 1, RESET]] })) });
  click(p, { dim: "model" });
  p.listeners.change({ target: { dataset: { cross: "" }, value: "effort" } });
  const wantModels = ["haiku-5-5", "sonnet-5-5", "opus-5-5", "fable-5-2"], wantEfforts = ["low", "medium", "high", "max"];
  const all = (re) => [...p.app().matchAll(re)].map((m) => m[1]).filter((k) => !k.startsWith("~"));
  const legend = p.app().match(/<div class="legend" role="group" aria-label="Show only">([\s\S]*?)<\/div>/)[1];
  assert.deepEqual([...legend.matchAll(/data-only="([^"]*)"/g)].map((m) => m[1]).filter((k) => !k.startsWith("~")), wantModels);
  assert.deepEqual(all(/<button data-only="([^"]*)" aria-pressed="false"><span class="what">/g).slice(0, 4), wantModels);
  const crossedKeys = plain(p.run("(({ down, across }) => ({ down, across }))(crossed(meterParts(state.model), 'model', 'effort'))"));
  assert.deepEqual(crossedKeys.down.filter((k) => !k.startsWith("~")), wantModels);
  assert.deepEqual(crossedKeys.across.filter((k) => !k.startsWith("~")), wantEfforts);
  assert.deepEqual(crossedKeys.down, plain(p.run("sortKeys('model', input)", crossedKeys.down)));
  // The largest are the ones kept, and they still read in order.
  assert.deepEqual(plain(p.run("crossed(meterParts(state.model).filter((e) => !e.inferred), 'model', 'effort', 2, 2).down")), ["opus-5-5", "fable-5-2"]);
  pick(p, { depth: "" }, "conf");
  assert.deepEqual(plain(p.run("state.cube.rows.map((r) => r.key).filter((k) => !k.startsWith('~'))")), wantModels);
  assert.deepEqual(plain(p.run("state.cube.cols.map((r) => r.key).filter((k) => !k.startsWith('~'))")), wantEfforts);
  const bar = p.app().match(/<button data-top="0">[\s\S]*?<span class="share">([\s\S]*?)<\/span>/)[1];
  const colors = plain(p.run("groups('model', state.all).filter((g) => !g.hatch).map((g) => g.color)"));
  assert.deepEqual([...bar.matchAll(/background:([^"]*)"/g)].map((m) => m[1]), colors);
  // Color still goes by use, not by place: the model used most has the first one.
  assert.deepEqual(colors, ["var(--c3)", "var(--c2)", "var(--c1)", "var(--c0)"]);
});
