import test from "node:test";
import assert from "node:assert/strict";
import vm from "node:vm";
import fs from "node:fs";
import { fileURLToPath } from "node:url";
import crypto from "node:crypto";
import zlib from "node:zlib";
import { spawnSync } from "node:child_process";
import { pwshPath } from "./pwsh.mjs";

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
  // The first draw is the first time the page puts anything in #app. Reading and decrypting finish off the event loop,
  // so no count of turns covers them: wait for the draw itself. A page that never draws leaves the promise pending,
  // which node:test reports as a failure.
  let drew, appHtml = "";
  const firstDraw = new Promise((r) => (drew = r));
  els["#app"] = Object.defineProperty(el(), "innerHTML", { get: () => appHtml, set(v) { appHtml = v; if (v) drew(); } });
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
  await firstDraw;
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
  // All it keeps is each series' look, by hash: no link, no key and no name.
  assert.deepEqual([...p.store.keys()], ["seriesLooks"], "this page never saves a link");
  assert.ok(![A, KEY, "Sample work", "abc"].some((v) => p.store.get("seriesLooks").includes(v)));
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

test("logged use counts at half while the plan's limits do, and its cost per call does not change", async () => {
  const p = await boot({ file: seal(doc()) });
  const from = Date.parse("2026-12-21T19:00:00Z") / 1000, until = Date.parse("2027-01-04T00:00:00Z") / 1000;
  const list = plain(p.run("entries(input)", doc({ rows: [from - 300, from, until - 300, until].map((t) => row(t, 2)) })));
  assert.deepEqual(list.map((e) => [e.points, e.cost]), [[2, 20], [1, 20], [1, 20], [2, 20]]);
  // Use no log holds stays visible: 4 logged points at the usual rate cover 2 of a rise of 3.
  const reset = from + 6 * 86400, t = from + 86400;
  const s = split(p, doc({ rows: [row(t + 300, 4)], meter: [[t, 10, 1, reset], [t + H, 13, 1, reset]] }));
  assert.equal(total(s.covered).toFixed(9), "2.000000000");
  assert.equal(total(s.extra).toFixed(9), "1.000000000");
});

test("a finished week the limits counted at half reads in percent of a normal week, a running one in percent of its limit", async () => {
  const p = await boot({ file: seal(doc()) });
  const start = Date.parse("2026-12-28T17:00:00Z") / 1000, end = start + 7 * 86400, offer = Date.parse("2027-01-04T00:00:00Z") / 1000;
  const d = doc({ rows: [row(start + H, 40), row(offer + H, 5)], meter: [[start + 60, 0, 0, end], [start + 2 * H, 30, 4, end], [offer + 2 * H, 35, 4, end]] });
  const model = (at) => plain(p.run(`(() => { const d = input, l = entries(d), s = infer(d, l), now = Date.now; Date.now = () => ${at} * 1000; try { return weekModel(d, l.concat(s.extra, s.traced), { start: ${start}, end: ${end} }, s); } finally { Date.now = now; } })()`, d));
  const live = model(end - 60), past = model(end);
  assert.equal(live.normal, undefined);
  assert.equal(live.used, 35);
  assert.equal(past.normal, true);
  // 30 points at half are 60 of a normal week; the 5 after the offer ended stay 5.
  assert.deepEqual(past.meter.map((m) => m[1]), [0, 60, 65]);
  assert.equal(past.used, 65);
  // The parts still add up to the meter, and the live week's to its own.
  assert.equal(total(past.climb).toFixed(6), "65.000000");
  assert.equal(total(past.list).toFixed(6), "65.000000");
  assert.equal(total(live.list).toFixed(6), "35.000000");
  assert.match(p.run(`normalNote({ normal: true })`), /Percent of a normal week/);
  // Use from before the first reading on record is converted with it.
  assert.equal(p.run(`atUsualRate(input).before`, { meter: [[start + H, 20, 0, end]], before: 20, list: [], climb: [] }), 40);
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

test("a trace of a session whose log was known to hold all the service counted for it by then is not called cloud", async () => {
  const p = await boot({ file: seal(doc()) });
  const at = (matched) => split(p, doc({ rows: [], meter: [[T - 3 * H, 10, 1, RESET], [T - H, 15, 1, RESET]], cloud: [["remote_projects", [T - 2 * H], [], "k1", null, matched]] }));
  const kinds = (s) => [...new Set(s.extra.map((e) => e.surface))].sort();
  // Matched up to the trace or after it: the session used nothing the log lacks, so the rise near it has no known source.
  assert.deepEqual(kinds(at(T - 2 * H)), ["unlogged"]);
  assert.deepEqual(kinds(at(T)), ["unlogged"]);
  // Matched only up to before the trace, or never: as before.
  assert.deepEqual(kinds(at(T - 2 * H - 1)), ["guess", "unlogged"]);
  assert.deepEqual(kinds(at(null)), ["guess", "unlogged"]);
  assert.equal(total(at(T).extra).toFixed(9), "5.000000000");
  // Anything but a number there is refused.
  const bad = doc({ cloud: [["remote_projects", [T - 2 * H], [], "k1", null, "soon"]] });
  assert.match((await boot({ file: seal(bad) })).app(), /timeline\.json is malformed: cloud\[0\]/);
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

test("a rise after a long flat stretch is paid from use logged since the previous rise, however old", async () => {
  const p = await boot({ file: seal(doc()) });
  // As on 2026-12-16/17: the meter shows 45 and next moves about 10.5 hours later; the logged use behind the point ran
  // in the first hour of that stretch, further back than the six-hour match reaches.
  const meter = [[T - 12 * H, 44, 1, RESET], [T - 11 * H, 45, 1, RESET], [T - H, 45, 1, RESET], [T - H + 300, 46, 1, RESET]];
  const first = row(T - 11 * H - 600, 1);   // what the rise to 45 was made of
  const s = split(p, doc({ meter, rows: [first, row(T - 11 * H + 300, 1.1), row(T - H, 0.3)] }));
  assert.deepEqual(s.extra.filter((e) => e.t > T - 2 * H), []);
  assert.equal(total(s.covered.filter((e) => e.t > T - 2 * H)).toFixed(9), "1.000000000");
  // Use logged before the previous rise is not reached: what that rise left of it stays unspent.
  const before = split(p, doc({ meter, rows: [row(T - 11 * H - 600, 5)] }));
  assert.equal(total(before.extra.filter((e) => e.t > T - 2 * H)).toFixed(9), "1.000000000");
  // The next rise starts from this one: it does not reach back over it for what was left.
  const twice = split(p, doc({ meter: [...meter, [T + 8 * H, 47, 1, RESET]], rows: [first, row(T - 11 * H + 300, 1.5)] }));
  assert.equal(total(twice.covered).toFixed(9), "2.000000000");
  assert.equal(total(twice.extra).toFixed(9), "1.000000000");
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

test("a partial reset starts from what it left: no new use, and the pace and areas start there", async () => {
  const p = await boot({ file: seal(doc()) });
  const at = T - 10 * H, meter = [[at - H, 97, 40, RESET], [at - 600, 99, 41, RESET], [at, 78, 41, RESET], [at + 8 * H, 82, 41, RESET]];
  const s = split(p, doc({ rows: [], meter }));
  assert.equal(total(s.extra).toFixed(9), "6.000000000");   // 2 before the reset and 4 after it, never the 78
  assert.deepEqual([s.resets, s.partial], [[at], [at]]);
  // Near zero, a new week, or a gap long enough to climb back: a whole reset, as before.
  assert.deepEqual(split(p, doc({ rows: [], meter: [[at - 600, 99, 0, RESET], [at, 3, 0, RESET]] })).partial, []);
  assert.deepEqual(split(p, doc({ rows: [], meter: [[at - 600, 99, 0, RESET], [at, 30, 0, RESET + 7 * 86400]] })).partial, []);
  assert.deepEqual(split(p, doc({ rows: [], meter: [[at - 9 * H, 99, 0, RESET], [at, 30, 0, RESET]] })).partial, []);
  // Four points in the eight hours since, not 82.
  const model = { used: 82, at: at + 8 * H, meter, resets: [at], partial: [at], week: { start: RESET - 7 * 86400, end: at + 16 * H } };
  assert.deepEqual(plain(p.run("projection(input, input.at)", model)), { atReset: 86, full: null });
  // At half rate, 99 is 198 of a normal week and the 78 left is 156 of it; the 4 since are 8.
  const start = Date.parse("2026-12-21T19:00:00Z") / 1000, half = [[start + H, 99, 40, start + 1], [start + 2 * H, 78, 41, start + 1], [start + 3 * H, 82, 41, start + 1]];
  const n = plain(p.run("atUsualRate(input)", { meter: half, partial: [start + 2 * H], resets: [start + 2 * H], before: 0, list: [], climb: [] }));
  assert.deepEqual(n.meter.map((r) => r[1]), [198, 156, 164]);
  const page = await boot({ file: seal(doc({ rows: [], meter })) });
  assert.match(page.app(), /Reset to 78% ·/);
  assert.match(page.app(), /Plain gray after a partial reset/);
});

test("the week's steepest rises are labelled with the work behind them", async () => {
  const meter = [[T - 20 * H, 1, 0, RESET], [T - 19 * H, 9, 0, RESET], [T - 5 * H, 9, 0, RESET], [T - 4 * H, 14, 0, RESET]];
  const p = await boot({ file: seal(doc({ meter, rows: [row(T - 20 * H + 300, 7)] })) });
  const found = plain(p.run("state.rises.map((r) => [r.up, r.what])"));
  assert.deepEqual(found, [[8, "Sample work"], [5, "not logged: source unknown"]]);
  assert.match(p.app(), /\+8% ·/);
});

test("a rise says what it was: the work, several sessions, cloud use with no log, unknown, or filtered out", async () => {
  const p = await boot({ file: seal(doc()) });
  const what = (parts) => p.run("riseWhat(input)", parts);
  const work = (title, points, root = "cloud") => ({ points, src: { session: { title, root, prs: [] } } });
  const none = (surface, points) => ({ points, inferred: true, surface });
  assert.equal(what([work("Big", 3), work("Small", 1)]), "Big");
  assert.equal(what([work("A", 2), work("B", 1.5), work("C", 1.5)]), "3 cloud sessions, most: A");
  assert.equal(what([work("A", 2), work("B", 1.5, "wsl"), work("C", 1.5)]), "3 sessions, most: A");
  assert.equal(what([work("A", 1), none("guess", 3)]), "cloud use with no log (inferred)");
  assert.equal(what([work("A", 1), none("unlogged", 2), none("guess", 1)]), "not logged: source unknown");
  assert.equal(what([]), "not logged: source unknown");
  // A filter that hides the work behind a rise must not turn it into use with no log.
  const meter = [[T - 20 * H, 1, 0, RESET], [T - 19 * H, 9, 0, RESET]];
  const q = await boot({ file: seal(doc({ meter, rows: [row(T - 20 * H + 300, 7)] })) });
  q.run("state.filters = { surface: 'unlogged' }; render()");
  assert.deepEqual(plain(q.run("state.rises.map((r) => r.what)")), ["none of it in this filter"]);
});

test("the projection carries the week's average pace to the reset, or to when it runs out", async () => {
  const p = await boot({ file: seal(doc()) });
  const run = (used, elapsed) => plain(p.run("projection(input, input.at)", { used, at: 1000000 + elapsed, week: { start: 1000000, end: 1000000 + 7 * 86400 } }));
  assert.deepEqual(run(20, 86400), { atReset: 140, full: 1000000 + 5 * 86400 });
  assert.deepEqual(run(10, 86400), { atReset: 70, full: null });
  assert.equal(run(1, 3600), null);
});

test("after a manual reset the projection is paced from the reset, not from Monday", async () => {
  const p = await boot({ file: seal(doc()) });
  const W0 = 1000000, run = (used, at, resets) => plain(p.run("projection(input, input.at)", { used, at, resets, week: { start: W0, end: W0 + 7 * 86400 } }));
  // Reset 3.5 days in; 12 hours later the meter reads 6: that is 12 a day, not 6 over the 4 days since Monday.
  const r = W0 + 3.5 * 86400;
  assert.deepEqual(run(6, r + 43200, [r]), { atReset: 6 + 12 * 3, full: null });
  // Less than six hours since the reset: too early to project.
  assert.equal(run(2, r + 5 * 3600, [r]), null);
  // The meter's own weekly roll-over, at the first reading of the week, is not a manual reset.
  assert.deepEqual(run(20, W0 + 86400, [W0 + 300]), { atReset: 140, full: W0 + 5 * 86400 });
});

test("#demo's usage chart marks a manual reset, restarts the line, and has a key for every line", async () => {
  const p = await boot({ hash: "#demo" });
  const html_ = p.app();
  assert.match(html_, /<h2>Usage <span class="sub">% of week<\/span><\/h2>/);
  assert.doesNotMatch(html_, /The climb/);
  assert.match(html_, /Reset · /);
  const key = html_.match(/<ul class="key"[\s\S]*?<\/ul>/)[0];
  for (const text of ["Account meter", "Even pace", "Meter reset", "Latest reading", "Colored areas"]) assert.ok(key.includes(text), text);
  // The red line is cut at the reset, not drawn down to the new reading with a connector.
  const reds = html_.match(/<path d="([^"]*)" fill="none" stroke="var\(--mark\)" stroke-width="2.6"/)[1];
  assert.ok((reds.match(/M/g) || []).length >= 2);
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

// Two threads, one run on the laptop and one in the cloud, in different projects, plus a scheduled script's run.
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
  assert.deepEqual(by("parent"), { thread: 3.25, "entry:sdk-cli": 0.5 });
  assert.deepEqual(by("surface"), { thread: 3, "entry:sdk-cli": 0.5, subagent: 0.25 });
  assert.deepEqual(by("where"), { WSL: 2.25, Cloud: 1, Windows: 0.5 });
  assert.deepEqual(by("client"), { "iPhone app": 2.25, "No person": 0.5, "Not recorded": 1 });
  assert.deepEqual(by("trigger"), { "A person": 2.25, "A schedule": 0.5, "Not recorded": 1 });
  // The program is named by its own entrypoint label, whatever it ran.
  assert.deepEqual(by("app"), { "sdk-cli": 2.75, "Cloud container": 1 });
  assert.deepEqual(by("project"), { "Project A": 2.25, "Project B": 1, "Repo · gamma": 0.5 });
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
  assert.deepEqual(plain(p.run("[...new Set(state.all.filter((e) => !e.inferred).map((e) => keyOf(e, 'parent')))].sort()")), ["coordinator", "entry:sdk-cli", "thread"]);
});

test("on a narrow screen each numbered rise on the chart is described under it", async () => {
  const meter = [[T - 20 * H, 1, 0, RESET], [T - 19 * H, 9, 0, RESET], [T - 5 * H, 9, 0, RESET], [T - 4 * H, 14, 0, RESET]];
  const p = await boot({ file: seal(doc({ meter, rows: [row(T - 20 * H + 300, 7)] })) });
  p.els["#app"].clientWidth = 416;
  p.run("render()");
  const list = p.app().slice(p.app().indexOf('class="bars risers"'));
  assert.match(list, /data-rise="0"[\s\S]*Sample work[\s\S]*\+8%/);
  assert.match(list, /data-rise="1"[\s\S]*not logged: source unknown[\s\S]*\+5%/);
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
  assert.deepEqual(cb.rows.map((r) => r.label), ["Project A", "Project B", "Repo · gamma", "Chats or other apps, inferred"]);
  assert.deepEqual(cb.layers.map((l) => l.label), ["Project threads", "Subagents", "sdk-cli", "Chats or other apps, inferred"]);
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
  // A slice cannot be crossed with itself: slicing by the third one brings it to the front, and the others follow.
  click(p, { drop: "" });
  click(p, { dim: "surface" });
  assert.deepEqual(plain(p.run("state.order")), ["surface", "project", "where"]);
  // An unknown slice is refused.
  pick(p, { depth: "" }, "constructor");
  assert.deepEqual(plain(p.run("state.order")), ["surface", "project", "where"]);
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
  assert.deepEqual(plain(p.run("[...new Set(state.all.filter((e) => !e.inferred).map((e) => keyOf(e, 'project')))].sort()")), ["Claude Duet", "Duet · meta", "Repo · gamma"]);
  assert.ok(plain(p.run("[...new Set(state.all.filter((e) => !e.inferred).map((e) => keyOf(e, 'parent')))]")).includes("duet"));
});


// Sessions for filing under projects: [id, project, repo, extra]. Every row is one point.
const filing = (list) => {
  const sessions = list.map(([id, project, repo, extra = {}]) => ({ id, title: id, surface: "cli", root: "wsl", remote: false, prs: [], project, repo, ...extra }));
  return doc({ sessions, rows: sessions.map((_, i) => { const r = row(T - 2 * H + 300, 1); r[1] = i; return r; }), meter: [[T - 2 * H, 10, 1, RESET], [T - H, 10 + sessions.length, 1, RESET]] });
};
const filedAs = (p) => plain(p.run("Object.fromEntries(state.all.filter((e) => !e.inferred).map((e) => [e.session.id, keyOf(e, 'project')]))"));

test("a session with no project is filed by Duet, then its routine, then its repository", async () => {
  const d = filing([
    ["a1", "Alpha", "tools", { routine: "nightly" }], ["a2", "Alpha", "tools", { routine: "nightly" }],
    ["b1", "Beta", "lab"], ["b2", "Beta", "lab"], ["n1", "Gamma", "elsewhere"],
    ["duet", null, "tools", { surface: "duet", kind: "Claude Duet", root: "cloud" }],
    ["byRoutine", null, "never-seen", { routine: "nightly" }],
    ["byRepo", null, "lab"],
    ["byName", null, "gamma"],
    ["byPrs", null, "repos", { prs: ["example/lab#1", "example/lab#2"] }],
    ["unknown", null, "never-seen"],
    ["noRepo", null, "repos"],
  ]);
  const p = await boot({ file: seal(d) });
  const got = filedAs(p);
  assert.deepEqual([got.duet, got.byRoutine, got.byRepo, got.byName, got.byPrs, got.unknown, got.noRepo], ["Claude Duet", "Alpha", "Beta", "Gamma", "Beta", "Repo · never-seen", "No project"]);
  assert.equal(got.a1, "Alpha");
  // The log's own answer is kept: the document is untouched, and the card says the project was filled in.
  assert.equal(p.run("state.doc.sessions.find((s) => s.id === 'byRepo').project"), null);
  assert.match(p.run("card(state.all.find((e) => e.session?.id === 'byRepo'))"), /Project “Beta”, filled in by its repository: its log names no project/);
  assert.doesNotMatch(p.run("card(state.all.find((e) => e.session?.id === 'b1'))"), /filled in/);
});

test("a repository or routine that does not clearly belong to one project files nothing", async () => {
  const d = filing([
    ["a1", "Alpha", "shared"], ["a2", "Alpha", "shared"], ["b1", "Beta", "shared"],
    ["once", "Alpha", "thin"],
    ["c1", "Gamma", "other"], ["c2", "Gamma", "other"], ["d1", "Delta", "mine"], ["d2", "Delta", "mine"],
    // A Duet channel is not evidence about a repository, and a filing is not evidence for the next one.
    ["chan1", "Epsilon", "duo", { surface: "duet", kind: "Claude Duet", root: "cloud" }], ["chan2", "Epsilon", "duo", { surface: "duet", kind: "Claude Duet", root: "cloud" }],
    ["split", null, "shared"], ["single", null, "thin"], ["fromChannel", null, "duo"],
    ["crossing", null, "mine", { prs: ["example/mine#1", "example/mine#2", "example/other#3"] }],
    ["filed", null, "mine", { routine: "weekly" }], ["filed2", null, "mine", { routine: "weekly" }],
    ["chained", null, "never-seen", { routine: "weekly" }],
  ]);
  const p = await boot({ file: seal(d) });
  const got = filedAs(p);
  // Unfiled work stands under its routine's name, else its repository's: never under a project it did not clearly belong to.
  assert.deepEqual([got.split, got.single, got.fromChannel, got.crossing, got.chained], ["Repo · shared", "Repo · thin", "Repo · duo", "Repo · mine", "Routine · weekly"]);
  assert.match(p.run("card(state.all.find((e) => e.session?.id === 'split'))"), /No project on record: shown under its repository/);
  assert.equal(got.filed, "Delta");
});

test("a routine and a repository that disagree file nothing, and a project's name does not outweigh its repository's sessions", async () => {
  const d = filing([
    ["a1", "Alpha", "tools", { routine: "nightly" }], ["a2", "Alpha", "tools", { routine: "nightly" }],
    ["b1", "Beta", "lab"], ["b2", "Beta", "lab"], ["o1", "Other", "gamma"], ["o2", "Other", "gamma"], ["g1", "Gamma", "gamma"],
    ["disagree", null, "lab", { routine: "nightly" }], ["outweighed", null, "gamma"],
  ]);
  const p = await boot({ file: seal(d) });
  const got = filedAs(p);
  assert.deepEqual([got.disagree, got.outweighed], ["Routine · nightly", "Repo · gamma"]);
  p.run('setOrder(["project"]); render()');
  assert.match(p.app(), /Project filled in <b>≈/);
});

test("either Duet mark files as Duet's, a routine's filing heeds the pull requests, and a tie goes to the project of the repository's name", async () => {
  const d = filing([
    ["a1", "Alpha", "tools", { routine: "nightly" }], ["a2", "Alpha", "tools", { routine: "nightly" }],
    ["b1", "Beta", "lab"], ["b2", "Beta", "lab"], ["g1", "Gamma", "gamma"], ["o1", "Other", "gamma"],
    ["oldDuet", null, "tools", { surface: "cloud", kind: "Claude Duet", root: "cloud" }],
    ["routinePrs", null, "repos", { routine: "nightly", prs: ["example/never-seen#1", "example/never-seen#2", "example/lab#3"] }],
    ["tie", null, "gamma"],
  ]);
  const p = await boot({ file: seal(d) });
  const got = filedAs(p);
  assert.deepEqual([got.oldDuet, got.routinePrs, got.tie], ["Claude Duet", "Routine · nightly", "Gamma"]);
});

test("a routine known only from the fire ledger is filed with its other runs, and use with no log is not filed", async () => {
  const d = filing([["a1", "Alpha", "tools", { routine: "nightly" }], ["a2", "Alpha", "tools", { routine: "nightly" }]]);
  d.routines = [[T - 2 * H, T - 2 * H + 300, "nightly", "claude-opus-5-5", 5]];
  d.meter = [[T - 2 * H, 10, 1, RESET], [T - H, 30, 1, RESET]];
  const p = await boot({ file: seal(d) });
  assert.equal(p.run("keyOf(state.all.find((e) => e.routine), 'project')"), "Alpha");
  assert.match(p.run("card(state.all.find((e) => e.routine))"), /filled in by its routine: no session log names one/);
  assert.deepEqual(plain(p.run("[...new Set(state.all.filter((e) => e.inferred).map((e) => keyOf(e, 'project')))]")), ["~none"]);
});

test("inferred cloud use is placed by timing only when every trace around it points at one project", async () => {
  const d = filing([["a1", "Alpha", "tools"], ["a2", "Alpha", "tools"], ["b1", "Beta", "lab"], ["b2", "Beta", "lab"]]);
  d.sessions[0].key = "KA";
  d.sessions[2].key = "KB";
  d.meter = [[T - 2 * H, 10, 1, RESET], [T - H, 40, 1, RESET]];
  const trace = (key, ...repos) => ["remote", [T - 2 * H + 900], [], key, repos];
  const timed = async (...cloud) => {
    const p = await boot({ file: seal({ ...d, cloud }) });
    return [plain(p.run("[...new Set(state.all.filter((e) => e.surface === 'guess').map((e) => keyOf(e, 'project')))]")), p];
  };
  const [one, p] = await timed(trace("KA"), trace(null, "tools"));
  // Five-minute stretches with a trace nearby are the cloud's; each is placed from the traces near it.
  assert.deepEqual(one, ["Alpha"]);
  assert.equal(p.run("keyOf(state.all.find((e) => e.surface === 'guess'), 'surface')"), "~cloud");
  assert.match(p.run("card(state.all.find((e) => e.timed))"), /placed by timing/);
  p.run('setOrder(["project"]); render()');
  assert.match(p.app(), /Placed by timing <b>≈/);
  assert.deepEqual((await timed(trace("KA"), trace("KB")))[0], ["~cloud"]);
  assert.deepEqual((await timed(trace("KA"), trace(null, "never-seen")))[0], ["~cloud"]);
  assert.deepEqual((await timed(trace("KA"), trace(null)))[0], ["~cloud"]);
  // A trace from before its session's log was seen to hold everything made nothing the cloud's, so it neither places
  // nor stops a placement.
  assert.deepEqual((await timed(trace("KA"), [...trace("KB"), T - 2 * H + 900]))[0], ["Alpha"]);
});

test("tapping a week chart reads out the hour and leaves the zoom where it is", async () => {
  const p = await boot({ file: seal(doc()) });
  const from = p.run("state.from");
  const out = { textContent: "" };
  const svg = { dataset: {}, matches: (q) => q === "svg.pick", getBoundingClientRect: () => ({ left: 0, width: 900 }), parentElement: { querySelector: () => out } };
  p.listeners.click({ clientX: 800, target: { closest: () => svg } });
  assert.equal(p.run("state.from"), from);
  assert.match(out.textContent, /meter/);
  // The page listens for a press only to pick up a chip of the order row: a press on a chart is not one.
  p.listeners.pointerdown({ pointerId: 1, pointerType: "touch", clientX: 800, clientY: 10, target: { closest: (q) => (q === "[data-grip]" ? null : svg) } });
  assert.equal(p.run("hold"), null);
  assert.equal(p.run("state.from"), from);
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

test("rate comes before usage, the zoom is its own marked section, and the old figures are gone", async () => {
  const p = await boot({ file: seal(doc()) });
  const html_ = p.app();
  assert.ok(html_.indexOf(">Rate ") < html_.indexOf(">Usage "));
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
  const one = doc({ cloud: [["remote_projects", [T - 2 * H + 300], [], "c1", null, T - 2 * H + 300]] }), two = doc({ meter: [], rows: [], cloud: [["remote_projects", [T - H], [], "c1", null, T - H]] });
  const p = await boot({ file: seal(doc({ complete: false }), KEY, [one, two]) });
  assert.equal(p.run("state.doc.cloud.length"), 1);
  // The time up to which its log was known to hold everything is the later of the days' own.
  assert.equal(p.run("state.doc.cloud[0][5]"), T - H);
  assert.match(p.app(), /^<p class="warn behind" role="status">▲ Still processing: some session logs are not read yet\. Numbers such as “Cloud, inferred” may shift until they are\.<\/p>/);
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
  const r = spawnSync(pwshPath(), ["-NoProfile", "-Command", script], { encoding: "utf8", env: { ...process.env, T_MODULE: psm1, T_KEY: KEY, T_JSON: JSON.stringify(d) } });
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
  assert.deepEqual(all(/<button data-only="([^"]*)" aria-pressed="false"><span class="what">/g).slice(0, 4), [...wantModels].reverse());
  const crossedKeys = plain(p.run("(({ down, across }) => ({ down, across }))(crossed(meterParts(state.model), 'model', 'effort'))"));
  assert.deepEqual(crossedKeys.down.filter((k) => !k.startsWith("~")), wantModels);
  assert.deepEqual(crossedKeys.across.filter((k) => !k.startsWith("~")), wantEfforts);
  assert.deepEqual(crossedKeys.down, plain(p.run("sortKeys('model', input)", crossedKeys.down)));
  // The largest are the ones kept, and they still read in order.
  assert.deepEqual(plain(p.run("crossed(meterParts(state.model).filter((e) => !e.inferred), 'model', 'effort', 2, 2).down")), ["opus-5-5", "fable-5-2"]);
  pick(p, { depth: "" }, "conf");
  assert.deepEqual(plain(p.run("state.cube.rows.map((r) => r.key).filter((k) => !k.startsWith('~'))")), wantModels);
  assert.deepEqual(plain(p.run("state.cube.cols.map((r) => r.key).filter((k) => !k.startsWith('~'))")), wantEfforts);
  const colors = plain(p.run("groups('model', state.all).filter((g) => !g.hatch).map((g) => g.color)"));
  assert.equal(new Set(colors).size, 4, "every model has a color of its own");
});

// ---------- the order, its row and the nested totals ----------

const order = (p) => plain(p.run("state.order"));
const levels = (p) => plain(p.run("[state.dim, state.cross, state.depth]"));
const orderRow = (p) => p.app().match(/<div class="order[^"]*" role="group" aria-label="Order">[\s\S]*?<span class="slot" hidden><\/span><\/div>/)[0];

test("the page is read by one order: it opens as parent surface then where it ran, and a tap on the strip sets level 1", async () => {
  const p = await boot({ file: seal(mixed()) });
  assert.deepEqual(order(p), ["parent", "where"]);
  assert.deepEqual(levels(p), ["parent", "where", null]);
  // A category outside the order takes level 1's place, and the deeper levels stay.
  click(p, { dim: "project" });
  assert.deepEqual(order(p), ["project", "where"]);
  // One already in the order comes to the front.
  pick(p, { depth: "" }, "model");
  click(p, { dim: "model" });
  assert.deepEqual(order(p), ["model", "project", "where"]);
  assert.deepEqual(levels(p), ["model", "project", "where"]);
  // On the strip, level 1 is the pressed chip and the deeper levels wear their numbers.
  assert.match(p.app(), /<button data-dim="model" aria-pressed="true">Model<\/button>/);
  assert.match(p.app(), /<button data-dim="project" aria-pressed="false" class="in" aria-label="Project, level 2 of the order"><span class="ord" aria-hidden="true">2<\/span>Project<\/button>/);
  assert.match(p.app(), /<span class="ord" aria-hidden="true">3<\/span>Ran on<\/button>/);
  assert.match(p.app(), /<button data-dim="repo" aria-pressed="false">Repo<\/button>/);
  // The order is kept on the device, and nothing else is.
  assert.deepEqual([...p.store].filter(([k]) => k !== "seriesLooks"), [["sliceOrder", '["model","project","where"]']]);
  // A category the page does not have is refused.
  click(p, { dim: "constructor" });
  assert.deepEqual(order(p), ["model", "project", "where"]);
});

test("each change to the order gives the next one: to the front, add, remove, move, set a level, trim", async () => {
  const p = await boot({ file: seal(doc()) });
  const run = (code, input) => plain(p.run(code, input));
  const o = ["model", "effort", "project"];
  assert.deepEqual(run("ORDER.front(input, 'project')", o), ["project", "model", "effort"]);
  assert.deepEqual(run("ORDER.front(input, 'repo')", o), ["repo", "effort", "project"]);
  assert.deepEqual(run("ORDER.add(input, 'repo')", o), ["model", "effort", "project", "repo"]);
  assert.deepEqual(run("ORDER.add(input, 'effort')", o), o);
  assert.deepEqual(run("ORDER.remove(input, 'effort')", o), ["model", "project"]);
  assert.deepEqual(run("ORDER.remove(input, 'model')", ["model"]), ["model"], "the last level stays");
  assert.deepEqual(run("ORDER.move(input, 'project', 0)", o), ["project", "model", "effort"]);
  assert.deepEqual(run("ORDER.move(input, 'model', 1)", o), ["effort", "model", "project"]);
  assert.deepEqual(run("ORDER.move(input, 'model', 99)", o), ["effort", "project", "model"]);
  assert.deepEqual(run("ORDER.move(input, 'model', -1)", o), o);
  assert.deepEqual(run("ORDER.move(input, 'repo', 0)", o), o);
  // Setting a level: a category from elsewhere in the order moves there, a new one takes the level's place or is added.
  assert.deepEqual(run("ORDER.put(input, 1, 'project')", o), ["model", "project", "effort"]);
  assert.deepEqual(run("ORDER.put(input, 1, 'repo')", o), ["model", "repo", "project"]);
  assert.deepEqual(run("ORDER.put(input, 2, 'repo')", ["model", "effort"]), ["model", "effort", "repo"]);
  assert.deepEqual(run("ORDER.put(input, 1, 'repo')", ["model"]), ["model", "repo"]);
  assert.deepEqual(run("ORDER.trim(input, 2)", o), ["model", "effort"]);
  assert.deepEqual(run("ORDER.trim(input, 0)", o), ["model"]);
  // No change touches the order it was given.
  assert.deepEqual(o, ["model", "effort", "project"]);
  // Only a list of different known categories, at least one, becomes the page's order.
  assert.equal(p.run("setOrder(input)", ["model", "model"]), false);
  assert.equal(p.run("setOrder(input)", []), false);
  assert.equal(p.run("setOrder(input)", ["model", "nope"]), false);
  assert.deepEqual(order(p), ["parent", "where"]);
});

test("the order row adds a level with +, removes one with ✕, and says the new order", async () => {
  const p = await boot({ file: seal(mixed()) });
  // A chip per level, the first one filled, each with a grip and a ✕, then the categories still to add.
  assert.match(orderRow(p), /<span class="lvl first"><button class="grip" data-grip="parent" aria-label="Parent surface, level 1 of 2\. Left and Right arrows move it\.">/);
  assert.match(orderRow(p), /<span class="lvl"><button class="grip" data-grip="where"/);
  assert.equal((orderRow(p).match(/class="then"/g) || []).length, 1);
  const offered = () => [...orderRow(p).match(/<select data-add[\s\S]*?<\/select>/)[0].matchAll(/<option value="([^"]+)"/g)].map((m) => m[1]);
  assert.equal(offered().length, 20);
  assert.ok(!offered().includes("parent") && !offered().includes("where") && offered().includes("eval"));
  pick(p, { add: "" }, "project");
  assert.deepEqual(order(p), ["parent", "where", "project"]);
  assert.equal(p.els["#said"].textContent, "Order: Parent surface, then Ran on, then Project.");
  assert.ok(!offered().includes("project"));
  // An unknown category, or the select's own first line, adds nothing.
  pick(p, { add: "" }, "");
  pick(p, { add: "" }, "constructor");
  assert.deepEqual(order(p), ["parent", "where", "project"]);
  click(p, { unlevel: "where" });
  assert.deepEqual(order(p), ["parent", "project"]);
  assert.equal(p.els["#said"].textContent, "Order: Parent surface, then Project.");
  click(p, { unlevel: "parent" });
  assert.deepEqual(order(p), ["project"]);
  // The last level has no ✕, and its chip does not offer to move.
  assert.doesNotMatch(orderRow(p), /data-unlevel/);
  assert.match(orderRow(p), /<div class="order solo"/);
  assert.match(orderRow(p), /aria-label="Project, level 1 of 1\."/);
  click(p, { unlevel: "project" });
  assert.deepEqual(order(p), ["project"]);
  // With every category in the order there is nothing left to add.
  p.run("setOrder(DIMS.map(([k]) => k)); render()");
  assert.doesNotMatch(orderRow(p), /data-add|class="add"/);
  assert.equal((orderRow(p).match(/data-grip=/g) || []).length, 22);
});

test("with a chip's grip focused, Left and Right move it along the order and the focus stays on it", async () => {
  const p = await boot({ file: seal(mixed()) });
  pick(p, { add: "" }, "project");
  const focused = [];
  const grips = ["parent", "where", "project"].map((k) => ({ dataset: { grip: k }, focus() { focused.push(k); } }));
  p.ctx.document.activeElement = grips[1];
  p.ctx.document.querySelectorAll = (q) => (q === "[data-grip]" ? grips : []);
  const key = (k, target = grips[1]) => { let stopped = false; p.listeners.keydown({ key: k, target, preventDefault() { stopped = true; } }); return stopped; };
  assert.equal(key("ArrowRight"), true);
  assert.deepEqual(order(p), ["parent", "project", "where"]);
  assert.deepEqual(focused, ["where"]);
  assert.equal(p.els["#said"].textContent, "Order: Parent surface, then Project, then Ran on.");
  // At the end of the order it stays, and the page does not take the key for the zoom's five minutes.
  const bucket = p.run("state.bucket");
  assert.equal(key("ArrowRight"), true);
  assert.deepEqual(order(p), ["parent", "project", "where"]);
  assert.equal(p.run("state.bucket"), bucket);
  key("ArrowLeft"); key("ArrowLeft");
  assert.deepEqual(order(p), ["where", "parent", "project"]);
  assert.equal(p.store.get("sliceOrder"), '["where","parent","project"]');
});

test("the table's two selects set levels 2 and 3 of the order, and Flat trims it to two", async () => {
  const p = await boot({ file: seal(mixed()) });
  pick(p, { cross: "" }, "model");
  assert.deepEqual(order(p), ["parent", "model"]);
  pick(p, { depth: "" }, "project");
  pick(p, { add: "" }, "repo");
  assert.deepEqual(order(p), ["parent", "model", "project", "repo"]);
  // A category from deeper in the order moves up to the level, and the one it displaces moves down.
  pick(p, { cross: "" }, "project");
  assert.deepEqual(order(p), ["parent", "project", "model", "repo"]);
  pick(p, { depth: "" }, "effort");
  assert.deepEqual(order(p), ["parent", "project", "effort", "repo"]);
  // The model's third slice is level 3, and its columns level 2.
  assert.deepEqual(plain(p.run("[state.cube.cols.length > 0, state.cube.layers.map((l) => l.key)]")), [true, ["high", "~none"]]);
  pick(p, { depth: "" }, "");
  assert.deepEqual(order(p), ["parent", "project"]);
  assert.doesNotMatch(p.app(), /id="cube"/);
  // With one level the table has nothing to read it against: its select adds level 2.
  click(p, { unlevel: "project" });
  assert.doesNotMatch(p.app(), /<div class="cross">|data-depth/);
  assert.match(p.app(), /<select data-cross aria-label="Cross with"><option value="">Add a second<\/option>/);
  pick(p, { cross: "" }, "");
  assert.deepEqual(order(p), ["parent"]);
  pick(p, { cross: "" }, "where");
  assert.deepEqual(order(p), ["parent", "where"]);
  assert.match(p.app(), /<div class="cross">/);
  assert.doesNotMatch(p.app(), /Add a second/);
});

test("a saved order is used only when it is a list of different known categories", async () => {
  const good = await boot({ saved: { sliceOrder: '["model","effort","project"]' }, hash: "#demo" });
  assert.deepEqual(order(good), ["model", "effort", "project"]);
  for (const bad of ['["parent","parent"]', "[]", '["nope"]', '["model",5]', "not json", '{"0":"model","length":1}', "null", '"model"', JSON.stringify(Array.from({ length: 16 }, () => "model")), '["constructor"]', '["__proto__"]']) {
    const p = await boot({ saved: { sliceOrder: bad }, hash: "#demo" });
    assert.deepEqual(order(p), ["parent", "where"], bad);
    assert.match(p.app(), /data-grip="parent"/);
    // What was saved is left as it is until the order is next changed.
    assert.equal(p.store.get("sliceOrder"), bad);
  }
  // A device that refuses storage still gets the default, and a change lasts the visit.
  const p = await boot({ hash: "#demo" });
  p.ctx.localStorage.setItem = () => { throw new Error("storage is off"); };
  click(p, { dim: "model" });
  assert.deepEqual(order(p), ["model", "where"]);
});

// The week's Totals: the heading, with its button when the list nests, and the list.
const weekTotals = (p) => { const a = p.app(), h = a.indexOf("<h2>Totals"), from = a.slice(h - 21, h) === '<div class="headrow">' ? h - 21 : h; return a.slice(from, a.indexOf("</ul>", from)); };
const outlineOf = (p, open = true) => plain(p.run("outline(meterParts(state.model), state.order, () => input)", open));

test("totals nest in the order: a line opens to the next level's groups, which add up to it", async () => {
  const p = await boot({ file: seal(mixed()) });
  click(p, { dim: "project" });
  // Shut, the outline is level 1 as ever, each line with a chevron except use with no log, which is the same at every level.
  assert.deepEqual(outlineOf(p, false).map((l) => [l.level, l.key, l.kids]), [[1, "Project A", true], [1, "~none", false], [1, "Project B", true], [1, "Repo · gamma", true]]);
  assert.match(weekTotals(p), /<div class="headrow"><h2>Totals <span class="sub">week, % of meter<\/span><\/h2><button data-openall="w">Open all<\/button><\/div><ul class="bars tree">/);
  assert.match(weekTotals(p), /<li class="l1"><button class="tw" data-tw="w\[\[&quot;project&quot;,&quot;Project A&quot;\]\]" aria-expanded="false" aria-label="Project A by Ran on">/);
  assert.match(weekTotals(p), /<li class="l1"><span><\/span><button data-only="~none"/);
  assert.doesNotMatch(weekTotals(p), /data-path/);
  // The chevron opens one line, and it stays open through a redraw.
  click(p, { tw: 'w[["project","Project A"]]' });
  p.run("render()");
  assert.match(weekTotals(p), /data-tw="w\[\[&quot;project&quot;,&quot;Project A&quot;\]\]" aria-expanded="true"/);
  assert.match(weekTotals(p), /<li class="l2 end" style="--in:1"><span><\/span><button data-path="\[\[&quot;project&quot;,&quot;Project A&quot;\],\[&quot;where&quot;,&quot;WSL&quot;\]\]" aria-pressed="false"><span class="what">WSL<\/span>/);
  assert.equal((weekTotals(p).match(/data-path/g) || []).length, 1);
  // The zoom's totals are a list of their own: opening one there leaves the week's alone.
  assert.match(p.app(), /<button data-openall="z">Open all<\/button>/);
  assert.match(p.app(), /data-tw="z\[\[&quot;project&quot;,&quot;Project A&quot;\]\]" aria-expanded="false"/);
  click(p, { tw: 'w[["project","Project A"]]' });
  assert.doesNotMatch(weekTotals(p), /data-path|aria-expanded="true"/);
  // Open all opens every level to the bottom; then the button shuts them.
  pick(p, { add: "" }, "surface");
  click(p, { openall: "w" });
  assert.match(weekTotals(p), /<button data-openall="w">Close all<\/button>/);
  const lines = outlineOf(p);
  assert.deepEqual(lines.map((l) => [l.level, l.key]), [[1, "Project A"], [2, "WSL"], [3, "thread"], [3, "subagent"], [1, "~none"], [1, "Project B"], [2, "Cloud"], [3, "thread"], [1, "Repo · gamma"], [2, "Windows"], [3, "entry:sdk-cli"]]);
  assert.equal((weekTotals(p).match(/<li /g) || []).length, lines.length);
  // Every line's children add up to it, and a child's bar is on level 1's scale in its top line's color.
  const top = Math.max(...lines.filter((l) => l.level === 1).map((l) => l.value));
  lines.forEach((l, i) => {
    const kids = [];
    for (let j = i + 1; j < lines.length && lines[j].level > l.level; j++) if (lines[j].level === l.level + 1) kids.push(lines[j]);
    if (kids.length) assert.ok(Math.abs(kids.reduce((a, k) => a + k.value, 0) - l.value) < 1e-9, l.key);
  });
  assert.deepEqual(lines.slice(0, 4).map((l) => l.color), Array(4).fill(lines[0].color));
  assert.ok(weekTotals(p).includes(`<span class="what">Project threads</span><span class="share"><i${lines[0].pat ? ` class="pt-${lines[0].pat}"` : ""} style="width:${(lines[2].value / top) * 100}%;background-color:${lines[0].color}"></i></span><span class="num">2.0%</span>`));
  assert.match(weekTotals(p), /<li class="l3 end" style="--in:2"><span><\/span><button data-path=[^>]*><span class="what">Subagents</);
  click(p, { openall: "w" });
  assert.match(weekTotals(p), /<button data-openall="w">Open all<\/button>/);
  assert.doesNotMatch(weekTotals(p), /data-path/);
  // An unknown list is not opened.
  click(p, { openall: "constructor" });
  assert.deepEqual(plain(p.run("[...state.opened]")), []);
});

test("a nested line's groups run largest first, and groups with the same use stand in their dimension's one order", async () => {
  const t = Math.floor((T - 2 * H) / 300) * 300;
  const models = ["claude-fable-5-2", "claude-opus-5-5"], efforts = ["max", "high", "low", "medium"];
  // Fable's efforts by use are max, high, low; Opus's are low, medium.
  const rows = [[0, 0, 2], [0, 2, 0.4], [0, 1, 1], [1, 3, 0.2], [1, 2, 0.9]].map(([m, e, points], i) => { const r = row(t + 300 * i, points); r[3] = m; r[4] = e; return r; });
  const p = await boot({ file: seal(doc({ rows, models, efforts, meter: [[T - 3 * H, 0, 0, RESET], [T - H, 15, 1, RESET]] })) });
  p.run("setOrder(['model', 'effort']); render()");
  const lines = outlineOf(p).filter((l) => !l.key.startsWith("~"));
  assert.deepEqual(lines.map((l) => [l.level, l.key]), [[1, "fable-5-2"], [2, "max"], [2, "high"], [2, "low"], [1, "opus-5-5"], [2, "low"], [2, "medium"]]);
  assert.deepEqual(lines.map((l) => +l.value.toFixed(9)), [3.4, 2, 1, 0.4, 1.1, 0.9, 0.2]);
  // The other way round, each effort's models run by use too.
  p.run("setOrder(['effort', 'model']); render()");
  assert.deepEqual(outlineOf(p).filter((l) => !l.key.startsWith("~")).map((l) => [l.level, l.key]),
    [[1, "max"], [2, "fable-5-2"], [1, "low"], [2, "opus-5-5"], [2, "fable-5-2"], [1, "high"], [2, "fable-5-2"], [1, "medium"], [2, "opus-5-5"]]);
});

test("past eight groups under a line the rest are one last line, so the lines still add up to their parent", async () => {
  // Nine projects, each on eleven models: the smallest three models of a project are folded together.
  const d = doc({ meter: [[T - 2 * H, 10, 1, RESET], [T - H, 70, 1, RESET]], models: Array.from({ length: 11 }, (_, i) => "claude-model-" + String.fromCharCode(97 + i)) });
  d.sessions = Array.from({ length: 9 }, (_, i) => ({ id: "s" + i, title: "Work " + i, surface: "thread", repo: "repo-" + i, root: "wsl", prs: [], project: "Project " + i }));
  d.rows = [];
  d.sessions.forEach((_, s) => d.models.forEach((_, m) => { const r = row(T - 2 * H + 300, 0.02 * (m + 1) * (s + 1)); r[1] = s; r[3] = m; d.rows.push(r); }));
  const p = await boot({ file: seal(d) });
  p.run("setOrder(['project', 'model']); render()");
  const lines = outlineOf(p), at = lines.findIndex((l) => l.key === "Project 8"), under = lines.slice(at + 1, at + 10);
  assert.deepEqual(under.slice(0, 8).map((l) => l.key), ["k", "j", "i", "h", "g", "f", "e", "d"].map((c) => "model-" + c));
  assert.deepEqual([under[8].more, under[8].level, under[8].key], [3, 2, undefined]);
  assert.ok(Math.abs(under.reduce((a, l) => a + l.value, 0) - lines[at].value) < 1e-9);
  assert.ok(Math.abs(under[8].value - lines[at].value * (6 / 66)) < 1e-9);
  // The folded line is not one group, so it is not a button, and it closes its parent's lines.
  click(p, { openall: "w" });
  assert.match(weekTotals(p), /<li class="l2 more end" style="--in:1"><span><\/span><span class="line"><span class="what">3 more<\/span><span class="share"><i(?: class="pt-[a-z]+")? style="width:[\d.e-]+%;background-color:var\(--s\d+\)"><\/i><\/span><span class="num">[\d.]+%<\/span><\/span><\/li>/);
  assert.equal((weekTotals(p).match(/class="l2 more end"/g) || []).length, 9);
  // One past the limit is shown as itself: a line saying "1 more" would take the same room.
  p.run("setOrder(['model', 'project']); render()");
  const other = outlineOf(p);
  assert.equal(other.filter((l) => l.more).length, 0);
  assert.equal(other.filter((l) => l.level === 2).length, 11 * 9);
  // Level 1 keeps its twelve largest, as it always has.
  assert.equal(other.filter((l) => l.level === 1).length, 12);
});

test("with one level in the order, Totals are the plain list they always were", async () => {
  const p = await boot({ file: seal(mixed()) });
  click(p, { dim: "project" });
  const rows = () => [...p.app().matchAll(/<button data-only="([^"]*)" aria-pressed="(?:true|false)"><span class="what">(.*?)<\/button>/g)].map((m) => [m[1], m[2]]);
  const nested = rows();
  assert.equal(nested.length, 8, "four lines for the week and four for the zoom");
  click(p, { unlevel: "where" });
  assert.deepEqual(order(p), ["project"]);
  const A_ = plain(p.run("groups('project', state.all).find((g) => g.key === 'Project A')")), cls = A_.pat ? ` pt-${A_.pat}` : "";
  assert.ok(p.app().includes(`<h2>Totals <span class="sub">week, % of meter</span></h2><ul class="bars"><li><button data-only="Project A" aria-pressed="false"><span class="what"><span class="sw${cls}" style="background-color:${A_.color}"></span>Project A</span><span class="share"><i${cls ? ` class="${cls.trim()}"` : ""} style="width:100%;background-color:${A_.color}"></i></span><span class="num">2.3%</span></button></li>`));
  assert.match(p.app(), /<h2>Totals <span class="sub">zoom<\/span><\/h2><ul class="bars"><li><button data-only=/);
  assert.doesNotMatch(p.app(), /class="tw"|data-openall|class="headrow"|bars tree|data-path/);
  // The same lines, names, bars and figures as level 1 of the outline.
  assert.deepEqual(rows(), nested);
  click(p, { only: "Project B" });
  assert.deepEqual(plain(p.run("state.filters")), { project: "Project B" });
});

test("hostile names in nested lines are escaped, and their line still filters by them", async () => {
  const d = mixed(), evil = '"><img src=x onerror=1>\'&';
  d.sessions[0].project = evil;
  const p = await boot({ file: seal(d) });
  p.run("setOrder(['where', 'project', 'surface']); render()");
  click(p, { openall: "w" });
  click(p, { openall: "z" });
  assert.doesNotMatch(p.app(), /<img|onerror=1>'/);
  assert.match(p.app(), /<span class="what">&quot;&gt;&lt;img src=x onerror=1&gt;&#39;&amp;<\/span>/);
  // What the browser hands back from the line's data is the path itself.
  const unesc = (s) => s.replace(/&(amp|lt|gt|quot|#39);/g, (m) => ({ "&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": '"', "&#39;": "'" }[m]));
  const paths = [...weekTotals(p).matchAll(/data-path="([^"]*)"/g)].map((m) => JSON.parse(unesc(m[1])));
  const mine = paths.filter((path) => path[0][1] === "WSL");
  assert.deepEqual(mine, [[["where", "WSL"], ["project", evil]], [["where", "WSL"], ["project", evil], ["surface", "thread"]], [["where", "WSL"], ["project", evil], ["surface", "subagent"]]]);
  const twists = [...weekTotals(p).matchAll(/data-tw="([^"]*)"/g)].map((m) => unesc(m[1]));
  assert.ok(twists.includes('w' + JSON.stringify([["where", "WSL"], ["project", evil]])));
  click(p, { path: JSON.stringify(mine[1]) });
  assert.deepEqual(plain(p.run("state.filters")), { where: "WSL", project: evil, surface: "thread" });
  assert.doesNotMatch(p.app(), /<img/);
});

test("a tap on a nested line shows only that combination, one filter per level, and Undo takes it back", async () => {
  const p = await boot({ file: seal(mixed()) });
  p.run("setOrder(['project', 'where', 'surface']); render()");
  click(p, { openall: "w" });
  const path = [["project", "Project A"], ["where", "WSL"], ["surface", "subagent"]];
  click(p, { path: JSON.stringify(path.slice(0, 2)) });
  assert.deepEqual(plain(p.run("state.filters")), { project: "Project A", where: "WSL" });
  assert.match(p.app(), /data-drop="project">Project: Project A/);
  assert.match(p.app(), /data-drop="where">Ran on: WSL/);
  // The line and its parent both read as pressed, and everything else on the page shows only that combination.
  assert.match(weekTotals(p), /<button data-only="Project A" aria-pressed="true">/);
  assert.match(weekTotals(p), /<button data-path="\[\[&quot;project&quot;,&quot;Project A&quot;\],\[&quot;where&quot;,&quot;WSL&quot;\]\]" aria-pressed="true">/);
  assert.doesNotMatch(p.app(), /Cloud thread|Nightly run/);
  click(p, { path: JSON.stringify(path) });
  assert.deepEqual(plain(p.run("state.filters")), { project: "Project A", where: "WSL", surface: "subagent" });
  // A second tap on a pressed line takes off its own level's filter.
  click(p, { path: JSON.stringify(path) });
  assert.deepEqual(plain(p.run("state.filters")), { project: "Project A", where: "WSL" });
  // Each tap was a step: Undo goes back through them, and Back does too.
  click(p, { undo: "1" });
  assert.deepEqual(plain(p.run("state.filters")), { project: "Project A", where: "WSL", surface: "subagent" });
  p.ctx.history.back();
  p.ctx.history.back();
  assert.deepEqual(plain(p.run("state.filters")), {});
  assert.match(p.app(), /Cloud thread/);
  // A path that is not a list of known categories and names changes nothing and is not a step.
  const steps = p.ctx.history.length;
  for (const bad of ["", "{}", "[]", '[["constructor","x"]]', '[["project",5]]', '[["project"]]', '[["project","Project A"],"where"]']) click(p, { path: bad });
  assert.deepEqual(plain(p.run("state.filters")), {});
  assert.equal(p.ctx.history.length, steps);
});

// The order row as the drag code meets it: three chips 100 wide on one line, 110 apart.
function fakeRow(names) {
  const box = (i) => ({ left: i * 110, right: i * 110 + 100, top: 0, bottom: 44, width: 100, height: 44 });
  const slot = { hidden: true, style: {} };
  const row = { getBoundingClientRect: () => ({ left: 0, top: 0 }), querySelector: () => slot };
  const chips = names.map((_, i) => ({ classes: [], classList: { add(c) { chips[i].classes.push(c); } }, vars: {}, style: { setProperty(k, v) { chips[i].vars[k] = v; } }, getBoundingClientRect: () => box(i) }));
  row.querySelectorAll = () => chips;
  const grips = names.map((k, i) => {
    const grip = { dataset: { grip: k }, held: null, setPointerCapture(id) { grip.held = id; }, releasePointerCapture() { grip.held = null; },
      closest: (q) => ({ "[data-grip]": grip, ".lvl": chips[i], ".order": row, ".step": { getBoundingClientRect: () => box(i) } }[q] ?? null) };
    return grip;
  });
  return { slot, chips, grips };
}

test("a chip is dragged by its grip: it follows the pointer, a mark shows where it lands, and letting go moves it", async () => {
  const p = await boot({ file: seal(mixed()) });
  pick(p, { add: "" }, "project");
  const { slot, chips, grips } = fakeRow(["parent", "where", "project"]);
  const at = (x, y = 20, id = 7) => ({ pointerId: id, pointerType: "touch", clientX: x, clientY: y, target: grips[2] });
  p.listeners.pointerdown(at(270));
  assert.equal(grips[2].held, 7);
  // A press that has not moved is not a drag yet.
  p.listeners.pointermove(at(272));
  assert.deepEqual([chips[2].classes, slot.hidden], [[], true]);
  // Another finger does not move it.
  p.listeners.pointermove(at(10, 20, 8));
  assert.deepEqual(chips[2].classes, []);
  // Over the left half of the first chip: it would land in front, and the mark stands there.
  p.listeners.pointermove(at(30, 26));
  assert.deepEqual(chips[2].classes, ["held"]);
  assert.deepEqual(chips[2].vars, { "--dx": "-240px", "--dy": "6px" });
  assert.deepEqual([slot.hidden, slot.style.left, slot.style.height], [false, "-4px", "44px"]);
  assert.equal(p.run("hold.to"), 0);
  // Past the middle of the first chip: between the first and the second.
  p.listeners.pointermove(at(60));
  assert.equal(p.run("hold.to"), 1);
  assert.equal(slot.style.left, "106px");
  // Back over its own place nothing would change, and the mark says so.
  p.listeners.pointermove(at(260));
  assert.equal(p.run("hold.to"), 2);
  assert.equal(slot.style.left, "216px");
  // The page refreshing itself does not redraw under a chip in the hand: the redraw waits.
  const before = p.app();
  p.run("state.rateBy = 'day'; render()");
  assert.equal(p.app(), before);
  assert.equal(p.run("hold.stale"), true);
  p.listeners.pointermove(at(60));
  // The order changes only when the chip is let go, and the redraw that waited comes with it.
  assert.deepEqual(order(p), ["parent", "where", "project"]);
  p.listeners.pointerup(at(60));
  assert.deepEqual(order(p), ["parent", "project", "where"]);
  assert.equal(p.run("hold"), null);
  assert.equal(grips[2].held, null);
  assert.notEqual(p.app(), before);
  assert.match(p.app(), /data-rate="day" aria-pressed="true"/);
  assert.equal(p.els["#said"].textContent, "Order: Parent surface, then Project, then Ran on.");
  assert.equal(p.store.get("sliceOrder"), '["parent","project","where"]');
});

test("Escape, or the browser taking the pointer away, puts a dragged chip back; a tap on a grip moves nothing", async () => {
  const p = await boot({ file: seal(mixed()) });
  pick(p, { add: "" }, "project");
  const { grips } = fakeRow(["parent", "where", "project"]);
  const at = (x, grip = grips[0]) => ({ pointerId: 3, pointerType: "mouse", button: 0, clientX: x, clientY: 20, target: grip });
  const start = ["parent", "where", "project"];
  p.listeners.pointerdown(at(50));
  p.listeners.pointermove(at(400));
  assert.equal(p.run("hold.to"), 2);
  let stopped = false;
  p.listeners.keydown({ key: "Escape", target: {}, preventDefault() { stopped = true; } });
  assert.deepEqual([order(p), p.run("hold"), stopped], [start, null, true]);
  // The pointer coming up afterwards finds nothing in the hand.
  p.listeners.pointerup(at(400));
  assert.deepEqual(order(p), start);
  // So does the window losing the keyboard, a mouse that comes back with its button up, and a second press.
  const lose = { pointercancel: () => p.listeners.pointercancel(at(400)), lostpointercapture: () => p.listeners.lostpointercapture(at(400)), blur: () => p.listeners["win:blur"]({}),
    "a mouse let go outside the window": () => p.listeners.pointermove({ ...at(420), buttons: 0 }), "a second press": () => p.listeners.pointerdown({ ...at(900), pointerId: 4, target: { closest: () => null } }) };
  for (const [lost, happens] of Object.entries(lose)) {
    p.listeners.pointerdown(at(50));
    p.listeners.pointermove({ ...at(400), buttons: 1 });
    assert.equal(p.run("hold.to"), 2, lost);
    happens();
    assert.deepEqual([order(p), p.run("hold")], [start, null], lost);
  }
  // A press and release in place is a tap, and a tap on a grip changes nothing.
  const before = p.app();
  p.listeners.pointerdown(at(50));
  p.listeners.pointerup(at(51));
  assert.deepEqual([order(p), p.run("hold"), p.app() === before], [start, null, true]);
  // Only the main mouse button picks a chip up, and a lone level has nowhere to go.
  p.listeners.pointerdown({ ...at(50), button: 2 });
  assert.equal(p.run("hold"), null);
  p.run("setOrder(['parent']); render()");
  p.listeners.pointerdown(at(50));
  assert.equal(p.run("hold"), null);
  // Other keys do nothing while a chip is held, so the zoom does not move under it.
  p.run("setOrder(input); render()", start);
  p.listeners.pointerdown(at(50));
  const bucket = p.run("state.bucket");
  p.listeners.keydown({ key: "ArrowRight", target: {}, preventDefault() {} });
  assert.equal(p.run("state.bucket"), bucket);
  p.listeners.pointerup(at(50));
});

test("a chip let go lands by reading the rows of a wrapped order left to right, top to bottom", async () => {
  const p = await boot({ file: seal(doc()) });
  // Two chips on the first row and one on the second.
  const rects = [{ left: 0, right: 100, top: 0, bottom: 44 }, { left: 110, right: 210, top: 0, bottom: 44 }, { left: 0, right: 100, top: 50, bottom: 94 }];
  const land = (x, y) => p.run("landing(input.rects, input.x, input.y)", { rects, x, y });
  assert.equal(land(10, 20), 0);
  assert.equal(land(60, 20), 1);
  assert.equal(land(170, 20), 2);
  // Past the end of the first row is still before the second row's first chip.
  assert.equal(land(400, 20), 2);
  assert.equal(land(10, 70), 2);
  assert.equal(land(80, 70), 3);
  assert.equal(land(300, 200), 3);
  // Above the row is the front; in the gap between rows is the start of the lower one.
  assert.equal(land(300, -30), 0);
  assert.equal(land(300, 47), 2);
});

// ---------- routines ----------

// Two named cloud routines read from their logs, ordinary work, a scheduled run with no name on record, a script's
// run, a session only the fire ledger names, and two runs known only from the ledger (one of them without a name).
// The logs explain 4.5 of the meter's 5 points.
const routined = () => {
  const d = doc({ models: ["claude-opus-5-5", "claude-sonnet-5-5"] });
  d.sessions = [
    { id: "r1", title: "⚡ Morning digest", surface: "cloud", kind: "Routine", root: "cloud", prs: [], scheduled: true, routine: "Morning digest" },
    { id: "r2", title: "⚡ Dependency watch", surface: "cloud", kind: "Routine", root: "cloud", prs: [], scheduled: true, routine: "Dependency watch" },
    { id: "o", title: "Ordinary work", surface: "cli", root: "wsl", prs: [], scheduled: false, entry: "cli", routine: null },
    { id: "u", title: "Nightly run", surface: "desktop", root: "windows", prs: [], scheduled: true, entry: "claude-desktop" },
    { id: "h", title: "Script run", surface: "headless", root: "windows", prs: [], scheduled: false, entry: "sdk-cli" },
    { id: "l", title: "Named by the ledger", surface: "cloud", kind: "Session", root: "cloud", prs: [], scheduled: false, routine: "Ledger named" },
  ];
  d.agents = [{ id: "a", type: "Explore", desc: "Look around" }];
  const at = (s, points, model = 0, agent = -1) => { const r = row(T - 2 * H + 300, points, { agent }); r[1] = s; r[3] = model; return r; };
  d.rows = [at(0, 0.75), at(0, 0.25, 1, 0), at(1, 0.5, 1), at(2, 1.5), at(3, 0.25), at(4, 0.25), at(5, 0.25)];
  d.routines = [[T - 2 * H + 300, T - 2 * H + 600, "Morning digest", "claude-sonnet-5-5", 5], [T - 2 * H + 300, T - 2 * H + 600, "", "claude-sonnet-5-5", 2.5]];
  return d;
};
const sumBy = (p, dim) => plain(p.run("(() => { const o = {}; for (const e of meterParts(state.model)) { const k = keyOf(e, input); o[k] = (o[k] || 0) + e.points; } for (const k in o) o[k] = +o[k].toFixed(6); return o; })()", dim));

test("routine is a slice: a ledger run, a logged session a routine started, ordinary work and inferred use each fall in their group", async () => {
  const p = await boot({ file: seal(routined()) });
  // A ledger run and the logged session of the same routine are one group; a subagent counts with its session.
  assert.deepEqual(sumBy(p, "routine"), { "Morning digest": 1.5, "Dependency watch": 0.5, "Ledger named": 0.25, "Unnamed routine": 0.5, "sdk-cli": 0.25, "Not a routine": 1.5, "~none": 0.5 });
  const one = (code) => plain(p.run(`state.all.filter((e) => ${code}).map((e) => keyOf(e, "routine"))`));
  assert.deepEqual(one("e.routine"), ["Morning digest", "Unnamed routine"]);
  assert.deepEqual([...new Set(one('e.session && e.session.id === "r1"'))], ["Morning digest"]);
  assert.deepEqual(one("e.agent"), ["Morning digest"]);
  assert.deepEqual(one('e.session && e.session.id === "o"'), ["Not a routine"]);
  // A script's run is not known to be a routine or not: it stands under its own entrypoint label. A scheduled run with
  // no name on record says so.
  assert.deepEqual(one('e.session && e.session.id === "h"'), ["sdk-cli"]);
  assert.deepEqual(one('e.session && e.session.id === "u"'), ["Unnamed routine"]);
  assert.deepEqual([...new Set(one("e.inferred"))], ["~none"]);
  // Work a routine is named for was scheduled, whatever else is on record about it.
  assert.deepEqual(sumBy(p, "sched"), { Scheduled: 2.75, "On demand": 1.5, "Script-run, unknown": 0.25, "~none": 0.5 });
  // Use near a cloud session's trace is the cloud's at this level too.
  const q = await boot({ file: seal(doc({ rows: [], cloud: [["remote_projects", [T - 90 * 60], []]] })) });
  assert.deepEqual(Object.keys(sumBy(q, "routine")).sort(), ["~cloud", "~none"]);
});

// ---------- one piece of work at a time ----------

test("session is a slice: each session with its subagents is one group, a ledger-only run stands by its routine's name", async () => {
  const p = await boot({ file: seal(routined()) });
  assert.deepEqual(sumBy(p, "session"), { "session:r1": 1, "session:r2": 0.5, "session:o": 1.5, "session:u": 0.25, "session:h": 0.25, "session:l": 0.25,
    "routine:Morning digest": 0.5, "routine:Unnamed routine": 0.25, "~none": 0.5 });
  // The subagent counts with its session, as under Parent surface.
  assert.deepEqual(plain(p.run("state.all.filter((e) => e.agent).map((e) => keyOf(e, 'session'))")), ["session:r1"]);
  // By use over everything on record, ties by key, then the inferred groups; each named as the rest of the page names it.
  const made = plain(p.run("groups('session', state.all)"));
  assert.deepEqual(made.map((g) => g.key), ["session:o", "session:r1", "routine:Morning digest", "session:r2", "routine:Unnamed routine", "session:h", "session:l", "session:u", "~several", "~cloud", "~none"]);
  assert.deepEqual(made.map((g) => g.label).slice(0, 8), ["Ordinary work", "⚡ Morning digest", "Morning digest", "⚡ Dependency watch", "Unnamed routine", "Script run", "Named by the ledger", "Nightly run"]);
  assert.equal(new Set(made.slice(0, 8).map((g) => g.color)).size, 8, "every session has a color of its own");
  // It is in the strip, and a group can be shown alone like any other.
  click(p, { dim: "session" });
  assert.match(p.app(), /<button data-dim="session" aria-pressed="true">Session<\/button>/);
  click(p, { only: "session:o" });
  assert.match(p.app(), /data-drop="session">Session: Ordinary work ✕<\/button>/);
  assert.equal(+p.run("meterParts(state.model).reduce((t, e) => t + e.points, 0)").toFixed(9), 1.5);
});

test("sessions that share a name are told apart by their ids, and a session's name is escaped where the slice draws it", async () => {
  const d = doc(), evil = '<img src=x onerror=1>';
  d.sessions = [{ ...d.sessions[0], id: "aaaa1111", key: "k1", title: evil, prs: [] }, { ...d.sessions[0], id: "bbbb2222", key: "k2", title: evil, prs: [] }];
  const second = row(T - 2 * H + 600, 1);
  second[1] = 1;
  d.rows.push(second);
  const p = await boot({ file: seal(d) });
  const made = plain(p.run("groups('session', state.all)")).filter((g) => !g.hatch);
  assert.deepEqual(made.map((g) => g.key), ["session:k1", "session:k2"]);
  assert.deepEqual(made.map((g) => g.label), [evil + " · aaaa1111", evil + " · bbbb2222"]);
  click(p, { dim: "session" });
  assert.doesNotMatch(p.app(), /<img/);
  assert.match(p.app(), /&lt;img src=x onerror=1&gt; · aaaa1111/);
});

test("a slice with more groups than the legend holds keeps the largest, the one shown alone and the inferred ones", async () => {
  const d = doc();
  d.sessions = Array.from({ length: 30 }, (_, i) => ({ ...d.sessions[0], id: "s" + i, key: "k" + i, title: "Work " + i, prs: [] }));
  d.rows = d.sessions.map((_, i) => { const r = row(T - 2 * H + 300, 0.01 * (i + 1)); r[1] = i; return r; });
  const p = await boot({ file: seal(d) });
  click(p, { dim: "session" });
  const legend = () => p.app().match(/<div class="legend" role="group" aria-label="Show only">([\s\S]*?)<\/div>/)[1];
  const shown = () => [...legend().matchAll(/data-only="([^"]+)"/g)].map((m) => m[1]);
  assert.equal(shown().filter((k) => k.startsWith("session:")).length, 24);
  assert.ok(!shown().includes("session:k0") && shown().includes("session:k29") && shown().includes("~none"));
  assert.match(legend(), /\+6 smaller/);
  // A small one shown alone keeps its chip, so it can be let go again.
  click(p, { only: "session:k0" });
  assert.ok(shown().includes("session:k0"));
  assert.match(legend(), /\+5 smaller/);
  // A slice with fewer groups than that shows them all, with no count.
  click(p, { dim: "model" });
  assert.doesNotMatch(legend(), /smaller/);
});

test("routines stand by use over everything on record, then entrypoint labels, the unnamed ones, and work no routine started", async () => {
  const p = await boot({ file: seal(routined()) });
  const made = plain(p.run("groups('routine', state.all)"));
  assert.deepEqual(made.map((g) => g.key), ["Morning digest", "Dependency watch", "Ledger named", "sdk-cli", "Unnamed routine", "Not a routine", "~several", "~cloud", "~none"]);
  assert.deepEqual(made.map((g) => g.label), ["Morning digest", "Dependency watch", "Ledger named", "sdk-cli", "Unnamed routine", "Not a routine", "Cloud, one of several sessions", "Cloud, inferred", "Chats or other apps, inferred"]);
  // Every routine has a color of its own, the unnamed ones together too; work no routine started is the neutral one.
  assert.equal(new Set(made.slice(0, 5).map((g) => g.color)).size, 5);
  assert.equal(made[5].color, "var(--other)");
  assert.deepEqual(plain(p.run("sortKeys('routine', input)", ["~none", "Not a routine", "Unnamed routine", "Ledger named", "~cloud", "Morning digest"])),
    ["Morning digest", "Ledger named", "Unnamed routine", "Not a routine", "~cloud", "~none"]);
  // The chip comes right after Scheduled, and choosing it lists the groups in that order everywhere.
  assert.match(p.app(), /<button data-dim="sched" aria-pressed="false">Scheduled<\/button><button data-dim="routine" aria-pressed="false">Routine<\/button><button data-dim="model"/);
  click(p, { dim: "routine" });
  assert.match(p.app(), /<button data-dim="routine" aria-pressed="true">Routine<\/button>/);
  const legend = p.app().match(/<div class="legend" role="group" aria-label="Show only">([\s\S]*?)<\/div>/)[1];
  const want = ["Morning digest", "Dependency watch", "Ledger named", "sdk-cli", "Unnamed routine", "Not a routine", "~none"];
  assert.deepEqual([...legend.matchAll(/data-only="([^"]*)"/g)].map((m) => m[1]), want);
  // Totals read by use, largest first, so the unnamed routines stand where their use puts them.
  assert.deepEqual(outlineOf(p, false).map((l) => l.key), ["Morning digest", "Not a routine", "~none", "Dependency watch", "Unnamed routine", "Ledger named", "sdk-cli"]);
  assert.deepEqual(plain(p.run("crossed(meterParts(state.model), 'routine', 'where').down")), want);
});

test("routine nests with other categories, crosses, stacks, filters and is undone like any other", async () => {
  const p = await boot({ file: seal(routined()) });
  p.run("setOrder(['routine', 'model']); render()");
  const lines = outlineOf(p);
  assert.deepEqual(lines.slice(0, 3).map((l) => [l.level, l.key, +l.value.toFixed(9)]), [[1, "Morning digest", 1.5], [2, "sonnet-5-5", 0.75], [2, "opus-5-5", 0.75]]);
  lines.forEach((l, i) => {
    const kids = [];
    for (let j = i + 1; j < lines.length && lines[j].level > l.level; j++) if (lines[j].level === l.level + 1) kids.push(lines[j]);
    if (kids.length) assert.ok(Math.abs(kids.reduce((a, k) => a + k.value, 0) - l.value) < 1e-9, l.key);
  });
  // Under another category the routines run largest first there too.
  p.run("setOrder(['model', 'routine']); render()");
  assert.deepEqual(outlineOf(p).filter((l) => !l.key.startsWith("~")).map((l) => [l.level, l.key]),
    [[1, "opus-5-5"], [2, "Not a routine"], [2, "Morning digest"], [2, "Ledger named"], [2, "sdk-cli"], [2, "Unnamed routine"], [1, "sonnet-5-5"], [2, "Morning digest"], [2, "Dependency watch"], [2, "Unnamed routine"]]);
  // The table reads it against a second category, and a third makes it the model's layers.
  const table = () => p.app().slice(p.app().indexOf('class="cross"'), p.app().indexOf("</table>"));
  assert.match(table(), /data-cell="sonnet-5-5" data-col="Dependency watch"/);
  assert.doesNotMatch(table(), /data-cell="sonnet-5-5" data-col="Not a routine"/);
  p.run("setOrder(['where', 'model', 'routine']); render()");
  await settle();
  const cb = plain(p.run("state.cube"));
  assert.deepEqual(cb.layers.map((l) => l.key), ["Morning digest", "Dependency watch", "Ledger named", "sdk-cli", "Unnamed routine", "Not a routine", "~none"]);
  // A tap on a routine shows only it; the filter stays when the slice changes; Undo and Back take it off.
  p.run("setOrder(['routine', 'where']); render()");
  click(p, { only: "Morning digest" });
  assert.deepEqual(plain(p.run("state.filters")), { routine: "Morning digest" });
  assert.match(p.app(), /data-drop="routine">Routine: Morning digest ✕<\/button>/);
  assert.equal(+p.run("meterParts(state.model).reduce((t, e) => t + e.points, 0)").toFixed(9), 1.5);
  assert.doesNotMatch(p.app(), /Ordinary work|⚡ Dependency watch/);
  click(p, { dim: "model" });
  assert.deepEqual(plain(p.run("state.filters")), { routine: "Morning digest" });
  assert.deepEqual(Object.keys(sumBy(p, "model")).sort(), ["opus-5-5", "sonnet-5-5"]);
  click(p, { undo: "1" });
  assert.deepEqual(plain(p.run("state.filters")), {});
  assert.match(p.app(), /Ordinary work/);
  click(p, { cell: "sonnet-5-5", col: "Windows" });
  click(p, { path: JSON.stringify([["model", "opus-5-5"], ["where", "Cloud"]]) });
  p.ctx.history.back();
  p.ctx.history.back();
  assert.deepEqual(plain(p.run("state.filters")), {});
  // The zoom groups by it too.
  click(p, { dim: "routine" });
  assert.match(p.app(), /<h2>Totals <span class="sub">zoom<\/span><\/h2>/);
  // The order with it in is kept on the device and read back.
  assert.equal(p.store.get("sliceOrder"), '["routine","where"]');
  const again = await boot({ saved: { sliceOrder: '["model","routine","sched"]' }, file: seal(routined()) });
  assert.deepEqual(order(again), ["model", "routine", "sched"]);
});

test("a hostile routine name is escaped wherever it is drawn, and a name that is not a short string is refused", async () => {
  const d = routined(), evil = '"><img src=x onerror=1>\'&', worse = "<script>alert(1)</script>";
  d.sessions[0].routine = evil;
  d.routines[0][2] = evil;
  d.routines[1][2] = worse;
  const p = await boot({ file: seal(d) });
  p.run("setOrder(['routine', 'model', 'where']); render()");
  await settle();
  click(p, { openall: "w" });
  click(p, { openall: "z" });
  assert.doesNotMatch(p.app(), /<img|onerror=1>'/);
  assert.ok(!p.app().toLowerCase().includes("<script"));
  assert.match(p.app(), /<span class="what">(?:<span[^>]*><\/span>)?&quot;&gt;&lt;img src=x onerror=1&gt;&#39;&amp;<\/span>/);
  assert.match(p.app(), /data-only="&quot;&gt;&lt;img src=x onerror=1&gt;&#39;&amp;"/);
  assert.match(p.app(), /&lt;script&gt;alert\(1\)&lt;\/script&gt;/);
  click(p, { only: evil });
  assert.deepEqual(plain(p.run("state.filters")), { routine: evil });
  assert.match(p.app(), /data-drop="routine">Routine: &quot;&gt;&lt;img src=x onerror=1&gt;&#39;&amp; ✕/);
  assert.doesNotMatch(p.app(), /<img/);
  assert.ok(!p.app().toLowerCase().includes("<script"));
  assert.equal(+p.run("meterParts(state.model).reduce((t, e) => t + e.points, 0)").toFixed(9), 1.5);
  for (const bad of [5, ["Morning digest"], { name: "x" }, "x".repeat(201), true]) {
    const b = routined();
    b.sessions[1].routine = bad;
    assert.match((await boot({ file: seal(b) })).app(), /timeline\.json is malformed: sessions\[1\]/, JSON.stringify(bad).slice(0, 30));
  }
});

test("a timeline from before routines were named still opens, with its scheduled work unnamed", async () => {
  const old = routined();
  for (const s of old.sessions) delete s.routine;
  const p = await boot({ file: seal(old) });
  // The ledger's runs were always named; the sessions were only known to be scheduled, or not.
  assert.deepEqual(sumBy(p, "routine"), { "Morning digest": 0.5, "Unnamed routine": 2, "sdk-cli": 0.25, "Not a routine": 1.75, "~none": 0.5 });
  click(p, { dim: "routine" });
  assert.match(p.app(), /data-only="Unnamed routine"/);
  // Daily files from before and after are joined: a session takes the name its later day has.
  const one = doc(), two = doc({ meter: [], rows: [row(T - H + 300, 1)] });
  one.sessions[0].key = two.sessions[0].key = "k1";
  one.sessions[0].scheduled = two.sessions[0].scheduled = true;
  two.sessions[0].routine = "Morning digest";
  const q = await boot({ file: seal(one, KEY, [one, two]) });
  assert.deepEqual(plain(q.run("[...new Set(state.all.filter((e) => !e.inferred).map((e) => keyOf(e, 'routine')))]")), ["Morning digest"]);
});

test("#demo has named routines: logged sessions two of them started, and a run only the ledger has", async () => {
  const p = await boot({ hash: "#demo" });
  const seen = plain(p.run("(() => { const o = {}; for (const e of state.all) if (!e.inferred) { const k = keyOf(e, 'routine'); (o[k] ||= new Set()).add(e.routine ? 'ledger' : 'logged'); } return Object.fromEntries(Object.entries(o).map(([k, v]) => [k, [...v].sort()])); })()"));
  assert.deepEqual(seen, { "Sample: morning digest": ["ledger", "logged"], "Sample: dependency watch": ["logged"], "Sample: weekly report": ["ledger"], "Unnamed routine": ["logged"], "Not a routine": ["logged"] });
});

// ---------- entrypoint labels ----------

// Six sessions that are none of the named surfaces: two labels the log wrote, one this page has never seen, one with
// no label at all, and the two values older collectors published for such sessions.
const labeled = () => {
  const d = doc();
  const s = (id, surface, entry) => ({ id, title: "Run " + id, surface, root: "wsl", prs: [], scheduled: false, ...(entry === undefined ? {} : { entry }) });
  d.sessions = [s("a", "entrypoint", "sdk-cli"), s("b", "entrypoint", "sdk-ts"), s("c", "entrypoint", '<img src=x onerror=1>"&'), s("d", "entrypoint", ""), s("e", "headless", "sdk-py"), s("f", "other"),
    { id: "t", title: "A thread", surface: "thread", root: "wsl", prs: [], entry: "sdk-cli" }, { id: "k", title: "Typed", surface: "cli", root: "wsl", prs: [], entry: "cli" }];
  d.rows = d.sessions.map((_, i) => { const r = row(T - 2 * H + 300, 0.25); r[1] = i; return r; });
  return d;
};

test("a session that is no named surface is shown by its own entrypoint label, and a missing label says so", async () => {
  const p = await boot({ file: seal(labeled()) });
  const keys = (dim) => plain(p.run("state.all.filter((e) => !e.inferred).map((e) => keyOf(e, input))", dim));
  assert.deepEqual(keys("parent"), ["entry:sdk-cli", "entry:sdk-ts", 'entry:<img src=x onerror=1>"&', "entry:", "entry:sdk-py", "entry:", "thread", "cli"]);
  // Nothing is folded into a group of the page's own making.
  assert.ok(!plain(p.run("DIMS.flatMap(([dim]) => state.all.filter((e) => !e.inferred).map((e) => keyOf(e, dim)))")).some((k) => /headless/i.test(k)));
  // After the named surfaces: the labels in the order of their text, the missing one last, and use with no log after that.
  const made = plain(p.run("groups('parent', state.all)"));
  assert.deepEqual(made.slice(-8).map((g) => [g.key, g.label]), [["entry:<img src=x onerror=1>\"&", "<img src=x onerror=1>\"&"], ["entry:sdk-cli", "sdk-cli"], ["entry:sdk-py", "sdk-py"], ["entry:sdk-ts", "sdk-ts"],
    ["entry:", "No entrypoint label"], ["~several", "Cloud, one of several sessions"], ["~cloud", "Cloud, inferred"], ["~none", "Chats or other apps, inferred"]]);
  assert.deepEqual(made.slice(0, -8).map((g) => g.key), plain(p.run("SURFACES.map(([k]) => k)")));
  assert.deepEqual(plain(p.run("sortKeys('parent', input)", ["~none", "entry:", "entry:sdk-ts", "cli", "~cloud", "entry:sdk-cli", "thread"])), ["thread", "cli", "entry:sdk-cli", "entry:sdk-ts", "entry:", "~cloud", "~none"]);
  assert.deepEqual(plain(p.run("['entry:sdk-cli', 'entry:', 'thread', 'entry:x'].map(surfaceLabel)")), ["sdk-cli", "No entrypoint label", "Project threads", "x"]);
  // The program and the routine slices use the same words.
  assert.deepEqual(keys("app"), ["sdk-cli", "sdk-ts", '<img src=x onerror=1>"&', "No entrypoint label", "sdk-py", "No entrypoint label", "sdk-cli", "Terminal"]);
  assert.deepEqual(keys("routine"), ["sdk-cli", "sdk-ts", '<img src=x onerror=1>"&', "No entrypoint label", "sdk-py", "No entrypoint label", "Not a routine", "Not a routine"]);
  assert.deepEqual(plain(p.run("groups('routine', state.all).map((g) => g.key)")), ['<img src=x onerror=1>"&', "sdk-cli", "sdk-py", "sdk-ts", "Not a routine", "No entrypoint label", "~several", "~cloud", "~none"]);
  assert.deepEqual(plain(p.run("groups('app', state.all).map((g) => g.key)")).slice(-4), ["No entrypoint label", "~several", "~cloud", "~none"]);
  assert.deepEqual([...new Set(keys("sched"))], ["Script-run, unknown", "On demand"]);
});

test("an entrypoint label is drawn as text wherever it appears", async () => {
  const p = await boot({ file: seal(labeled()) });
  for (const order of [["parent", "app", "routine"], ["routine", "surface"], ["app", "parent"]]) {
    p.run("setOrder(input); render()", order);
    await settle();
    click(p, { openall: "w" });
    click(p, { openall: "z" });
    assert.doesNotMatch(p.app(), /<img/, order.join());
    assert.match(p.app(), /&lt;img src=x onerror=1&gt;&quot;&amp;/, order.join());
    assert.match(p.app(), /No entrypoint label/, order.join());
  }
  p.run("setOrder(['parent', 'where']); render()");
  assert.match(p.app(), /<button data-only="entry:sdk-cli" aria-pressed="false" class="">(?:<span[^>]*><\/span>)?sdk-cli<\/button>/);
  assert.match(p.app(), /<button data-only="entry:" aria-pressed="false" class="">(?:<span[^>]*><\/span>)?No entrypoint label<\/button>/);
  click(p, { only: 'entry:<img src=x onerror=1>"&' });
  assert.deepEqual(plain(p.run("state.filters")), { parent: 'entry:<img src=x onerror=1>"&' });
  assert.doesNotMatch(p.app(), /<img/);
  // A card names the session by its label too.
  assert.match(plain(p.run("card(merge(state.model.list.filter((e) => e.session && e.session.id === 'a'), 0, Infinity)[0])")), /<span class="meta">sdk-cli · opus-5-5/);
  // A label that is not a short string is refused.
  for (const bad of [5, ["sdk-cli"], "x".repeat(201)]) {
    const b = labeled();
    b.sessions[0].entry = bad;
    assert.match((await boot({ file: seal(b) })).app(), /timeline\.json is malformed: sessions\[0\]/);
  }
});

// ---------- tracing inferred use to a session ----------

// The meter rose 5 points; the one logged row explains 2. A cloud session, read or not, is on the list too.
const gapped = (gaps, over = {}) => {
  const d = doc(over);
  d.sessions.push({ id: "g", title: "Cloud work", surface: "cloud", kind: "Project thread", root: "cloud", repo: "gamma", prs: [], project: "Project G", scheduled: false },
    { id: "r", title: "⚡ Digest", surface: "cloud", kind: "Routine", root: "cloud", prs: [], scheduled: true, routine: "Digest" });
  d.gaps = gaps;
  return d;
};

test("unexplained rise is put down to the one session the service counted more for, up to that difference", async () => {
  const p = await boot({ file: seal(gapped([[T - 2 * H, T - H, 1, 2, 10, 20, 3000, 40]])) });
  assert.deepEqual(sumBy(p, "parent"), { thread: 4, "~none": 1 });
  assert.deepEqual(sumBy(p, "project"), { "Repo · sample-repo": 2, "Project G": 2, "~none": 1 });
  assert.deepEqual(sumBy(p, "repo"), { "sample-repo": 2, gamma: 2, "~none": 1 });
  assert.deepEqual(sumBy(p, "where"), { WSL: 2, Cloud: 2, "~none": 1 });
  // What the log would have said is not known, and reads so.
  const traced = "state.all.filter((e) => e.traced)";
  assert.deepEqual(plain(p.run(`[...new Set(${traced}.flatMap((e) => ['model', 'effort', 'skill', 'client', 'trigger', 'band', 'cost', 'conf', 'app', 'routine', 'sched'].map((d) => keyOf(e, d))))]`)),
    ["Unknown", "None", "Not recorded", "low", "Cloud container", "Not a routine", "On demand"]);
  // The meter's 5 points are all still there, and nothing logged was rescaled to make room.
  assert.equal(+p.run("meterParts(state.model).reduce((t, e) => t + e.points, 0)").toFixed(9), 5);
  const m = plain(p.run("({ scale: state.model.scale, estimated: state.model.estimated, traced: state.model.traced, inferred: state.model.inferred })"));
  assert.deepEqual({ ...m, traced: +m.traced.toFixed(9), inferred: +m.inferred.toFixed(9) }, { scale: 1, estimated: 2, traced: 2, inferred: 1 });
  assert.match(p.app(), /<span>Logged <b>≈2\.0%<\/b><\/span><span>Traced <b>≈2\.0%<\/b><\/span><span>Inferred <b>≈1\.00%<\/b><\/span>/);
  // In the earliest five minutes first, never more in one than the meter rose there.
  const at = plain(p.run(`${traced}.map((e) => [e.t, +e.points.toFixed(9)])`));
  assert.equal(at.length, 8);
  assert.ok(at.every(([t, points], i) => t === T - 2 * H + 300 * (i + 1) && points <= +(3 / 11).toFixed(9)));
  // Its card says where the figure comes from, and claims no calls or tokens.
  const card = plain(p.run(`card(merge(${traced}, 0, Infinity)[0])`));
  assert.match(card, /Cloud work/);
  assert.match(card, /Counted by the service for this session but not in its log; sized by the meter/);
  assert.match(card, /low confidence/);
  assert.doesNotMatch(card, /\d+ calls?\b| in · /);
  // Under Routine, a traced routine session is its routine.
  const q = await boot({ file: seal(gapped([[T - 2 * H, T - H, 2, 9]])) });
  assert.deepEqual(sumBy(q, "routine"), { Digest: 3, "Not a routine": 2 });
  assert.doesNotMatch(q.app(), /<span>Inferred <b>≈[1-9]/);
});

test("use put down to several cloud sessions together is placed by timing too, and only in the Project slice", async () => {
  const d = gapped([[T - 2 * H, T - H, 1, 2], [T - 2 * H, T - H, 2, 2]]);
  d.sessions[1].key = "KG";
  const every = Array.from({ length: 13 }, (_, i) => T - 2 * H + 300 * i);
  const placed = await boot({ file: seal({ ...d, cloud: [["remote", every, [], "KG", []]] }) });
  assert.deepEqual(sumBy(placed, "project"), { "Repo · sample-repo": 2, "Project G": 3 });
  assert.deepEqual(sumBy(placed, "parent"), { thread: 2, "~several": 3 });
  assert.match(placed.run("card(state.all.find((e) => e.timed))"), /placed by timing/);
  // A trace that points nowhere leaves it where it was.
  const left = await boot({ file: seal({ ...d, cloud: [["remote", every, [], "KG", []], ["remote", every, [], null, []]] }) });
  assert.deepEqual(sumBy(left, "project"), { "Repo · sample-repo": 2, "~several": 3 });
});

test("with two candidate sessions the rise goes to both together, still inferred; with none near it stays as it was", async () => {
  // Two sessions with a difference in the same hour: the whole rise goes to the two of them together, never shared out.
  const two = await boot({ file: seal(gapped([[T - 2 * H, T - H, 1, 2], [T - 2 * H, T - H, 2, 2]])) });
  assert.deepEqual(sumBy(two, "parent"), { thread: 2, "~several": 3 });
  assert.equal(two.run("state.split.traced.length"), 0);
  assert.ok(two.run("state.split.extra.every((e) => e.inferred && e.sessions === 2)"));
  assert.doesNotMatch(two.app(), /<span>Traced/);
  assert.match(two.app(), /Cloud, one of several sessions/);
  // No more than the two differences can come to together: the rest stays where it was.
  const small = await boot({ file: seal(gapped([[T - 2 * H, T - H, 1, 0.5], [T - 2 * H, T - H, 2, 0.5]])) });
  assert.deepEqual(plain(small.run("Object.fromEntries(Object.entries(input).map(([k, v]) => [k, +v.toFixed(9)]))", sumBy(small, "parent"))), { thread: 2, "~several": 1, "~none": 2 });
  // A difference that arose more than fifteen minutes from any unexplained five minutes.
  const far = await boot({ file: seal(gapped([[T - 9 * H, T - 8 * H, 1, 2]])) });
  assert.deepEqual(sumBy(far, "parent"), { thread: 2, "~none": 3 });
  // Within fifteen minutes of the last of them is near enough for that one alone.
  const near = await boot({ file: seal(gapped([[T - H + 600, T - H + 900, 1, 2]])) });
  assert.deepEqual(plain(near.run("state.split.traced.map((e) => e.t)")), [T - H - 300]);
  // One candidate in the first half hour, two in the second: only the first half is traced.
  const mixedGaps = await boot({ file: seal(gapped([[T - 2 * H, T - H - 1800 - 900 - 300, 1, 9], [T - H - 900, T - H, 1, 9], [T - H - 900, T - H, 2, 9]])) });
  assert.ok(mixedGaps.run("state.split.traced.length") > 0);
  assert.ok(plain(mixedGaps.run("state.split.traced.map((e) => e.t)")).every((t) => t < T - H - 1800));
  assert.ok(plain(mixedGaps.run("state.split.extra.map((e) => e.t)")).some((t) => t >= T - H - 1800));
  assert.equal(+mixedGaps.run("meterParts(state.model).reduce((t, e) => t + e.points, 0)").toFixed(9), 5);
  // No gaps at all, as in every document made before they were collected.
  const none = gapped([]);
  delete none.gaps;
  assert.deepEqual(sumBy(await boot({ file: seal(none) }), "parent"), { thread: 2, "~none": 3 });
});

test("a difference spent on its own session's rise drops out of the candidates; one that went to several sessions does not", async () => {
  const p = await boot({ file: seal(doc()) });
  const t0 = T - 3 * H, at = (t, points) => ({ t, era: 0, surface: "guess", inferred: true, lane: "inferred/cloud", points, weighted: true, confidence: "low", tools: [], skills: [] });
  const run = (gaps, kept) => plain(p.run("trace(input.d, input.kept)", { d: gapped(gaps), kept }));
  // Session 1's difference is used up by the first rise, which only it was near; the second rise has session 2 alone left.
  const alone = run([[t0, t0 + 600, 1, 1], [t0 + 2400, t0 + 3600, 2, 5]], [at(t0, 1), at(t0 + 1500, 1)]);
  assert.deepEqual(alone.traced.map((e) => [e.t, e.lane]), [[t0, "1/-1"], [t0 + 1500, "2/-1"]]);
  assert.deepEqual(alone.still, []);
  // Here the first rise went to sessions 1 and 2 together, so session 1 may still be where the second came from.
  const shared = run([[t0, t0 + 600, 1, 1], [t0, t0 + 600, 2, 1], [t0 + 2400, t0 + 3600, 2, 5]], [at(t0, 1), at(t0 + 1500, 1)]);
  assert.deepEqual(shared.traced, []);
  assert.deepEqual(shared.still.map((e) => [e.t, e.surface, e.sessions, e.points]), [[t0, "several", 2, 1], [t0 + 1500, "several", 2, 1]]);
});

test("a log read later takes the rise back from the trace: logged use covers it first", async () => {
  // The same week once the session's log is read: its rows explain the rise, and the difference is gone.
  const d = gapped([]);
  const late = row(T - 2 * H + 600, 3); late[1] = 1;
  d.rows.push(late);
  const p = await boot({ file: seal(d) });
  assert.deepEqual(sumBy(p, "project"), { "Repo · sample-repo": 2, "Project G": 3 });
  assert.equal(p.run("state.split.traced.length"), 0);
  // And while both are on record, logged use is matched before anything is traced.
  d.gaps = [[T - 2 * H, T - H, 2, 9]];
  const q = await boot({ file: seal(d) });
  assert.equal(q.run("state.split.traced.length"), 0);
});

test("differences in daily files are joined with their sessions, and a malformed one is refused", async () => {
  const one = gapped([[T - 2 * H, T - H, 1, 2]]), two = doc({ meter: [], rows: [] });
  // The second day's table has the same session at another place.
  two.sessions = [{ ...one.sessions[1] }];
  two.gaps = [[T - H, T - H + 300, 0, 0.5]];
  for (const d of [one, two]) for (const s of d.sessions) s.key = "key-" + s.id;
  const p = await boot({ file: seal(one, KEY, [one, two]) });
  assert.deepEqual(plain(p.run("state.doc.gaps.map((g) => [state.doc.sessions[g[2]].id, g[3]])")), [["g", 2], ["g", 0.5]]);
  // Two differences of the one session count as one candidate where they meet, each used up to its own limit.
  assert.deepEqual(sumBy(p, "project"), { "Repo · sample-repo": 2, "Project G": 2.5, "~none": 0.5 });
  for (const bad of [[[T, T, 9, 1]], [[T, T - 1, 1, 1]], [[T, T, 1, -1]], [[T, T, 1, "1"]], [["x", T, 1, 1]], [[T, T, 1.5, 1]], "none", [5]]) {
    assert.match((await boot({ file: seal(gapped(bad)) })).app(), /timeline\.json is malformed: gaps/, JSON.stringify(bad));
  }
});

// ---------- the notice when processing is behind ----------

test("a notice leads the page while session logs are unread, and nothing is said once they are read", async () => {
  const files = (over) => { const d = doc(over), f = seal(d); return f; };
  const withIndex = (over) => {
    const d = doc(over);
    const f = seal(d);
    f["timeline.json"] = sealOne({ schema: 1, index: true, generated_at: d.generated_at, complete: d.complete, roots: d.roots, days: ["timeline-2026-10-01.json"], pending_cloud: over.pending_cloud, pending_files: over.pending_files }, KEY);
    return f;
  };
  const both = await boot({ file: withIndex({ complete: false, pending_cloud: 12, pending_files: 3 }) });
  assert.match(both.app(), /^<p class="warn behind" role="status">▲ Still processing: 15 session logs not read yet \(12 in the cloud, 3 on this machine\)\. Numbers such as “Cloud, inferred” may shift until they are\.<\/p><div class="slicer">/);
  const cloud = await boot({ file: withIndex({ complete: false, pending_cloud: 1 }) });
  assert.match(cloud.app(), /^<p class="warn behind" role="status">▲ Still processing: 1 session log not read yet \(1 in the cloud\)\. /);
  const local = await boot({ file: withIndex({ complete: false, pending_cloud: 0, pending_files: 2 }) });
  assert.match(local.app(), /^<p class="warn behind" role="status">▲ Still processing: 2 session logs not read yet \(2 on this machine\)\. /);
  // Caught up: the page opens with its controls, and the words are nowhere on it.
  for (const over of [{ complete: true, pending_cloud: 0, pending_files: 0 }, { complete: true }]) {
    const done = await boot({ file: withIndex(over) });
    assert.match(done.app(), /^<div class="slicer">/);
    assert.doesNotMatch(done.app(), /Still processing|not read yet|class="warn behind"/);
  }
  assert.doesNotMatch((await boot({ file: files({ complete: true }) })).app(), /Still processing/);
  // A count that is not a number is refused.
  assert.match((await boot({ file: withIndex({ complete: false, pending_cloud: 1, pending_files: "3" }) })).app(), /timeline\.json is malformed: pending_files/);
});

// ---------- Claude Duet's weekly credit ----------

const CREDIT = { start: Date.parse("2026-11-24T05:00:00Z") / 1000, reset: Date.parse("2026-11-30T17:00:00Z") / 1000, until: Date.parse("2027-01-09T08:00:00Z") / 1000, hide_after: Date.parse("2027-01-01T05:00:00Z") / 1000, weekly_usd: 500 };
const weekFrom = (iso) => { const start = Date.parse(iso) / 1000; return { start, end: start + 7 * 86400 }; };
// A week holding one plan row (2 points) and one Duet row; `usd` is what the collector marks on a row the credit paid.
function duetDoc(week, usd) {
  const t = week.start + H;
  const duet = row(t + 300, 6);
  duet[1] = 1;
  if (usd != null) duet.push([], "", "", 0, 0, usd);   // places 14 to 19
  return doc({
    meter: [[t, 0, 0, week.end], [t + H, 2, 0, week.end]],
    sessions: [doc().sessions[0], { id: "duet1", title: "Sample Duet work", surface: "duet", kind: "Claude Duet", root: "cloud", prs: [], project: null }],
    rows: [row(t + 300, 2), duet], duet_credit: CREDIT,
  });
}
const duetState = (p, d, week, now) => plain(p.run(`(() => { const { d, week, now } = input, list = entries(d), split = infer(d, list);
  const m = weekModel(d, list.concat(split.extra, split.traced), week, split);
  return { scale: m.scale, estimated: m.estimated, shown: duetWeek(d, week, now), block: duetBlock(duetWeek(d, week, now)), checked: !!validate(d) }; })()`, { d, week, now }));

test("Duet credit: a week before the start counts Duet against the plan and shows no dollars", async () => {
  const p = await boot({ file: seal(doc()) });
  const week = weekFrom("2026-11-16T17:00:00Z");
  const s = duetState(p, duetDoc(week, null), week, week.end + H);
  assert.equal(s.estimated, 8);
  assert.equal(s.scale, 0.25);
  assert.equal(s.shown, null);
});

test("Duet credit: the week the credit began in shows what it paid since then, by the Monday reset weeks", async () => {
  const p = await boot({ file: seal(doc()) });
  const week = weekFrom("2026-11-23T17:00:00Z"), d = duetDoc(week, 3);
  d.rows[1][0] = CREDIT.start + H;
  const s = duetState(p, d, week, week.end + H);
  assert.equal(s.shown.spent, 3);
  assert.equal(s.estimated, 2);
});

test("Duet credit: during the credit, covered Duet is out of the plan figures and the scale, and shown in dollars", async () => {
  const p = await boot({ file: seal(doc()) });
  const week = weekFrom("2026-11-30T17:00:00Z");
  const s = duetState(p, duetDoc(week, 12.5), week, week.start + 2 * 86400);
  assert.equal(s.estimated, 2);
  assert.equal(s.scale, 1);
  assert.equal(s.shown.spent, 12.5);
  assert.equal(s.shown.work[0].session.title, "Sample Duet work");
  assert.match(s.block, /≈<b>\$12\.50<\/b> of \$500\.00/);
  assert.match(s.block, /estimate/);
});

test("Duet credit: after the hide date the running week shows no block, past credit weeks still do", async () => {
  const p = await boot({ file: seal(doc()) });
  const running = weekFrom("2027-01-04T17:00:00Z"), now = running.start + 86400;
  const live = duetState(p, duetDoc(running, 7), running, now);
  assert.equal(live.shown, null);
  assert.equal(live.estimated, 2, "still no part of the plan figures");
  const past = weekFrom("2026-12-07T17:00:00Z");
  const old = duetState(p, duetDoc(past, 7), past, now);
  assert.equal(old.shown.spent, 7);
  assert.equal(old.estimated, 2);
  assert.equal(old.scale, 1);
});

test("Duet credit: a week after January 8 is drawn as before the credit", async () => {
  const p = await boot({ file: seal(doc()) });
  const week = weekFrom("2027-01-11T17:00:00Z");
  const s = duetState(p, duetDoc(week, null), week, week.end + H);
  assert.equal(s.shown, null);
  assert.equal(s.estimated, 8);
});

test("Duet credit: the total is of the credit's own week, even when the meter's week is shifted", async () => {
  const p = await boot({ file: seal(doc()) });
  const week = weekFrom("2026-12-07T17:00:00Z");
  const d = duetDoc(week, 7), next = d.rows[1].slice();
  next[0] = week.end + H;   // in the following credit week, yet inside a meter week that resets a day later
  d.rows.push(next);
  const shifted = { start: week.start + 86400, end: week.end + 86400 };
  d.rows[1][0] = shifted.start + H;
  assert.equal(plain(p.run("duetWeek(input.d, input.shifted, input.shifted.end)", { d, shifted })).spent, 7);
});

test("Duet credit: the five largest pieces of Duet work are listed and the rest open under them; none is in a slice", async () => {
  const p = await boot({ file: seal(doc()) });
  const week = weekFrom("2026-11-30T17:00:00Z"), d = duetDoc(week, 1);
  const base = d.sessions[1];
  d.sessions = [d.sessions[0], ...Array.from({ length: 7 }, (_, i) => ({ ...base, id: "duet" + i, key: "d" + i, title: "Duet task " + i }))];
  d.rows = [d.rows[0], ...d.sessions.slice(1).map((_, i) => { const r = d.rows[1].slice(); r[1] = i + 1; r[19] = i + 1; return r; })];
  const s = duetState(p, d, week, week.start + 2 * 86400);
  assert.equal(s.shown.spent, 28);
  const listed = (html) => [...html.matchAll(/<li>(Duet task \d)/g)].map((m) => m[1]);
  assert.deepEqual(listed(s.block), ["Duet task 6", "Duet task 5", "Duet task 4", "Duet task 3", "Duet task 2", "Duet task 1", "Duet task 0"]);
  assert.match(s.block, /<details class="more"><summary data-duet="1">2 smaller<\/summary><ul><li>Duet task 1/);
  assert.match(plain(p.run("duetBlock(duetWeek(input.d, input.week, input.now), true)", { d, week, now: week.start + 2 * 86400 })), /<details class="more" open>/);
  // Five or fewer have nothing to open.
  d.sessions.length = 6; d.rows.length = 6;
  assert.doesNotMatch(duetState(p, d, week, week.start + 2 * 86400).block, /<details/);
  // What the credit paid for is in dollars, never in a slice of the meter.
  assert.deepEqual(plain(p.run("[...new Set(entries(input).map((e) => keyOf(e, 'session')))]", d)), ["session:abc"]);
});

test("Duet credit: opening the rest of the list is kept across redraws, apart from About these numbers", async () => {
  const p = await boot({ file: seal(doc()) });
  // The browser toggles the details itself; the click says what it was before.
  const toggle = (dataset, open) => (p.listeners["doc:click"] || p.listeners.click)({ target: { closest: () => ({ dataset, matches: (q) => q === "summary", parentElement: { open } }) } });
  toggle({ duet: "1" }, false);
  assert.equal(p.run("state.duetAll"), true);
  assert.notEqual(p.run("state.about"), true);
  toggle({ about: "1" }, false);
  assert.equal(p.run("state.about"), true);
  toggle({ duet: "1" }, true);
  assert.equal(p.run("state.duetAll"), false);
  assert.equal(p.run("state.about"), true);
});

test("Duet credit: a covered span is not traced into the meter, and bad amounts are refused", async () => {
  const p = await boot({ file: seal(doc()) });
  const kept = [{ t: T, points: 3 }];
  const gap = [T - 600, T, 0, 2, 1, 1, 1, 1];
  const traced = (g) => plain(p.run("trace(input.d, input.kept).traced.length", { d: doc({ gaps: [g], duet_credit: CREDIT }), kept }));
  assert.equal(traced(gap), 1);
  assert.equal(traced([...gap, 4.2]), 0);
  for (const bad of [doc({ gaps: [[...gap, "<b>"]] }), doc({ rows: [[...row(T, 1), 0, 0, -1]] }), doc({ duet_credit: { ...CREDIT, weekly_usd: "500" } })])
    assert.throws(() => p.run("validate(input)", bad), /timeline\.json is malformed/);
});

test("Duet credit: the index carries the credit through to the drawn page", async () => {
  const week = { start: RESET - 7 * 86400, end: RESET };
  const d = duetDoc(week, 12.5);
  d.meter = [[T - 2 * H, 10, 1, RESET], [T - H, 12, 1, RESET]];
  for (const r of d.rows) r[0] = T - 2 * H + 300;
  d.duet_credit = { start: week.start, reset: week.start, until: RESET + 7 * 86400, hide_after: RESET + 7 * 86400, weekly_usd: 500 };
  const files = seal(d);
  files["timeline.json"] = sealOne({ schema: 1, index: true, generated_at: d.generated_at, complete: true, roots: d.roots, days: ["timeline-2026-10-01.json"], duet_credit: d.duet_credit }, KEY);
  const p = await boot({ file: files });
  assert.match(p.app(), /Claude Duet credit/);
  assert.match(p.app(), /≈<b>\$12\.50<\/b> of \$500\.00/);
  assert.match(p.app(), /Sample Duet work/);
});

test("Duet credit: Duet's own reading calibrates the week's figure, is said beside it, and is drawn as a dot", async () => {
  const p = await boot({ file: seal(doc()) });
  const week = weekFrom("2026-11-30T17:00:00Z"), d = duetDoc(week, 100);
  const at = week.start + 2 * H;
  d.duet_credit = { ...CREDIT, readings: [[at, 125, 100]], ratios: [[week.start, 1.25, at]] };
  const s = duetState(p, d, week, week.start + 2 * 86400);
  assert.equal(s.shown.spent, 100);
  assert.equal(s.shown.calibrated, 125);
  assert.equal(s.shown.official.used, 125);
  assert.equal(s.estimated, 2, "the plan figures are unchanged");
  assert.match(s.block, /≈<b>\$125\.00<\/b> of \$500\.00/);
  assert.match(s.block, /Duet said <b>\$125\.00<\/b> used/);
  assert.match(s.block, /came to 80\.0% of Duet’s figure, so this week’s estimate is scaled up by 25\.0%/);
  assert.match(s.block, /<svg class="duetline"[^]*<circle class="said"/);
  // The next week has no reading and keeps the ratio, saying so.
  const next = weekFrom("2026-12-07T17:00:00Z"), n = duetDoc(next, 40);
  n.duet_credit = d.duet_credit;
  const later = duetState(p, n, next, next.start + 86400);
  assert.equal(later.shown.calibrated, 50);
  assert.equal(later.shown.official, null);
  assert.match(later.block, /Scaled up by 25\.0%, as Duet’s own figure was on/);
  // A reading from later than now is not shown yet.
  assert.equal(duetState(p, d, week, at - 1).shown.official, null);
  for (const bad of [{ readings: [[at, 1]] }, { ratios: [[week.start, 0, at]] }, { readings: "x" }])
    assert.throws(() => p.run("validate(input)", { ...d, duet_credit: { ...CREDIT, ...bad } }), /malformed: duet_credit readings/);
});

// A sealed week two weeks back, listed by the index and served from the second gist.
const OLD = T - 14 * 86400, OLD_NAME = "block-2026-09-14-0123456789abcdef.json", ARCHIVE_GIST = "b".repeat(32);
function sealedGist(old, over = {}) {
  const files = seal(doc());
  files["timeline.json"] = sealOne({ schema: 1, index: true, generated_at: doc().generated_at, from: T - 5 * 86400, complete: true, roots: [{ name: "windows", ok: true }], days: ["timeline-2026-10-01.json"],
    archive: { owner: "example", gist: ARCHIVE_GIST, blocks: [{ from: Date.parse("2026-09-14T00:00:00Z") / 1000, name: OLD_NAME, resets: [] }], ...over } }, KEY);
  files[OLD_NAME] = sealOne(old, KEY);
  return files;
}
const oldWeek = () => doc({ meter: [], rows: [row(OLD, 3)] });

test("a sealed week is fetched only when someone goes back to it, once, from the second gist", async () => {
  const p = await boot({ file: sealedGist(oldWeek()) });
  assert.equal(p.fetched.length, 1);
  assert.ok(p.run("state.weeks.length") >= 3, "weeks reach back to the first sealed one");
  const at = p.run("state.weeks.findIndex((w) => input >= w.start && input < w.end)", OLD);
  await p.run("goTo(input)", at);
  assert.equal(p.fetched.at(-1), `https://gist.githubusercontent.com/example/${ARCHIVE_GIST}/raw/${OLD_NAME}`);
  assert.equal(p.run("state.week"), at);
  assert.equal(p.run("state.model.used"), null);
  assert.equal(p.run("state.model.scale"), 1);
  assert.equal(p.run("state.model.climb.reduce((a, e) => a + e.points, 0)"), 3);
  assert.match(p.app(), /No meter readings from this week/);
  const count = p.fetched.length;
  await p.run("goTo(state.weeks.length - 1)");
  await p.run("goTo(input)", at);
  assert.equal(p.fetched.length, count);
});

test("an archive that names anything but its own sealed files is refused", async () => {
  for (const over of [{ owner: "../x" }, { gist: "not-a-gist" }, { blocks: [{ from: 0, name: "../usage.json", resets: [] }] }]) {
    const p = await boot({ file: sealedGist(oldWeek(), over) });
    assert.match(p.app(), /timeline\.json is malformed: archive/);
    assert.equal(p.fetched.length, 1);
  }
});

test("the breakdown tool opens a gist with the page's own open() and reads its timeline", () => {
  const dir = fs.mkdtempSync(fileURLToPath(new URL("../.tmp-explain-", import.meta.url)));
  try {
    const files = Object.fromEntries(Object.entries(seal(doc())).map(([name, content]) => [name, { content }]));
    const gist = dir + "/gist.json";
    fs.writeFileSync(gist, JSON.stringify({ files }));
    const tool = fileURLToPath(new URL("../tools/explain-inferred.mjs", import.meta.url));
    const r = spawnSync(process.execPath, [tool, "--gist", gist], { env: { ...process.env, AI_USAGE_KEY: KEY }, encoding: "utf8" });
    assert.equal(r.status, 0, r.stderr);
    const out = JSON.parse(r.stdout);
    assert.ok(out.week.start && typeof out.split.meter_rise === "number");
    assert.equal(typeof out.near.cloud_traces, "number");
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

// A week that has left the daily files: the tool reads it from the collector's own folder of sealed weeks, by the
// day it begins, and says what an eval harness's calls come to in it without naming a run.
test("the breakdown tool reads a sealed week from the collector's folder and counts its eval runs", () => {
  const dir = fs.mkdtempSync(fileURLToPath(new URL("../.tmp-explain-sealed-", import.meta.url)));
  try {
    const from = Date.parse("2026-09-14T00:00:00Z") / 1000, reset = Date.parse("2026-09-21T16:00:00Z") / 1000, at = from + 2 * 86400;
    // The third row was priced from what its calls cost: place 20 holds the dollars.
    const sealed = doc({ from, meter: [[at - H, 10, 1, reset], [at + H, 16, 1, reset]],
      agents: [{ id: "h0", type: "judge", desc: "judge sample-run-1", harness: true }],
      rows: [row(at, 2), row(at + 300, 1.5, { agent: 0 }), [...row(at + 600, 0.5, { agent: 0 }), null, null, null, null, null, null, 6.175]] });
    const plain = dir + "/plain.json", archive = dir + "/archive";
    fs.mkdirSync(archive);
    fs.writeFileSync(plain, JSON.stringify(doc({ from: T - 5 * 86400 })));
    fs.writeFileSync(archive + "/block-2026-09-14.json", JSON.stringify(sealed));
    fs.writeFileSync(archive + "/raw-2026-09-14.json", "not a sealed week");
    const tool = fileURLToPath(new URL("../tools/explain-inferred.mjs", import.meta.url));
    const r = spawnSync(process.execPath, [tool, "--doc", plain, "--archive", archive, "--week", "2026-09-14"], { encoding: "utf8" });
    assert.equal(r.status, 0, r.stderr);
    const out = JSON.parse(r.stdout);
    assert.deepEqual([out.week.start, out.week.end], ["2026-09-14T16:00:00.000Z", "2026-09-21T16:00:00.000Z"]);
    assert.equal(out.split.meter_rise, 6);
    assert.equal(out.split.logged_estimate, 4);
    assert.deepEqual(out.eval_runs, { rows: 2, calls: 2, points_at_weights: 2, from_dollars: { rows: 1, points_at_weights: 0.5 }, points_on_page: 2 });
    assert.doesNotMatch(r.stdout, /sample-run-1|Sample work/);
    // Without the folder there is no such week to read.
    const bare = spawnSync(process.execPath, [tool, "--doc", plain, "--week", "2026-09-14"], { encoding: "utf8" });
    assert.notEqual(bare.status, 0);
    assert.match(bare.stderr, /No such week/);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("the Duet breakdown tool totals a credit week at list prices and compares it with what Duet said", () => {
  const dir = fs.mkdtempSync(fileURLToPath(new URL("../.tmp-explain-duet-", import.meta.url)));
  try {
    const week = weekFrom("2026-11-30T17:00:00Z"), d = duetDoc(week, 100);
    d.models = ["claude-opus-5-5"];
    d.rows[1][3] = 0; d.rows[1].splice(6, 5, 0, 0, 0, 0, 5000000);   // $100 of Opus output
    d.generated_at = new Date((week.start + 2 * 86400) * 1000).toISOString();
    d.gaps = [[week.start + 3 * H, week.start + 3 * H + 60, 1, 1, 0, 1000000, 0, 0]];   // 1M cache writes: $5 at 5 minutes, $8 at 1 hour
    const plain = dir + "/plain.json";
    fs.writeFileSync(plain, JSON.stringify(d));
    const tool = fileURLToPath(new URL("../tools/explain-duet.mjs", import.meta.url));
    const r = spawnSync(process.execPath, [tool, "--doc", plain, "--said", "125", "--at", new Date((week.start + 2 * H) * 1000).toISOString()], { encoding: "utf8" });
    assert.equal(r.status, 0, r.stderr);
    const out = JSON.parse(r.stdout);
    assert.equal(out.duet_sessions, 1);
    assert.deepEqual(out.estimate_usd, { total: 105, logged_rows: 100, service_spans: 5, service_spans_if_1h_writes: 8, covered_by_credit: 100 });
    assert.deepEqual(out.said, { at: new Date((week.start + 2 * H) * 1000).toISOString(), duet_used: 125, estimate_then: 100, gap: 25, ratio: 1.25 });
    assert.doesNotMatch(r.stdout, /Sample Duet work/);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("the kit exporter writes clean stretches of everyday use as segments the measuring kit can fit", () => {
  const dir = fs.mkdtempSync(fileURLToPath(new URL("../.tmp-kit-", import.meta.url)));
  try {
    const weights = JSON.parse(fs.readFileSync(new URL("../collector/timeline-weights.json", import.meta.url), "utf8"));
    const w = weights.models["claude-opus-5-5"];
    const start = RESET - 3 * 86400, B = 300, M = 60;
    const rows = [], meter = [];
    let used = 20;
    for (let k = 0; k < 48; k++) {
      const t = start + k * B, tokens = [1000, 20000, 0, 400000, 3000];
      const points = (tokens[0] * w.input.point + tokens[1] * w.cache_write_5m.point + tokens[3] * w.cache_read.point + tokens[4] * w.output.point) / 1e6;
      rows.push([t, 0, -1, 0, 0, 2, ...tokens, points, 0.1, []]);
      used += points;
      if (k % 3 === 2) meter.push([t + B, Math.floor(used * 100) / 100, null, RESET]);
    }
    // A cloud session's trace two hours in: the readings around it hold use no log here explains.
    const cloud = [["thread", [start + 2 * H], [], null, null]];
    const plainDoc = dir + "/doc.json", out = dir + "/run";
    fs.writeFileSync(plainDoc, JSON.stringify(doc({ meter, rows, cloud })));
    const tool = fileURLToPath(new URL("../tools/export-kit-run.mjs", import.meta.url));
    const r = spawnSync(process.execPath, [tool, "--doc", plainDoc, "--out", out], { encoding: "utf8" });
    assert.equal(r.status, 0, r.stderr);
    const summary = JSON.parse(r.stdout);
    assert.equal(summary.segments, 2);
    const read = (f) => fs.readFileSync(`${out}/${f}`, "utf8").trim().split("\n").map((l) => JSON.parse(l));
    const calls = read("calls.jsonl"), readings = read("readings.jsonl");
    const near = (iso) => Math.abs(Date.parse(iso) / 1000 - (start + 2 * H)) < 900;
    assert.ok(readings.every((x) => !near(x.at) && x.reader === "usage_endpoint" && x.meter === "all_models"));
    assert.deepEqual([...new Set(readings.map((x) => x.segment))], ["s1", "s2"]);
    assert.ok(calls.every((c) => c.model === "claude-opus-5-5" && Date.parse(c.ended) - Date.parse(c.started) === B * 1000 && ["s1", "s2"].includes(c.segment)));
    assert.equal(calls[0].tokens.cache_read, 400000);
    const spec = JSON.parse(fs.readFileSync(`${out}/fit-spec.json`, "utf8"));
    assert.equal(spec.charge, "bounds");
    assert.equal(spec.prior, weights.id);
    assert.deepEqual(spec.free.map((e) => e.name), ["opus.output", "opus.cache_read", "opus.cache_write_5m"]);
    // Use on Claude 5.6 is fitted too, under names of its own, not held at the table.
    fs.writeFileSync(plainDoc, JSON.stringify({ ...doc({ meter, rows, cloud }), models: ["claude-opus-5-6", ...doc({}).models.slice(1)] }));
    const newer = spawnSync(process.execPath, [tool, "--doc", plainDoc, "--out", `${dir}/newer`], { encoding: "utf8" });
    assert.equal(newer.status, 0, newer.stderr);
    const spec56 = JSON.parse(fs.readFileSync(`${dir}/newer/fit-spec.json`, "utf8"));
    assert.deepEqual(spec56.free.map((e) => `${e.name} ${e.model}`), ["output", "cache_read", "cache_write_5m"].map((k) => `opus-5-6.${k} claude-opus-5-6`));
    assert.deepEqual(spec56.fixed, []);
    // Nothing in the run names a session, a title or a repository.
    const all = fs.readdirSync(out).map((f) => fs.readFileSync(`${out}/${f}`, "utf8")).join("");
    assert.ok(!/Sample work|sample-repo|abc/.test(all));
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("the kit exporter leaves out the span of a skills-evals run billed to the plan, but not one billed to an API key", () => {
  const dir = fs.mkdtempSync(fileURLToPath(new URL("../.tmp-kit-", import.meta.url)));
  try {
    const weights = JSON.parse(fs.readFileSync(new URL("../collector/timeline-weights.json", import.meta.url), "utf8"));
    const w = weights.models["claude-opus-5-5"];
    const start = RESET - 3 * 86400, B = 300;
    const rows = [], meter = [];
    let used = 20;
    for (let k = 0; k < 48; k++) {
      const t = start + k * B, tokens = [1000, 20000, 0, 400000, 3000];
      const points = (tokens[0] * w.input.point + tokens[1] * w.cache_write_5m.point + tokens[3] * w.cache_read.point + tokens[4] * w.output.point) / 1e6;
      rows.push([t, 0, -1, 0, 0, 2, ...tokens, points, 0.1, []]);
      used += points;
      if (k % 3 === 2) meter.push([t + B, Math.floor(used * 100) / 100, null, RESET]);
    }
    const plainDoc = dir + "/doc.json", evals = dir + "/evals";
    fs.writeFileSync(plainDoc, JSON.stringify(doc({ meter, rows, cloud: [] })));
    const put = (name, run, from, to) => {
      fs.mkdirSync(`${evals}/${name}/arm`, { recursive: true });
      fs.writeFileSync(`${evals}/${name}/arm/summary.json`, JSON.stringify({ run, usage: { started_at: new Date(from * 1000).toISOString(), ended_at: new Date(to * 1000).toISOString() } }));
    };
    // Two hours in, a run on the plan; an hour in, one billed to an API key; and a file that is not JSON.
    put("plan", { billing: "subscription", location: "cloud" }, start + 2 * H, start + 2 * H + 600);
    put("api", { billing: "api", location: "local" }, start + H, start + H + 600);
    fs.mkdirSync(`${evals}/broken`, { recursive: true });
    fs.writeFileSync(`${evals}/broken/summary.json`, "{");
    const tool = fileURLToPath(new URL("../tools/export-kit-run.mjs", import.meta.url));
    const run = (...extra) => {
      const out = `${dir}/run${extra.length}`;
      const r = spawnSync(process.execPath, [tool, "--doc", plainDoc, "--out", out, ...extra], { encoding: "utf8" });
      assert.equal(r.status, 0, r.stderr);
      const readings = fs.readFileSync(`${out}/readings.jsonl`, "utf8").trim().split("\n").map((l) => JSON.parse(l));
      return { summary: JSON.parse(r.stdout), readings };
    };
    const without = run();
    assert.equal(without.summary.segments, 1);
    assert.equal(without.summary.eval_runs_left_out, undefined);
    const withEvals = run("--evals", evals);
    assert.equal(withEvals.summary.segments, 2);
    assert.equal(withEvals.summary.eval_runs_left_out, 1);
    const inside = (iso, a, b) => { const t = Date.parse(iso) / 1000; return t > a - 900 && t < b + 900; };
    assert.ok(withEvals.readings.every((x) => !inside(x.at, start + 2 * H, start + 2 * H + 600)));
    assert.ok(withEvals.readings.some((x) => inside(x.at, start + H, start + H + 600)));
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("the week can be sliced by whether the guidance loaded, its version and when it was published", async () => {
  const base = doc().sessions[0];
  const d = doc({ sessions: [{ ...base, guide: "current", guide_v: "bbbb2222", guide_at: T - 3 * 86400 }, { ...base, id: "def", guide: "installed", guide_v: "aaaa1111", guide_at: T - 9 * 86400 },
    { ...base, id: "ghi", guide: "missing" }, { ...base, id: "jkl" }],
    rows: [0, 1, 2, 3].map((i) => { const r = row(T - 2 * H + 300 * (i + 1), 1); r[1] = i; return r; }) });
  const p = await boot({ file: seal(d) });
  const of = (dim) => plain(p.run(`state.all.filter((e) => !e.inferred).map((e) => keyOf(e, ${JSON.stringify(dim)}))`));
  assert.deepEqual(of("guide"), ["Full", "Full", "Missing", "Not recorded"]);
  assert.deepEqual(of("gver"), ["bbbb2222", "aaaa1111", "No version loaded", "Not recorded"]);
  assert.deepEqual(of("gpub"), ["pub:" + (T - 3 * 86400), "pub:" + (T - 9 * 86400), "No version loaded", "Not recorded"]);
  const labels = (dim) => plain(p.run(`groups(${JSON.stringify(dim)}, state.all).filter((g) => !g.hatch).map((g) => g.label)`));
  assert.deepEqual(labels("guide"), ["Full", "Missing", "Not recorded"]);
  // The guidance test's shorter file is a version of its own; an install nobody saw load names no version.
  assert.deepEqual(plain(p.run(`["loaded", "trimmed", "unconfirmed", "partial", "stub"].map((guide) => [guideName({ guide }), guideVersion({ guide })])`)),
    [["Full", "Not recorded"], ["Trimmed test file", "Not recorded"], ["Installed, load not seen", "Not recorded"], ["Partial", "No version loaded"], ["Repo stub only", "No version loaded"]]);
  assert.deepEqual(labels("gver"), ["aaaa1111", "bbbb2222", "No version loaded", "Not recorded"]);
  assert.match(labels("gpub")[0], /^Sep 25, 2026, 8:00\sAM$/);
  // Two groups that name nothing are told apart by color, not one gray; a lone one stays gray.
  const colors = (dim) => plain(p.run(`groups(${JSON.stringify(dim)}, state.all).filter((g) => !g.hatch).map((g) => [g.label, g.color])`));
  const bare = colors("gver").filter(([l]) => l === "No version loaded" || l === "Not recorded").map(([, c]) => c);
  assert.equal(new Set(bare).size, 2);
  assert.ok(bare.every((c) => c !== "var(--other)"));
  assert.equal(colors("guide").find(([l]) => l === "Not recorded")[1], "var(--other)");
  click(p, { dim: "gver" });
  assert.match(p.app(), /aaaa1111/);
  assert.throws(() => p.run("validate(input)", { ...d, sessions: [{ ...base, guide_at: "x" }] }), /malformed/);
});

// ---------- Links to the work ----------
const LINKED = "session_01AbcdefGhijKlmn", CHAN = "chan_01AbcdefGhijKlmn";
test("links: a piece of work links only to an address the service itself gives, from an id of the right shape", async () => {
  const p = await boot({ file: seal(doc()) });
  const link = (s) => plain(p.run("linkOf(input)", s));
  const cloud = { id: "x", surface: "cloud", root: "cloud", prs: [] }, duet = { ...cloud, surface: "duet", kind: "Claude Duet" };
  assert.deepEqual(link({ ...cloud, kind: "Claude Code", link: LINKED }), { href: "https://claude.ai/code/" + LINKED, where: "Claude Code" });
  // A project thread, a routine's run, and a terminal session bridged by Remote Control open the same way.
  assert.equal(link({ ...cloud, kind: "Project thread", link: LINKED }).href, "https://claude.ai/code/" + LINKED);
  assert.equal(link({ ...cloud, kind: "Routine", link: LINKED }).href, "https://claude.ai/code/" + LINKED);
  assert.equal(link({ id: "y", surface: "cli", root: "wsl", prs: [], link: LINKED }).href, "https://claude.ai/code/" + LINKED);
  // Duet's work opens at its channel, never at a session address; its main chat at Duet's own page.
  assert.deepEqual(link({ ...duet, project: "code", channel: CHAN, link: LINKED }), { href: "https://claude.ai/messages/" + CHAN, where: "Duet’s “code” channel" });
  assert.equal(link({ ...duet, project: "Claude", channel: CHAN }).href, "https://claude.ai/messages");
  for (const s of [{ ...duet, link: LINKED }, { ...cloud, kind: "Cowork", link: LINKED }, { id: "z", surface: "cowork", root: "cowork", prs: [], link: LINKED },
    { id: "t", surface: "cli", root: "wsl", prs: [] }, { ...cloud, link: "session_01Abc/../x" }, { ...cloud, link: "javascript:alert(1)" },
    { ...cloud, link: "cse_01AbcdefGhijKlmn" }, { ...duet, channel: "chan_01Abc?x=1" }, { ...duet, channel: 5 }])
    assert.equal(link(s), null, JSON.stringify(s));
  // The document may carry the ids or not, and nothing else in their place.
  assert.ok(p.run("validate(input)", doc({ sessions: [{ ...doc().sessions[0], link: LINKED, channel: CHAN }] })));
  assert.throws(() => p.run("validate(input)", doc({ sessions: [{ ...doc().sessions[0], link: 5 }] })), /malformed: sessions\[0\]/);
});

const linkedDoc = () => {
  const t = T - 2 * H + 300, evil = '"><img src=x onerror=1>';
  return doc({
    sessions: [{ id: "c1", key: "kc1", title: "Cloud work " + evil, surface: "cloud", kind: "Claude Code", root: "cloud", prs: [], link: LINKED },
      { id: "l1", key: "kl1", title: "Terminal work", surface: "cli", root: "wsl", prs: [] }],
    rows: [row(t, 3), Object.assign(row(t + 300, 2), { 1: 1 }), row(t + 1200, 1)],
  });
};
const hrefs = (html) => [...html.matchAll(/<a class="(go|open)" href="([^"]*)"/g)].map((m) => m[1] + " " + m[2]);

test("links: Totals, the filters, the details and the idle list each lead to the session's own page", async () => {
  const p = await boot({ file: seal(linkedDoc()) });
  const go = "go https://claude.ai/code/" + LINKED, open = "open https://claude.ai/code/" + LINKED;
  // Totals, by Session: the line that is the cloud session ends in its link, nested lines too.
  p.run("setOrder(['session']); render()");
  assert.match(p.app(), new RegExp(`data-only="session:kc1"[^]*?</button><a class="go" href="https://claude.ai/code/${LINKED}"`));
  p.run("setOrder(['model', 'session']); state.opened.add(lineId('w', [['model', 'opus-5-5']])); render()");
  assert.ok(hrefs(p.run("totals(state.model.list, 'w', 'week')")).includes(go));
  assert.equal(hrefs(p.run("totals(state.model.list, 'w', 'week')")).length, 1, "a line of a model, which is many sessions, has none");
  // The filters: when what is shown is one session, however it was picked, the bar opens it.
  p.run("setOrder(['session']); render()");
  click(p, { only: "session:kc1" });
  assert.ok(hrefs(p.run("filterBar()")).includes(open));
  click(p, { only: "session:kl1" });
  assert.deepEqual(hrefs(p.run("filterBar()")), [], "the terminal session has no address");
  p.run("state.filters = { model: 'opus-5-5' }");
  assert.deepEqual(hrefs(p.run("filterBar()")), [], "two sessions are shown");
  // The details card of a call, and the idle list.
  assert.ok(hrefs(p.run("card(state.all.find((e) => e.session?.id === 'c1'))")).includes(open));
  assert.deepEqual(hrefs(p.run("card(state.all.find((e) => e.session?.id === 'l1'))")), []);
  // A session idle in a stretch, with calls before and after it, is listed with its link.
  const idle = p.run("maybe(state.model, input + 600, input + 900)", T - 2 * H + 300);
  assert.match(idle, /idle: calls before and after/);
  assert.deepEqual(hrefs(idle), [open]);
  // Names are escaped wherever a link carries them.
  for (const html of [p.run("card(state.all.find((e) => e.session?.id === 'c1'))")]) assert.doesNotMatch(html, /<img/);
});

test("links: the Duet credit list opens each piece of Duet work at its channel", async () => {
  const p = await boot({ file: seal(doc()) });
  const week = weekFrom("2026-11-30T17:00:00Z"), d = duetDoc(week, 1);
  Object.assign(d.sessions[1], { project: "code", channel: CHAN, link: LINKED });
  const block = duetState(p, d, week, week.start + 2 * 86400).block;
  assert.deepEqual(hrefs(block), ["go https://claude.ai/messages/" + CHAN]);
  assert.match(block, /aria-label="Open “Sample Duet work” in Duet’s “code” channel"/);
});

test("the re-fit script checks what it needs before it builds or reads anything", () => {
  const script = fileURLToPath(new URL("../tools/refit-weights.sh", import.meta.url));
  assert.equal(spawnSync("bash", ["-n", script]).status, 0);
  const run = (argv, env = {}) => spawnSync("bash", [script, ...argv], { encoding: "utf8", env: { PATH: process.env.PATH, ...env } });
  let r = run([]);
  assert.equal(r.status, 2);
  assert.match(r.stderr, /--gist-id <id> or --gist <file>/);
  r = run(["--gist", "x.json"]);
  assert.equal(r.status, 2);
  assert.match(r.stderr, /AI_USAGE_KEY/);
  r = run(["--gist", "x.json", "--estimator", "/nonexistent"], { AI_USAGE_KEY: "k" });
  assert.equal(r.status, 2);
  assert.match(r.stderr, /no claude-plan-usage-estimator clone/);
});

test("shell scripts stay LF on every checkout, since bash rejects CRLF", () => {
  const root = fileURLToPath(new URL("..", import.meta.url));
  const r = spawnSync("git", ["check-attr", "eol", "--", "tools/refit-weights.sh"], { cwd: root, encoding: "utf8" });
  assert.equal(r.status, 0);
  assert.match(r.stdout, /: eol: lf\s*$/);
});

test("a run known from its saved stream is the surface Experiments, not an inferred group", async () => {
  const d = doc();
  d.sessions[0] = { id: "exp", title: "Sample experiment", surface: "experiment", entry: "sdk-cli", repo: null, root: "wsl", remote: false, prs: [] };
  const p = await boot({ file: seal(d) });
  assert.deepEqual(plain(p.run("[...new Set(state.all.filter((e) => !e.inferred).map((e) => surfaceLabel(keyOf(e, 'surface'))))]")), ["Experiments"]);
});

// An eval harness's calls keep no log: the collector reads them from each run's summary and files them under the session
// that ran them as agent entries marked `harness`, named by the summary's own word for the role. On the page they are a
// surface of their own, so a week's eval use reads apart from the experiments and from everything else.
test("an eval harness's calls are the surface Eval runs, in a color of its own, count with the session that ran them and say their role", async () => {
  const d = doc({
    sessions: [{ id: "cse1", title: "Sample eval session", surface: "cloud", kind: "Routine", repo: null, root: "cloud", remote: false, prs: [] }],
    agents: [{ id: "h0", type: "judge", desc: "judge sample-run-1", harness: true }, { id: "a1", type: "Explore", desc: "Sample search" }],
  });
  d.rows = [row(T - 2 * H + 300, 2), row(T - 2 * H + 300, 1, { agent: 0 }), row(T - 2 * H + 300, 1, { agent: 1 })];
  const p = await boot({ file: seal(d) });
  const by = (dim) => plain(p.run("state.all.filter((e) => !e.inferred).map((e) => surfaceLabel(keyOf(e, input)))", dim));
  assert.deepEqual(by("surface"), ["Routines", "Eval runs", "Subagents"]);
  assert.deepEqual(by("parent"), ["Routines", "Routines", "Routines"], "with their session, as subagents are");
  // The group stands after Experiments, last of the surfaces, and no other group of the slice wears its color.
  const made = plain(p.run("groups('surface', state.all)"));
  assert.deepEqual(made.filter((g) => !g.hatch).slice(-2).map((g) => [g.key, g.label, g.color]), [["experiment", "Experiments", "var(--c4)"], ["evals", "Eval runs", "var(--c9)"]]);
  assert.deepEqual(made.filter((g) => g.color === "var(--c9)").map((g) => g.key), ["evals"]);
  // Under Parent surface, where the page opens, they are their session's; Surface shows them alone.
  assert.doesNotMatch(p.app(), /data-only="evals"/);
  click(p, { dim: "surface" });
  const legend = p.app().match(/<div class="legend" role="group" aria-label="Show only">([\s\S]*?)<\/div>/)[1];
  assert.match(legend, /<button data-only="evals" aria-pressed="false" class="">(?:<span[^>]*><\/span>)?Eval runs<\/button>/);
  click(p, { only: "evals" });
  assert.match(p.app(), /data-drop="surface">Surface: Eval runs ✕<\/button>/);
  assert.deepEqual(plain(p.run("[...new Set(meterParts(state.model).map((e) => e.surface))]")), ["evals"]);
  click(p, { drop: "" });
  const card = p.run("card(state.all.find((e) => e.agent && e.agent.harness))");
  assert.match(card, /Routine · harness call/);
  assert.match(card, /judge of “Sample eval session”/);
  assert.match(card, /judge sample-run-1/);
  assert.match(card, /its run’s summary does not name what it tested/);
  assert.doesNotMatch(card, /subagent/);
  assert.match(p.run("card(state.all.find((e) => e.agent && !e.agent.harness))"), /Routine · subagent/);
});

// WCAG relative luminance and contrast, to hold the one new color to the 3:1 a filled mark needs on its surface.
const luminance = (hex) => [1, 3, 5].map((i) => parseInt(hex.slice(i, i + 2), 16) / 255).map((v) => (v <= 0.03928 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4))
  .reduce((t, v, i) => t + v * [0.2126, 0.7152, 0.0722][i], 0);
const contrast = (a, b) => { const [x, y] = [luminance(a), luminance(b)].sort((m, n) => n - m); return (x + 0.05) / (y + 0.05); };

// A legend chip and a Totals bar lie on the page, a chart and the table on the sheet: the color must hold on both.
test("the color of Eval runs is set for both themes, is no other group's, and holds 3:1 on both of a theme's surfaces", () => {
  const themes = [...html.matchAll(/--paper:(#[0-9a-f]{6});--sheet:(#[0-9a-f]{6});[^}]*?--c0:#[0-9a-f]{6};[^}\n]*--other:#[0-9a-f]{6};/g)]
    .map((m) => ({ paper: m[1], sheet: m[2], ...Object.fromEntries([...m[0].matchAll(/--(c\d|other):(#[0-9a-f]{6})/g)].map((x) => [x[1], x[2]])) }));
  assert.equal(themes.length, 2, "a light palette and a dark one");
  for (const t of themes) {
    assert.match(t.c9 || "", /^#[0-9a-f]{6}$/);
    assert.deepEqual(Object.entries(t).filter(([, v]) => v === t.c9).map(([k]) => k), ["c9"]);
    for (const surface of [t.paper, t.sheet]) assert.ok(contrast(t.c9, surface) >= 3, `${t.c9} on ${surface}: ${contrast(t.c9, surface).toFixed(2)}`);
  }
  assert.notEqual(themes[0].c9, themes[1].c9, "the dark theme has a step of its own");
});

// What a run tested and in which arm, as the collector took them from the run's summary.
const evalDoc = () => {
  const d = doc({
    sessions: [{ id: "cse1", title: "Sample eval session", surface: "cloud", kind: "Routine", repo: null, root: "cloud", remote: false, prs: [] }],
    agents: [
      { id: "h0", type: "agent", desc: "agent sample-run-1", harness: true, subject: "skill", target: "sample-skill", arm: "with-skill" },
      { id: "h1", type: "agent", desc: "agent sample-run-1", harness: true, subject: "skill", target: "sample-skill", arm: "baseline" },
      { id: "h2", type: "judge", desc: "judge sample-run-2", harness: true, subject: "guidance", target: "sample-section", arm: "with-section" },
      { id: "h3", type: "judge", desc: "judge sample-run-3", harness: true },
      { id: "h4", type: "judge", desc: "judge sample-run-4", harness: true, subject: "skill", target: "sample-skill" },
      { id: "a5", type: "Explore", desc: "Sample search" }],
  });
  const at = T - 2 * H + 300;
  d.rows = [row(at, 2), row(at, 0.5, { agent: 0 }), row(at, 1, { agent: 1 }), row(at, 0.75, { agent: 2 }), row(at, 0.25, { agent: 3 }), row(at, 0.125, { agent: 4 }), row(at, 0.375, { agent: 5 })];
  return d;
};
const BASELINE = "sample-skill · baseline", WITH = "sample-skill · with-skill", SECTION = "Guidance · sample-section · with-section", NO_ARM = "sample-skill · arm not recorded";
const UNNAMED_EVAL = "Eval run, target not recorded", NO_EVAL = "Not an eval run";

test("eval is a slice: each harness call stands by what its run tested and its arm, and all that is no eval run is one group", async () => {
  const p = await boot({ file: seal(evalDoc()) });
  // The session's own call and its subagent's are no eval run; a call whose summary names no target says so.
  assert.deepEqual(plain(p.run("state.all.filter((e) => !e.inferred).map((e) => keyOf(e, 'eval'))")), [NO_EVAL, WITH, BASELINE, SECTION, UNNAMED_EVAL, NO_ARM, NO_EVAL]);
  // By use among the runs, then the runs with no target, then everything else; then the inferred groups.
  const made = plain(p.run("groups('eval', state.all)"));
  assert.deepEqual(made.map((g) => g.key), [BASELINE, SECTION, WITH, NO_ARM, UNNAMED_EVAL, NO_EVAL, "~several", "~cloud", "~none"]);
  assert.deepEqual(made.slice(0, 6).map((g) => g.label), [BASELINE, SECTION, WITH, NO_ARM, UNNAMED_EVAL, NO_EVAL]);
  // Every run has a color of its own, the runs with no target too; the group that is no eval run is the largest by far
  // and is the neutral one.
  assert.equal(new Set(made.slice(0, 5).map((g) => g.color)).size, 5);
  assert.equal(made[5].color, "var(--other)");
  assert.deepEqual(plain(p.run("sortKeys('eval', input)", ["~none", NO_EVAL, UNNAMED_EVAL, WITH, "~cloud", BASELINE])), [BASELINE, WITH, UNNAMED_EVAL, NO_EVAL, "~cloud", "~none"]);
  // The chip comes right after Skill, and choosing it lists the groups in that order in the legend and the table.
  assert.match(p.app(), /<button data-dim="skill" aria-pressed="false">Skill<\/button><button data-dim="eval" aria-pressed="false">Eval<\/button><button data-dim="client"/);
  click(p, { dim: "eval" });
  assert.match(p.app(), /<button data-dim="eval" aria-pressed="true">Eval<\/button>/);
  const legend = p.app().match(/<div class="legend" role="group" aria-label="Show only">([\s\S]*?)<\/div>/)[1];
  const want = [BASELINE, SECTION, WITH, NO_ARM, UNNAMED_EVAL, NO_EVAL];
  assert.deepEqual([...legend.matchAll(/data-only="([^"]*)"/g)].map((m) => m[1]).filter((k) => !k.startsWith("~")), want);
  assert.deepEqual(plain(p.run("crossed(meterParts(state.model), 'eval', 'surface').down")).filter((k) => !k.startsWith("~")), want);
  // Totals read by use, largest first, so everything that is no eval run leads there.
  assert.deepEqual(outlineOf(p, false).map((l) => l.key).filter((k) => !k.startsWith("~")), [NO_EVAL, BASELINE, SECTION, WITH, UNNAMED_EVAL, NO_ARM]);
});

test("eval nests with other categories, crosses, stacks, filters and is kept in the order like any other", async () => {
  const p = await boot({ file: seal(evalDoc()) });
  // Under the surface Eval runs stand the runs; under every other surface only the one group.
  p.run("setOrder(['surface', 'eval']); render()");
  const lines = outlineOf(p).filter((l) => !l.key.startsWith("~"));
  assert.deepEqual(lines.map((l) => [l.level, l.key]),
    [[1, "evals"], [2, BASELINE], [2, SECTION], [2, WITH], [2, UNNAMED_EVAL], [2, NO_ARM], [1, "routine"], [2, NO_EVAL], [1, "subagent"], [2, NO_EVAL]]);
  lines.forEach((l, i) => {
    const kids = [];
    for (let j = i + 1; j < lines.length && lines[j].level > l.level; j++) if (lines[j].level === l.level + 1) kids.push(lines[j]);
    if (kids.length) assert.ok(Math.abs(kids.reduce((a, k) => a + k.value, 0) - l.value) < 1e-9, l.key);
  });
  // The table reads it against a second category, and a third makes it the model's layers.
  p.run("setOrder(['eval', 'surface']); render()");
  const table = () => p.app().slice(p.app().indexOf('class="cross"'), p.app().indexOf("</table>"));
  assert.match(table(), new RegExp(`data-cell="${BASELINE}" data-col="evals"`));
  assert.doesNotMatch(table(), new RegExp(`data-cell="${BASELINE}" data-col="routine"`));
  assert.match(table(), new RegExp(`data-cell="${NO_EVAL}" data-col="routine"`));
  p.run("setOrder(['where', 'model', 'eval']); render()");
  await settle();
  assert.deepEqual(plain(p.run("state.cube")).layers.map((l) => l.key).filter((k) => !k.startsWith("~")), [BASELINE, SECTION, WITH, NO_ARM, UNNAMED_EVAL, NO_EVAL]);
  // A tap on a run shows only it; the filter stays when the slice changes; Undo takes it off.
  p.run("setOrder(['eval', 'where']); render()");
  click(p, { only: BASELINE });
  assert.deepEqual(plain(p.run("state.filters")), { eval: BASELINE });
  assert.match(p.app(), new RegExp(`data-drop="eval">Eval: ${BASELINE} ✕</button>`));
  assert.deepEqual(plain(p.run("[...new Set(meterParts(state.model).map((e) => keyOf(e, 'eval')))]")), [BASELINE]);
  click(p, { dim: "surface" });
  assert.deepEqual(plain(p.run("state.filters")), { eval: BASELINE });
  assert.deepEqual(Object.keys(sumBy(p, "surface")), ["evals"]);
  click(p, { undo: "1" });
  assert.deepEqual(plain(p.run("state.filters")), {});
  // With every category in the order it is one of them, and the order with it in is kept on the device and read back.
  p.run("setOrder(DIMS.map(([k]) => k)); render()");
  assert.ok(order(p).includes("eval"));
  p.run("setOrder(['eval', 'where']); render()");
  assert.equal(p.store.get("sliceOrder"), '["eval","where"]');
  const again = await boot({ saved: { sliceOrder: '["model","eval","sched"]' }, file: seal(evalDoc()) });
  assert.deepEqual(order(again), ["model", "eval", "sched"]);
});

const evalKey = (p, id) => p.run("keyOf(state.all.find((e) => e.agent && e.agent.id === input), 'eval')", id);
const evalCard = (p, id) => p.run("card(state.all.find((e) => e.agent && e.agent.id === input))", id);

// The page takes a tested name only in the shape the collector writes one. Anything else is no name: it is never drawn,
// and it cannot make one group out of two things, or pass for a fixed group.
test("a tested name that has no name's shape is not taken: it is never drawn and cannot pass for another group; one that is no short string is refused", async () => {
  const d = evalDoc(), evil = '"><img src=x onerror=1>\'&';
  d.agents[0].target = evil;
  d.agents[1].arm = evil;
  d.agents[2] = { ...d.agents[2], subject: "skill", target: NO_EVAL, arm: "" };
  const p = await boot({ file: seal(d) });
  assert.deepEqual(["h0", "h1", "h2"].map((id) => evalKey(p, id)), [UNNAMED_EVAL, NO_ARM, UNNAMED_EVAL]);
  // Drawn at every level, with Totals and the cards open: nothing of the hostile text is on the page.
  p.run("setOrder(['eval', 'model', 'where']); render()");
  await settle();
  click(p, { openall: "w" });
  p.run("state.bucket = null; state.open = true; state.from = input; render()", T - 2 * H);
  assert.match(p.app(), /class="card"/);
  assert.doesNotMatch(p.app(), /<img|img src|onerror/);
  assert.match(evalCard(p, "h0"), /its run’s summary does not name what it tested/);
  assert.match(evalCard(p, "h1"), /tested skill “sample-skill” · arm not recorded/);
  assert.match(evalCard(p, "h2"), /its run’s summary does not name what it tested/);
  for (const id of ["h0", "h1", "h2"]) assert.doesNotMatch(evalCard(p, id), /img src|onerror|Not an eval run/);
  // Whatever a document holds, two different things tested never read as one group.
  const c = evalDoc(), entry = (id, more) => ({ id, type: "agent", desc: "agent sample-run-9", harness: true, ...more });
  c.agents = [entry("k0", { subject: "skill", target: "Guidance · sample-section", arm: "with-section" }), entry("k1", { subject: "guidance", target: "sample-section", arm: "with-section" }),
    entry("k2", { subject: "skill", target: "sample-skill" }), entry("k3", { subject: "skill", target: "sample-skill", arm: "arm not recorded" }),
    entry("k4", { subject: "skill", target: "sample-skill · x", arm: "y" }), entry("k5", { subject: "skill", target: "sample-skill", arm: "x · y" }),
    entry("k6", { subject: "prompt", target: "sample-skill", arm: "y" }), entry("k7", { subject: "skill", target: "Guidance", arm: "x" }), entry("k8", { subject: "guidance", target: "x" }),
    entry("k9", { target: "sample-skill", arm: "y" })];
  c.rows = c.agents.map((_, i) => row(T - 2 * H + 300, 0.1, { agent: i }));
  const q = await boot({ file: seal(c) });
  assert.deepEqual(c.agents.map((a) => evalKey(q, a.id)),
    [UNNAMED_EVAL, SECTION, NO_ARM, NO_ARM, UNNAMED_EVAL, NO_ARM, UNNAMED_EVAL, "Guidance · x", "Guidance · x · arm not recorded", UNNAMED_EVAL]);
  // A subject the page does not know is not called a skill.
  assert.match(evalCard(q, "k6"), /its run’s summary does not name what it tested/);
  assert.doesNotMatch(evalCard(q, "k6"), /tested skill/);
  for (const field of ["subject", "target", "arm"]) {
    for (const value of [7, ["sample-skill"], "x".repeat(201)]) {
      const bad = evalDoc();
      bad.agents[0][field] = value;
      assert.match((await boot({ file: seal(bad) })).app(), /timeline\.json is malformed: agents\[0\]/, `${field}: ${JSON.stringify(value).slice(0, 20)}`);
    }
  }
});

test("the page and the collector take a tested name in the same shape", () => {
  const collector = fs.readFileSync(new URL("../collector/Timeline.psm1", import.meta.url), "utf8");
  for (const [theirs, mine] of [["EvalTarget", "EVAL_TARGET"], ["EvalArm", "EVAL_ARM"]]) {
    const shape = collector.match(new RegExp(`^\\$script:${theirs} = '\\^(.+)\\\\z'\\r?$`, "m"))?.[1];
    assert.ok(shape, theirs);
    assert.ok(script.includes(`${mine} = /^${shape}$/`), `${mine} is not /^${shape}$/`);
  }
});

test("a harness call's card says what its run tested, a skill or a guidance section, and its arm or that none is on record", async () => {
  const p = await boot({ file: seal(evalDoc()) });
  assert.match(evalCard(p, "h0"), /tested skill “sample-skill” · arm “with-skill”/);
  assert.match(evalCard(p, "h2"), /tested guidance section “sample-section” · arm “with-section”/);
  assert.match(evalCard(p, "h4"), /tested skill “sample-skill” · arm not recorded/);
  assert.match(evalCard(p, "h3"), /its run’s summary does not name what it tested/);
  for (const id of ["h0", "h1", "h2", "h3", "h4"]) assert.doesNotMatch(evalCard(p, id), /undefined|null/);
  // The page says what the group and the slice are, and names both groups a harness call can stand in without a name.
  assert.match(p.app(), /Under Surface they are “Eval runs”/);
  assert.match(p.app(), /“Eval” files each by what its run tested, a skill or a section of the guidance, and by arm/);
  assert.match(p.app(), /is “Eval run, target not recorded”/);
  assert.match(p.app(), /is “Not an eval run”/);
});

test("under the Eval slice the zoom lists each run's calls under its own group in the one order", async () => {
  const p = await boot({ file: seal(evalDoc()) });
  p.run("setOrder(['eval', 'where']); state.span = 3 * HOUR; state.bucket = null; state.from = input; render()", Math.floor((T - 3 * H) / 300) * 300);
  const zoom = p.app().slice(p.app().indexOf('id="drill"')), work = zoom.slice(zoom.indexOf("<h2>Work"));
  const parts = work.split('<div class="group">').slice(1).map((part) => [part.slice(part.indexOf("</span>") + 7, part.indexOf("</div>")), part.match(/background-color:([^"]*)"/)[1],
    [...part.matchAll(/class="lane( child)?[^"]*" data-lane="([^"]*)"/g)].map((m) => m[2] + (m[1] ? " under its session" : ""))]);
  // A harness call's lane stands in its run's group; the session's own lane and its subagent's are no eval run.
  const wears = plain(p.run("Object.fromEntries(groups('eval', state.all).map((g) => [g.label, g.color]))"));
  assert.deepEqual(parts.filter(([, , lanes]) => lanes.some((l) => l.startsWith("0/"))), [[BASELINE, wears[BASELINE], ["0/1"]], [SECTION, wears[SECTION], ["0/2"]], [WITH, wears[WITH], ["0/0"]],
    [NO_ARM, wears[NO_ARM], ["0/4"]], [UNNAMED_EVAL, wears[UNNAMED_EVAL], ["0/3"]], [NO_EVAL, "var(--other)", ["0/-1", "0/5 under its session"]]]);
});

// Where the weights could not price a harness call from tokens, the collector priced it from the dollars its run's
// summary recorded and put those in place 20 of the row.
const priced = (r, usd) => [...r, null, null, null, null, null, null, usd];

test("a card that sums calls priced from dollars with other calls says how much of each, and what nothing could price", async () => {
  const at = T - 2 * H + 300;
  const merged = async (rows, id = "h0") => {
    const d = evalDoc();
    d.rows = [row(at, 2), ...rows];
    const p = await boot({ file: seal(d) });
    const of = "merge(state.all, input.from, input.from + 3600).find((r) => r.agent && r.agent.id === input.id)", input = { from: T - 2 * H, id };
    return { m: plain(p.run(of, input)), card: p.run(`card(${of})`, input) };
  };
  // Half from dollars (medium) and half at a family's weights, all of that assumed (low): by the points, low.
  let { m, card } = await merged([priced(row(at, 0.5, { agent: 0, assumed: 1 }), 5), row(at + 300, 0.5, { agent: 0, assumed: 1 })]);
  assert.deepEqual([m.usd, m.confidence, m.assumed, m.weighted, +m.points.toFixed(9)], [5, "low", 1, true, 1]);
  assert.match(card, /50% of this estimate comes from the run’s dollar cost; of the rest, 100% rests on assumed weights/);
  assert.match(card, /the \$5\.00 its run recorded priced the calls the weights could not/);
  assert.match(card, /class="conf low"/);
  assert.doesNotMatch(card, /Estimated from the run’s dollar cost|not from tokens/);
  // Nine tenths from dollars and the rest all assumed: medium by the points, where the assumed share alone would say low.
  ({ m, card } = await merged([priced(row(at, 0.9, { agent: 0, assumed: 1 }), 9), row(at + 300, 0.1, { agent: 0, assumed: 1 })]));
  assert.deepEqual([m.usd, m.confidence, m.assumed], [9, "medium", 1]);
  assert.match(card, /90% of this estimate comes from the run’s dollar cost; of the rest, 100% rests on assumed weights/);
  assert.match(card, /class="conf medium"/);
  // A quarter from dollars and the rest at measured weights: high, and both parts are said. The order does not matter.
  for (const rows of [[priced(row(at, 0.25, { agent: 0, assumed: 1 }), 2.5), row(at + 300, 0.75, { agent: 0 })], [row(at, 0.75, { agent: 0 }), priced(row(at + 300, 0.25, { agent: 0, assumed: 1 }), 2.5)]]) {
    ({ m, card } = await merged(rows));
    assert.deepEqual([m.usd, m.confidence, +m.assumed.toFixed(9), m.weighted], [2.5, "high", 0.1, true]);
    assert.match(card, /25% of this estimate comes from the run’s dollar cost; of the rest, 10% rests on assumed weights/);
    assert.match(card, /class="conf high"/);
  }
  // A call nothing could price and one priced from dollars, either first: the points show, and the card says what counts as nothing.
  for (const rows of [[row(at, null, { agent: 0 }), priced(row(at + 300, 0.5, { agent: 0, assumed: 1 }), 5)], [priced(row(at, 0.5, { agent: 0, assumed: 1 }), 5), row(at + 300, null, { agent: 0 })]]) {
    ({ m, card } = await merged(rows));
    assert.deepEqual([m.usd, m.confidence, m.assumed, m.weighted, m.bare, m.calls], [5, "medium", null, true, 1, 2]);
    assert.match(card, /≈[\d.]+% of week/);
    assert.match(card, /Estimated from the run’s dollar cost/);
    assert.match(card, /priced from the \$5\.00 its run recorded, not from tokens/);
    assert.match(card, /not priced, and counted as nothing: 1 of its 2 calls/);
    assert.match(card, /class="conf medium"/);
    assert.doesNotMatch(card, /No weight for this model|>no weight</);
  }
  // Any card, not only a harness call's: a subagent's lane with a call the weights could not price shows the rest.
  for (const rows of [[row(at, null, { agent: 5 }), row(at + 300, 0.5, { agent: 5 })], [row(at, 0.5, { agent: 5 }), row(at + 300, null, { agent: 5 })]]) {
    ({ m, card } = await merged(rows, "a5"));
    assert.deepEqual([m.usd, m.confidence, +m.assumed.toFixed(9), m.weighted, m.bare, m.calls], [null, "high", 0.1, true, 1, 2]);
    assert.match(card, /≈[\d.]+% of week/);
    assert.match(card, /10% of this estimate rests on assumed weights/);
    assert.match(card, /not priced, and counted as nothing: 1 of its 2 calls/);
    assert.doesNotMatch(card, /dollar|No weight for this model|>no weight</);
  }
});

test("only a harness row that has a price can have been priced from dollars: place 20 anywhere else means nothing", async () => {
  const d = evalDoc(), at = T - 2 * H + 300;
  // On the session's own row, on a subagent's, as zero on a harness row, on a harness row the weights gave no price,
  // and on a harness row whose price is zero.
  d.rows = [priced(row(at, 2), 5), priced(row(at, 0.375, { agent: 5 }), 5), priced(row(at, 0.5, { agent: 0 }), 0), priced(row(at, null, { agent: 1 }), 9), priced(row(at + 300, 0, { agent: 2 }), 9)];
  const p = await boot({ file: seal(d) });
  assert.doesNotMatch(p.app(), /malformed/);
  assert.deepEqual(plain(p.run("state.all.filter((e) => !e.inferred).map((e) => [e.usd, e.confidence, e.assumed, e.weighted])")),
    [[null, "high", 0.1, true], [null, "high", 0.1, true], [null, "high", 0.1, true], [null, "low", null, false], [null, "high", 0.1, true]]);
  const cards = plain(p.run("state.all.filter((e) => !e.inferred).map(card)"));
  for (const card of cards) assert.doesNotMatch(card, /dollar|priced from|\$\d/);
  assert.match(cards[3], /No weight for this model/);
  assert.match(cards[3], />no weight</);
  assert.match(cards[3], /class="conf low"/);
  assert.match(cards[2], /10% of this estimate rests on assumed weights/);
});

test("an eval call priced from its run's dollars is of medium confidence, says so and shows the dollars", async () => {
  const d = evalDoc(), at = T - 2 * H + 300;
  // The collector marks such a row as resting wholly on assumption; by the weights' rule alone that would read "low".
  d.rows = [row(at, 2), priced(row(at, 0.5, { agent: 0, assumed: 1 }), 5), priced(row(at + 300, 0.25, { agent: 0, assumed: 1 }), 2.5), row(at, 1, { agent: 1 })];
  const p = await boot({ file: seal(d) });
  assert.deepEqual(plain(p.run("state.all.filter((e) => e.usd != null).map((e) => [e.confidence, e.assumed, e.usd, keyOf(e, 'conf')])")), [["medium", null, 5, "medium"], ["medium", null, 2.5, "medium"]]);
  assert.deepEqual(plain(p.run("state.all.filter((e) => !e.inferred && e.usd == null).map((e) => [e.confidence, e.assumed, e.usd])")), [["high", 0.1, null], ["high", 0.1, null]]);
  // One card for the call's five minutes each side: the dollars add up, and nothing is said of assumed weights.
  const merged = plain(p.run("merge(state.all, input, input + 3600).find((r) => r.agent && r.agent.id === 'h0')", T - 2 * H));
  assert.deepEqual([merged.usd, merged.confidence, merged.assumed, +merged.points.toFixed(9)], [7.5, "medium", null, 0.75]);
  const card = p.run("card(merge(state.all, input, input + 3600).find((r) => r.agent && r.agent.id === 'h0'))", T - 2 * H);
  assert.match(card, /Estimated from the run’s dollar cost/);
  assert.match(card, /priced from the \$7\.50 its run recorded, not from tokens/);
  assert.match(card, /tested skill “sample-skill” · arm “with-skill”/);
  assert.match(card, /class="conf medium"/);
  assert.doesNotMatch(card, /rests on assumed weights/);
  // A call the weights priced says nothing of dollars, and names its arm the same way.
  const other = p.run("card(merge(state.all, input, input + 3600).find((r) => r.agent && r.agent.id === 'h1'))", T - 2 * H);
  assert.match(other, /tested skill “sample-skill” · arm “baseline”/);
  assert.match(other, /10% of this estimate rests on assumed weights/);
  assert.doesNotMatch(other, /dollar|priced from/);
  assert.match(p.app(), /priced from a routine’s or an eval run’s dollar cost/);
});

test("the dollars a row was priced from must be a number that is not negative", async () => {
  for (const usd of [-1, "5", [5], 1e16]) {
    const bad = evalDoc();
    bad.rows[1] = priced(bad.rows[1], usd);
    assert.match((await boot({ file: seal(bad) })).app(), /timeline\.json is malformed: rows\[1\]/, JSON.stringify(usd));
  }
  const good = evalDoc();
  good.rows[1] = priced(good.rows[1], 0);
  assert.doesNotMatch((await boot({ file: seal(good) })).app(), /malformed/);
});

test("#demo has eval runs: the surface, the slice by what each tested, and a call priced from its run's dollars", async () => {
  const p = await boot({ hash: "#demo" });
  assert.ok(p.run("state.all.filter((e) => e.surface === 'evals').length") > 10);
  assert.deepEqual(plain(p.run("[...new Set(state.all.filter((e) => e.agent && e.agent.harness).map((e) => keyOf(e, 'eval')))].sort()")),
    [UNNAMED_EVAL, SECTION, BASELINE, WITH]);
  assert.ok(p.run("state.all.some((e) => e.usd != null && e.confidence === 'medium')"));
  click(p, { dim: "surface" });
  assert.match(p.app(), /<button data-only="evals" aria-pressed="false" class="">(?:<span[^>]*><\/span>)?Eval runs<\/button>/);
});

// The sample week falls differently against the clock at every hour the demo is opened; a meter held at its cap
// would read as a week that ran out.
test("#demo's meter stays under its cap at whatever hour it is opened", async () => {
  const p = await boot({ hash: "#demo" });
  const tops = [];
  for (let k = 0; k < 14 * 24; k++) tops.push(p.run("Math.max(...validate(demo(input)).meter.map((m) => m[1]))", NOW + k * H * 1000));
  assert.ok(Math.max(...tops) < 100, `highest ${Math.max(...tops)}, at the cap in ${tops.filter((v) => v >= 100).length} of ${tops.length}`);
  assert.ok(Math.min(...tops) > 50, `lowest ${Math.min(...tops)}: still a busy week`);
});

test("an agent's harness mark must be a boolean", async () => {
  const bad = doc({ agents: [{ id: "h0", type: "judge", desc: "judge sample-run-1", harness: "yes" }] });
  bad.rows = [row(T - 2 * H + 300, 2, { agent: 0 })];
  const p = await boot({ file: seal(bad) });
  assert.match(p.app(), /timeline\.json is malformed: agents\[0\]/);
});

test("skill use is counted per session and surface, leaving out scheduled work, harness runs and orchestration", async () => {
  const s = (over) => ({ id: "x", title: "Sample", surface: "cli", entry: "cli", repo: "sample-repo", root: "wsl", remote: false, prs: [], ...over });
  const sessions = [
    s({ id: "d1", surface: "desktop", entry: "claude-desktop" }), s({ id: "d2", surface: "desktop", entry: "claude-desktop" }),
    s({ id: "ds", surface: "desktop", entry: "claude-desktop", scheduled: true }),
    s({ id: "c1" }), s({ id: "c2" }),
    s({ id: "t1", surface: "thread", entry: "sdk-cli" }),
    s({ id: "h1", surface: "entrypoint", entry: "sdk-cli", temp: true }),
    s({ id: "p1", surface: "entrypoint", entry: "sdk-cli" }),
  ];
  const r = (i, skills, tools = [["Bash", 1]], agent = -1) => [T - 2 * H + 300 + i, i, agent, 0, 0, 1, 10, 20, 30, 1000, 100, 0.1, 0.1, tools, skills];
  const rows = [
    r(0, ["sample:dataviz"], [["Skill", 1]]), r(0, [], [["Read", 2]], 0), r(1, []),
    r(2, ["sample-skill"], [["Skill", 1]]),
    r(3, ["adam-coding-local:launch-top-level-claude-session"], [["Skill", 1]]), r(4, ["writing-adrs", "loop"], [["Skill", 2]]),
    r(5, []), r(6, ["sample-skill"]), r(7, []),
  ];
  const p = await boot({ file: seal(doc({ sessions, rows, agents: [{ id: "agent0", type: "Explore", desc: "Sample" }] })) });
  const u = plain(p.run("skillUse(state.model.list, false)"));
  const at = (k) => u.rows.find((g) => g.key === k);
  assert.deepEqual([at("desktop-code").sessions, at("desktop-code").used, at("desktop-code").calls], [2, 1, 1], "a subagent counts with its session");
  assert.deepEqual([at("cli").sessions, at("cli").used, at("cli").orchestration], [2, 1, 1], "orchestration alone is no use");
  assert.equal(at("desktop-scheduled").out, true);
  assert.equal(at("harness").out, true);
  assert.equal(at("remote-control").sessions, 1);
  assert.equal(at("claude-p").sessions, 1);
  assert.deepEqual(u.total, { sessions: 6, used: 2 }, "left-out surfaces are not in the total");
  assert.deepEqual(u.skills, [["dataviz", 1], ["writing-adrs", 1]]);
  const every = plain(p.run("skillUse(state.model.list, true)"));
  assert.deepEqual(every.total, { sessions: 8, used: 5 });
  assert.ok(every.skills.some(([k]) => k === "launch-top-level-claude-session"));
  assert.match(p.app(), /Skill use/);
  assert.match(p.app(), /Left out of the rates: desktop scheduled task \(1 session\), harness run \(1 session\); 1 session whose only skills start or pace other work/);
  assert.match(p.app(), /<td>All counted<\/td><td>6<\/td><td>2<\/td><td>33%<\/td>/);
  p.listeners.click({ target: { closest: () => ({ matches: () => false, dataset: { skillall: "1" } }) } });
  assert.match(p.app(), /data-skillall="1" aria-pressed="true"/);
  assert.match(p.app(), /<td>All<\/td><td>8<\/td><td>5<\/td>/);
});

test("a session's temp mark must be a boolean", async () => {
  const bad = doc();
  bad.sessions[0].temp = "yes";
  const p = await boot({ file: seal(bad) });
  assert.match(p.app(), /timeline\.json is malformed: sessions/);
});

// ---------- series looks ----------

const keysOf = (n) => Array.from({ length: n }, (_, i) => `session:s${i}`);
const inOneWeek = "assignLooks(input, new Map(input.map((k) => [k, new Set([1])])))";

test("looks: every series of a week has one of its own, color before pattern, and the same each time", async () => {
  const p = await boot({ hash: "#demo" });
  const [colors, total] = plain(p.run("[SERIES_COLORS, LOOKS]"));
  assert.ok(total >= 250);
  for (const n of [1, colors, 100, total]) {
    const made = plain(p.run(`[...${inOneWeek}]`, keysOf(n)));
    assert.equal(made.length, n);
    assert.equal(new Set(made.map(([, look]) => look)).size, n, `${n} series, ${n} looks`);
    assert.equal(new Set(made.map(([, look]) => look % colors)).size, Math.min(n, colors), "colors run out before one repeats");
    assert.deepEqual(plain(p.run(`[...${inOneWeek}]`, keysOf(n))), made);
  }
  // Past every look they repeat evenly, and nothing is left without one.
  const many = plain(p.run(`[...${inOneWeek}]`, keysOf(total + 40)));
  assert.equal(many.length, total + 40);
  assert.ok(many.every(([, look]) => Number.isInteger(look) && look >= 0 && look < total));
});

test("looks: a series keeps what it was given when others come and go, and after a reload", async () => {
  const p = await boot({ hash: "#demo" });
  const run = "[...assignLooks(input.keys, new Map(input.keys.map((k) => [k, new Set([1])])), new Map(input.kept))]";
  const first = plain(p.run(run, { keys: keysOf(30), kept: [] })), kept = plain(p.run("input.map(([k, n]) => [hashKey(k), n])", first));
  const later = new Map(plain(p.run(run, { keys: ["session:new", ...keysOf(30).slice(10)], kept })));
  for (const [key, look] of first.slice(10)) assert.equal(later.get(key), look, key);
  assert.ok(!first.slice(10).some(([, look]) => look === later.get("session:new")));
  const looks = (page) => plain(page.run("groups('session', state.all).filter((g) => !g.hatch).map((g) => [g.key, g.color, g.pat])"));
  const a = await boot({ file: seal(routined()) }), made = looks(a);
  const b = await boot({ file: seal(routined()), saved: Object.fromEntries(a.store) });
  assert.deepEqual(looks(b), made);
  assert.equal(new Set(made.map(([, c, pat]) => c + pat)).size, made.length);
});

test("looks: what the browser kept is checked before it is used, and holds no name", async () => {
  for (const bad of ["not json", "[1]", '{"session":"x"}', '{"session":[[1],null,[2,-1],[3,99999],["a",1]]}']) {
    const p = await boot({ saved: { seriesLooks: bad }, file: seal(routined()) });
    for (const g of plain(p.run("groups('session', state.all)")).filter((g) => !g.hatch)) {
      assert.match(g.color, /^var\(--(s\d+|other)\)$/, bad + " " + JSON.stringify(g));
      assert.ok(p.run("PATTERNS.includes(input)", g.pat), bad + " " + JSON.stringify(g));
    }
    assert.doesNotMatch(p.store.get("seriesLooks"), /Ordinary|session:|routine:/);
  }
});

test("looks: surfaces that share a color differ by pattern, and a group wears one look in its chip, bar and chart", async () => {
  const p = await boot({ file: seal(routined()) });
  const surfaces = plain(p.run("groups('surface', state.all).filter((g) => !g.hatch).map((g) => g.color + g.pat)"));
  assert.equal(new Set(surfaces).size, surfaces.length);
  click(p, { dim: "session" });
  const g = plain(p.run("state.groups.find((g) => g.pat && !g.hatch)"));
  assert.ok(p.app().includes(`<span class="sw pt-${g.pat}" style="background-color:${g.color}"></span>`));
  const id = `s-${g.color.replace(/[^a-z0-9]/g, "")}-${g.pat}`;
  assert.ok(p.app().includes(`<pattern id="${id}"`) && p.app().includes(`fill="url(#${id})"`));
});

test("looks: patterns and vivid color start on and shimmer off, and each switch is kept", async () => {
  const p = await boot({ file: seal(doc()) });
  assert.deepEqual(plain(p.run("state.look")), { patterns: true, vivid: true, shimmer: false });
  click(p, { look: "shimmer" });
  click(p, { look: "patterns" });
  click(p, { look: "constructor" });
  assert.deepEqual(JSON.parse(p.store.get("look")), { patterns: false, vivid: true, shimmer: true });
  assert.match(p.app(), /<button data-look="shimmer" aria-pressed="true">Shimmer<\/button>/);
  assert.match(html, /@media \(prefers-reduced-motion:no-preference\)\{\s*:root\.shimmer/);
  // The shimmer is light passing over: it never turns one color into another.
  assert.doesNotMatch(html, /hue-rotate/);
  assert.match(html, /@media \(color-gamut:p3\)\{:root\.vivid\{/);
});

test("looks: the page's series colors are the ones the palette tool makes, and stand apart in both themes", async () => {
  const { palette, seen, apart, rgbOfHex, COUNT } = await import("../tools/series-palette.mjs");
  const made = palette();
  for (const [name, colors] of Object.entries(made)) assert.ok(html.includes(colors.map((c, i) => `--s${i}:${c}`).join(";") + ";"), name);
  for (const mode of ["light", "dark"]) {
    const eyes = made[mode].map((h) => seen(rgbOfHex(h)));
    assert.equal(new Set(made[mode]).size, COUNT);
    for (const [i, a] of eyes.entries()) for (const b of eyes.slice(i + 1)) {
      assert.ok(apart(a, b).full >= 8, `${mode} ${made[mode][i]}: ${apart(a, b).full}`);
      assert.ok(apart(a, b).cvd >= 5, `${mode} ${made[mode][i]} under color blindness: ${apart(a, b).cvd}`);
    }
  }
});

test("looks: what is on the page is never dropped from what is kept, however much there is", async () => {
  const p = await boot({ hash: "#demo" });
  const entries = keysOf(1700).map((k, i) => ({ t: T - (i % 5) * 7 * 86400, session: { key: k.slice(8) } }));
  p.store.delete("seriesLooks");
  const run = () => plain(p.run("[...looksFor('session', input.map((e) => 'session:' + e.session.key), input)]", entries));
  const first = run();
  assert.deepEqual(run(), first, "a reload gives every one of them the same look");
  assert.equal(JSON.parse(p.store.get("seriesLooks")).session.length, 1700);
});

test("looks: beside the fixed colors, a series is not given one that reads like them", async () => {
  const { palette, seen, apart, rgbOfHex } = await import("../tools/series-palette.mjs");
  const made = palette(), near = new Set();
  [...html.matchAll(/--c0:#[0-9a-f]{6}[^\n]*--other:#[0-9a-f]{6};/g)].forEach((m, theme) => {
    const fixed = [...m[0].matchAll(/#[0-9a-f]{6}/g)].map((x) => seen(rgbOfHex(x[0])));
    made[theme ? "dark" : "light"].forEach((h, i) => { if (fixed.some((f) => apart(f, seen(rgbOfHex(h))).full < 6)) near.add(i); });
  });
  const p = await boot({ hash: "#demo" });
  assert.deepEqual(plain(p.run("[...NEAR_FIXED]")), [...near].sort((a, b) => a - b));
  const looks = plain(p.run("[...assignLooks(input, new Map(), new Map(), NEAR_FIXED).values()]", keysOf(100)));
  assert.ok(looks.every((n) => !near.has(n % 24)));
});

test("looks: shimmer on a device set to reduce motion says why nothing moves", async () => {
  const p = await boot({ file: seal(doc()) });
  p.ctx.matchMedia = () => ({ matches: true });
  assert.doesNotMatch(p.run("lookRow()"), /Reduce Motion/);
  click(p, { look: "shimmer" });
  assert.match(p.app(), /Reduce Motion is on, so nothing moves/);
  p.ctx.matchMedia = () => ({ matches: false });
  assert.doesNotMatch(p.run("lookRow()"), /Reduce Motion/);
});

test("looks: gleams, waves, ripples, comets, scans and spots, each in several directions and speeds, all running one way", async () => {
  const p = await boot({ file: seal(doc()) });
  const all = plain(p.run("MOTIONS.filter((m) => m.kind !== 'live')"));
  assert.equal(new Set(all.map((m) => JSON.stringify(m))).size, all.length);
  assert.equal(all.length, 48);
  for (const kind of ["gleam", "wave", "ripple", "comet", "scan", "spot"]) {
    const some = all.filter((m) => m.kind === kind);
    // None turns back and forth: the owner found that distracting.
    assert.deepEqual([...new Set(some.map((m) => m.bounce))], [false]);
    assert.equal(new Set(some.map((m) => m.period)).size, 3);
    if (kind === "ripple") assert.equal(new Set(some.map((m) => `${m.back} ${m.corner}`)).size, 4);
    else assert.equal(new Set(some.map((m) => m.angle)).size, 8);
  }
  assert.equal(p.run("phaseOf({ period: 2, bounce: false, back: false }, 2.5)"), 0.25);
  assert.equal(p.run("phaseOf({ period: 2, bounce: true, back: false }, 2.5)"), 0.75);
  assert.equal(p.run("phaseOf({ period: 2, bounce: false, back: true }, 2.5)"), 0.75);
});

test("looks: the shimmer moves only what the GPU composites, so nothing repaints per frame", async () => {
  const p = await boot({ file: seal(doc()) });
  const css = html + "\n" + p.run("motionCss()");
  const frames = [...css.matchAll(/@keyframes [\w-]+\{((?:[^{}]*\{[^{}]*\})*)\}/g)];
  assert.ok(frames.length > 24, "every motion has its own slide");
  assert.doesNotMatch(p.run("motionCss()"), /alternate/);
  // Safari drops a whole animation whose delay is calc(var(), var()); a mark's lead goes into --mvd itself.
  assert.doesNotMatch(p.run("motionCss()"), /calc\(/);
  const mark = { style: { props: { "--mvo": "1.5s" }, getPropertyValue(k) { return this.props[k] || ""; }, setProperty(k, v) { this.props[k] = v; } } };
  p.run("inStep(input)", mark);
  assert.equal(mark.style.props["--mvd"], "-1.5s");
  // A bar's pass takes as long as its light needs at the motion's pace, read off its box.
  const bar = { className: "share mv-0", classList: { contains: () => false }, style: { props: {}, getPropertyValue() { return ""; }, setProperty(k, v) { this.props[k] = v; } } };
  p.run("inStep(input, { width: 400, height: 10 })", bar);
  // 400 px along its way needs two lanes, so two periods; a swatch takes one, and both move 480 px a period.
  assert.equal(bar.style.props["--mvt"], `${2 * p.run("MOTIONS[0].period")}s`);
  assert.deepEqual(["--mvx0", "--mvy0", "--mvx", "--mvy"].map((k) => bar.style.props[k]), ["-480px", "0px", "480px", "0px"]);
  p.run("inStep(input, { width: 12, height: 12 })", bar);
  assert.equal(bar.style.props["--mvt"], `${p.run("MOTIONS[0].period")}s`);
  assert.deepEqual(["--mvx0", "--mvy0", "--mvx", "--mvy"].map((k) => bar.style.props[k]), ["-240px", "0px", "240px", "0px"]);
  // Every motion keeps the page's clock (--mvd), so a mark drawn again or scrolled back in does not jump to the start.
  for (const [, run] of p.run("motionCss()").matchAll(/animation:(mv-[\w-]+ [^;}]*)/g)) assert.match(run, /var\(--mvd,0s\)/, run);
  for (const [whole, body] of frames) for (const [, prop] of body.matchAll(/[{;]\s*([\w-]+)\s*:/g)) assert.ok(prop === "transform" || prop === "opacity", `${prop} in ${whole.slice(0, 40)}`);
  assert.doesNotMatch(css, /@property|--mvp/);
  // No script loop is left to move the charts: they slide on the compositor like the swatches.
  assert.doesNotMatch(html, /motionStep|motionTile/);
  // A repeating paint loops without a seam only if it slides exactly one of its periods.
  for (const [, from, to] of p.run("motionCss()").matchAll(/@keyframes mv-t\d+\{from\{transform:translate\(([^)]*)\)\}to\{transform:translate\(([^)]*)\)\}\}/g)) {
    assert.equal(from, "0,0");
    const [x, y] = to.split(",").map(parseFloat);
    // A spot's grid of lights moves one cell, both ways on a slant.
    assert.ok([96, 32, Math.hypot(96, 96)].some((period) => Math.abs(Math.hypot(x, y) - period) < 0.01), to);
  }
  // A chart's light strips move by transform and opacity alone, and each is small: a strip, a spot or a ring.
  p.ctx.document.createElement = () => ({ style: {} });
  for (let i = 0; i < 48; i++) {
    const [, look, go, copies] = p.run(`stripOf({ motion: ${i}, lag: 0.3 }, 360, 200)`);
    // One light per pass, crossing at the same pace (pixels a second) as a bar's light, whatever the two lengths.
    assert.equal(copies, 1);
    const m = p.run(`MOTIONS[${i}]`), pace = p.run(`paceOf(MOTIONS[${i}])`);
    if (m.kind === "ripple") { assert.equal(go.seconds, m.period); assert.equal(p.run(`passOf(MOTIONS[${i}], 240, 12)`).seconds, m.period); continue; }
    const at = (f) => Number(/translateX\((-?[\d.]+)px\)/.exec(f.transform)[1]);
    assert.ok(Math.abs((at(go.frames[1]) - at(go.frames[0])) / go.seconds - pace) < 0.5, `motion ${i} chart`);
    // A swatch, a short bar and a long bar all cross at that pace: only how many periods a pass takes differs.
    for (const [w, h] of [[10, 10], [24, 8], [150, 8], [300, 300], [900, 8]]) {
      const pass = p.run(`passOf(MOTIONS[${i}], ${w}, ${h})`);
      assert.ok(Math.abs((2 * Math.hypot(pass.x, pass.y)) / pass.seconds - pace) < 0.5, `motion ${i} mark ${w}x${h}`);
      assert.ok(Math.abs(pass.seconds / m.period - Math.round(pass.seconds / m.period)) < 1e-9);
    }
    assert.equal(p.run(`passOf(MOTIONS[${i}], 10, 10)`).seconds, m.period);
    for (const f of go.frames) assert.deepEqual(Object.keys(f).filter((k) => k !== "transform" && k !== "opacity"), [], `motion ${i}`);
    const [w, h] = [/width:([\d.]+)px/, /height:([\d.]+)px/].map((r) => Number(r.exec(look)[1]));
    assert.ok(Math.min(w, h) <= 150, `motion ${i}: ${w}x${h}`);
  }
});

test("looks: the series colors that stay still are the most distinct few, farther apart than any two of the palette", async () => {
  const { stillColors } = await import("../tools/series-palette.mjs");
  const { still, apartAtLeast, paletteAtLeast, colorBlindAtLeast } = stillColors();
  const p = await boot({ hash: "#demo" });
  assert.deepEqual(plain(p.run("[...STILL_COLORS]")), still);
  assert.ok(apartAtLeast >= 2 * paletteAtLeast, `${apartAtLeast} against ${paletteAtLeast}`);
  assert.ok(colorBlindAtLeast >= 5, `under color blindness: ${colorBlindAtLeast}`);
  const moved = plain(p.run(`assignMotions(input.map((i, n) => ({ key: "k" + n, color: "var(--s" + i + ")", pat: "" })), new Map()).map((g) => motionOf(g))`, still.concat([1])));
  assert.deepEqual(moved.slice(0, still.length), still.map(() => null));
  assert.notEqual(moved[still.length], null);
});

test("the page's script declares each function once, so none silently takes another's place", () => {
  const names = [...script.matchAll(/^function (\w+)\(/gm)].map((m) => m[1]);
  assert.deepEqual(names.filter((n, i) => names.indexOf(n) !== i), []);
});

test("looks: a motion belongs to a look, so every group wearing a moving look moves, as the chart lights it", async () => {
  const p = await boot({ hash: "#demo" });
  // Sessions of different weeks can share a look; the chart lights marks by fill, so their Totals bars must move too.
  const list = [
    { key: "big", color: "var(--s0)", pat: "" }, { key: "other", color: "var(--s1)", pat: "" },
    { key: "small", color: "var(--s0)", pat: "" }, { key: "dotted", color: "var(--s0)", pat: "dots" },
  ];
  const total = [["big", 9], ["other", 5], ["small", 1], ["dotted", 0.5]];
  const got = plain(p.run(`assignMotions(input.list, new Map(input.total), { movers: 2, kinds: "all" })`, { list, total }));
  const by = Object.fromEntries(got.map((g) => [g.key, g]));
  assert.ok(Number.isInteger(by.big.motion));
  assert.equal(by.small.motion, by.big.motion);
  assert.equal(by.small.lag, by.big.lag);
  assert.ok(Number.isInteger(by.other.motion));
  assert.notEqual(by.other.motion, by.big.motion);
  // A different pattern is a different look, and only two looks move.
  assert.equal(by.dotted.motion, undefined);
});

test("looks: a slice's largest groups move, each its own way, set apart from its neighbors, in every place", async () => {
  const p = await boot({ file: seal(doc()) });
  // Thirty groups, the n-th used n times; group 7 wears a still color and group 3 the neutral one.
  const free = [0, 1, 3, 4, 5, 7, 8, 11, 12, 14, 15, 16, 17, 19, 20, 21, 22, 23];
  const list = Array.from({ length: 30 }, (_, n) => ({ key: "k" + n, color: n === 7 ? "var(--s2)" : n === 3 ? "var(--other)" : `var(--s${free[n % free.length]})`, pat: n >= free.length ? "dots" : "" }));
  const total = Array.from({ length: 30 }, (_, n) => ["k" + n, n]);
  const got = plain(p.run(`assignMotions(input.list, new Map(input.total), { movers: 12, kinds: "all" })`, { list, total }));
  const moving = got.filter((g) => Number.isInteger(g.motion));
  // The twelve largest that can move: 29 down to 18.
  assert.deepEqual(moving.map((g) => g.key), Array.from({ length: 12 }, (_, n) => "k" + (18 + n)));
  assert.equal(new Set(moving.map((g) => g.motion)).size, 12);
  const kinds = plain(p.run("MOTIONS"));
  for (let n = 1; n < moving.length; n++) {
    const a = kinds[moving[n - 1].motion], b = kinds[moving[n].motion];
    assert.notEqual(a.kind, b.kind, `neighbors ${n - 1} and ${n}`);
    assert.ok(Math.abs(moving[n - 1].lag - moving[n].lag) > 0.2, `lags ${n - 1} and ${n}`);
  }
  // The classic set uses only gleams, waves and ripples; fewer movers move fewer.
  const classic = plain(p.run(`assignMotions(input.list, new Map(input.total), { movers: 4, kinds: "classic" })`, { list, total })).filter((g) => Number.isInteger(g.motion));
  assert.equal(classic.length, 4);
  assert.deepEqual([...new Set(classic.map((g) => kinds[g.motion].kind))].sort(), ["gleam", "ripple", "wave"]);
  // Who moves is worked out over all the use on record, so a filter changes nothing.
  click(p, { look: "shimmer" });
  p.listeners.change({ target: { dataset: { lab: "shows" }, value: "apart" } });
  const movers = () => plain(p.run("groups(state.dim, state.all).filter((g) => motionOf(g) !== null).map((g) => [g.key, g.motion])"));
  const before = movers();
  assert.ok(before.length > 0);
  p.run("state.filters[state.dim] = groups(state.dim, state.all)[0].key; render()");
  assert.deepEqual(movers(), before);
  // The lab's number of moving groups is saved, and hands out motions again.
  p.listeners.change({ target: { dataset: { lab: "movers" }, value: "4" } });
  assert.equal(JSON.parse(p.store.get("motionLab")).movers, 4);
  assert.ok(movers().length <= 4);
  assert.match(p.app(), /data-lab="engine"/);
  // Totals: every line of a moving group moves, its swatch and its bar alike, nested lines with their level-1 group.
  const lines = plain(p.run("outline(state.all, state.order, () => true)"));
  const moves = new Set(movers().map(([k]) => k));
  for (const l of lines.filter((x) => x.level === 1 && !x.more)) assert.equal(Number.isInteger(l.motion), moves.has(l.key), l.key);
  const top = lines.find((l) => moves.has(l.key));
  assert.match(p.run("bit(input, 50)", top), /class="[^"]*\bmv mv-\d+"/);
  // Slow is the default, twice each motion's base period; the lab's speed sets it again.
  assert.equal(p.run("MOTIONS[0].period"), p.run("MOTIONS[0].base") * 2);
  p.listeners.change({ target: { dataset: { lab: "speed" }, value: "slower" } });
  assert.equal(p.run("MOTIONS[0].period"), Number((p.run("MOTIONS[0].base") * 3).toFixed(2)));
});

// The demo's last hour has three sessions in use (0, 3 and 6), whatever the time it is opened at.
test("looks: by default light marks what was in use in the last hour, and nothing else", async () => {
  const p = await boot({ hash: "#demo" });
  assert.equal(p.run("state.lab.shows"), "now");
  click(p, { look: "shimmer" });
  click(p, { dim: "session" });
  const lit = () => plain(p.run("state.groups.filter((g) => motionOf(g) !== null)"));
  const recent = plain(p.run(`[...new Set(state.all.filter((e) => !e.inferred && !e.traced && e.points > 0 && e.t > Date.parse(state.doc.generated_at) / 1000 - 3600).map((e) => keyOf(e, "session")))]`));
  assert.equal(recent.length, 3);
  assert.deepEqual(lit().map((g) => g.key).sort(), recent.sort());
  // One motion for all of them, each with a lead of its own and brighter for a larger share.
  assert.deepEqual([...new Set(lit().map((g) => g.motion))], [p.run("LIVE")]);
  assert.equal(new Set(lit().map((g) => g.lag)).size, 3);
  for (const g of lit()) assert.ok(g.power >= 0.55 && g.power <= 1, String(g.power));
  assert.ok(p.run("powerOf(0.5) > powerOf(0.1)"));
  // The key names them, and the choices that tell groups apart are put away.
  for (const g of lit()) assert.ok(/<p class="live">.*<\/p>/.exec(p.app())[0].includes(p.run("esc(input)", g.label)), g.label);
  assert.doesNotMatch(p.app(), /data-lab="(engine|movers|kinds)"/);
  // Every mark of a lit group in the charts says whose it is, those too thin for a pattern as well.
  const tagged = new Set([...p.app().matchAll(/data-mv="(\d+)"/g)].map((m) => p.run("state.groups")[m[1]].key));
  assert.deepEqual([...tagged].sort(), recent);
  assert.match(p.run(`bars([{ t: 0, by: { [state.groups.find((g) => motionOf(g) !== null).key]: 1 }, total: 1 }], () => 0, (v) => 2 - v, 1)`), /data-mv=/);
  // Two sessions can wear one look: only the one in use is lit, since a mark is matched by its group and not its fill.
  assert.deepEqual(plain(p.run(`(() => {
    const on = state.groups.find((g) => motionOf(g) !== null), off = state.groups.find((g) => motionOf(g) === null && !g.hatch), was = { color: off.color, pat: off.pat };
    Object.assign(off, { color: on.color, pat: on.pat });
    const got = [fill(on) === fill(off), !!tag(on), !!tag(off)];
    Object.assign(off, was);
    return got;
  })()`)), [true, true, false]);
  // A filter changes nothing; a week that is over, or data over an hour old, has nothing in use now, and says so.
  p.run("state.filters.session = state.groups.find((g) => motionOf(g) === null).key; render()");
  assert.equal(lit().length, 3);
  p.run("state.filters = {}; state.week = 0; render()");
  assert.equal(lit().length, 0);
  assert.match(p.app(), /nothing moves in a week that is over/);
  p.run("state.week = 1e9; render()");
  assert.equal(lit().length, 3);
  p.run("state.doc.generated_at = new Date(Date.parse(state.doc.generated_at) - 2 * 3600e3).toISOString(); render()");
  assert.equal(lit().length, 0);
  assert.match(p.app(), /over an hour old, so nothing moves/);
});

test("looks: in an open group of Totals, only the lines that were in use themselves are lit", async () => {
  const p = await boot({ hash: "#demo" });
  click(p, { look: "shimmer" });
  p.run("setOrder(['surface', 'session']); render()");
  const lines = plain(p.run("outline(meterParts(state.model), state.order, () => true)")).filter((l) => l.level === 2 && !l.more);
  const used = (l) => p.run(`recentUse(state.all).some((e) => input.every(([d, k]) => keyOf(e, d) === k))`, l.path);
  assert.ok(lines.some((l) => used(l)) && lines.some((l) => !used(l)));
  for (const l of lines) assert.equal(Number.isInteger(l.motion), used(l), l.label);
});

test("looks: the light of what is in use is one light on the page, whatever the mark's size or shape", async () => {
  const p = await boot({ hash: "#demo" });
  p.ctx.document.createElement = () => ({ style: {} });
  const m = plain(p.run("MOTIONS[LIVE]")), width = p.run("LIGHT");
  // Where the light is on the page at a share of its period: the same for a sliver, a bar and a tall band anywhere.
  const at = (left, x0, x1, u) => left + x0 + (x1 - x0) * u;
  for (const [left, w, h] of [[0, 16, 16], [213, 1.7, 90], [180.5, 150, 10], [36, 400, 280], [300, 3, 4]]) {
    const pass = p.run(`passOf(MOTIONS[LIVE], ${w}, ${h}, ${left})`), [, look, go] = p.run(`stripOf({ motion: LIVE, lag: 0, power: 0.7 }, ${w}, ${h}, ${left})`);
    const [a, b] = go.frames.map((f) => Number(/^translateX\((-?[\d.]+)px\)$/.exec(f.transform)[1]));
    assert.equal(pass.seconds, m.period); assert.equal(go.seconds, m.period);
    assert.match(look, new RegExp(`width:${width}px`));
    for (const u of [0, 0.3, 1]) for (const got of [at(left, pass.x0, pass.x, u), at(left, a, b, u)]) assert.ok(Math.abs(got - (-width + m.lane * u)) < 0.11, `${w}x${h} at ${left}: ${got}`);
  }
  assert.equal(p.run("paceOf(MOTIONS[LIVE])"), 120);
});

test("looks: a swatch moves only with Shimmer on, and inferred or neutral groups never", async () => {
  const p = await boot({ file: seal(doc()) });
  const g = `{ color: "var(--s3)", pat: "dots", motion: 5, lag: 0.5 }`;
  assert.doesNotMatch(p.run(`sw(${g})`), /\bmv\b/);
  click(p, { look: "shimmer" });
  assert.match(p.run(`sw(${g})`), /class="sw pt-dots mv mv-5" style="background-color:var\(--s3\);--mvo:[\d.]+s"/);
  assert.equal(p.run(`motionOf({ color: "var(--other)" })`), null);
  assert.equal(p.run(`motionOf({ color: "var(--s2)", pat: "dots" })`), null);
  assert.equal(p.run(`motionOf({ color: "var(--c1)", hatch: true })`), null);
});

test("wakes: the filed count, plus each return after a long quiet spell that has none filed", async () => {
  const p = await boot({ file: seal(doc()) });
  const wakes = (rows) => plain(p.run("wakesOf(input)", rows.map(([t, w]) => ({ t, wakes: w }))));
  assert.deepEqual(wakes([[0, 0], [300, 0]]), { n: 0, atLeast: false });
  assert.deepEqual(wakes([[0, 0], [300, 2], [9000, 1]]), { n: 3, atLeast: false });
  assert.deepEqual(wakes([[0, 0], [9000, 0], [9000, 1]]), { n: 1, atLeast: false }, "two rows of one bucket are one time");
  assert.deepEqual(wakes([[9000, 0], [0, 0], [10800, 0]]), { n: 1, atLeast: true }, "30 quiet minutes is not yet a return");
});

// Sessions another session started, their parent, context past 150k, the auto-compact point and long-lived sessions.
test("a fan-out of sessions is its own surface and one group under Started from, with its context flagged", async () => {
  const D = 86400;
  const r = (t, s, points, ctx, last, trigger = "task-notification") => [t, s, -1, 0, 0, 1, 10, 20, 30, 1000, 100, points, 0.1, [["Bash", 1]], [], "", trigger, ctx, last];
  const d = doc({
    sessions: [
      { key: "kparent", id: "parent01", title: "Fan-out root", surface: "cloud", kind: "Claude Code", root: "cloud", remote: false, prs: [] },
      { key: "kchild1", id: "child001", title: "Child one", surface: "cloud", kind: "Started by a session", root: "cloud", remote: false, prs: [],
        from: { key: "kparent", id: "parent01", title: "Fan-out root" }, compact_at: 784000, ctx_window: 1000000 },
      { key: "kchild2", id: "child002", title: "Child two", surface: "cloud", kind: "Started by a session", root: "cloud", remote: false, prs: [],
        from: { key: "kgone", id: "gone0001", title: "Gone parent" }, compact_at: 0 },
    ],
    rows: [
      r(T - 3 * D, 1, 1, 300000, 300000), r(T - 2 * H + 300, 1, 2, 700000, 670000),
      r(T - 2 * H + 600, 2, 1, 120000, 120000), r(T - 2 * H + 900, 0, 1, 40000, 40000, "human"),
    ],
  });
  const p = await boot({ file: seal(d) });
  const keys = (dim) => plain(p.run("state.all.filter((e) => !e.inferred).map((e) => keyOf(e, input))", dim));
  assert.deepEqual(keys("surface"), ["spawned", "spawned", "spawned", "cli"]);
  assert.equal(p.run('surfaceLabel("spawned")'), "Started by a session");
  assert.deepEqual(keys("from"), ["Fan-out root", "Fan-out root", "Gone parent", "Not started by a session"]);
  // Use by calls of 150k or more, of what the meter's rises paid for: child one's 2 points of the 4 in the metered stretch
  // (the row three days back came before the first reading, so no rise pays for it).
  const big = plain(p.run("bigPrompts(meterParts(state.model))"));
  assert.equal((big.big / big.all).toFixed(3), "0.500");
  assert.match(p.app(), /Prompts 150k\+ <b>≈[\d.]+%<\/b> <b class="of">50% of logged<\/b>/);
  // Child one was last active three days after it started and still carries 670k: the one long-lived session.
  assert.deepEqual(plain(p.run("[...state.long.values()].map((l) => [l.s.id, l.ctx])")), [["child001", 670000]]);
  assert.match(p.app(), /<h2>Long-lived sessions <span class="sub">1 still at 150k\+<\/span><\/h2>/);
  assert.match(p.app(), /Child one<\/span><span class="num">670k<\/span>/);
  assert.equal(p.run("compactNote(input, 1000000)", d.sessions[1]), "compacts at 78%");
  assert.equal(p.run("compactNote(input, 1000000)", d.sessions[2]), "auto-compact off");
  assert.equal(p.run("compactNote(input, 1000000)", d.sessions[0]), "");
  // The zoom draws 150k in each lane; a card says what started the last turn, the parent, the context and the flag.
  p.run("state.bucket = null; state.open = true; state.from = input; render()", T - 2 * H);
  assert.match(p.app(), /class="handoff"/);
  assert.match(p.app(), /last turn started by background task/);
  assert.doesNotMatch(p.app(), /· started by background task/);
  assert.match(p.app(), /started by another session: “Fan-out root”/);
  assert.match(p.app(), /latest prompt 67% of 1M, compacts at 78%/);
  assert.match(p.app(), /long-lived: last active 2\.\d days after it started, woke at least once, last carried 670k of context/);
  // With the collector's own count on the row (place 21), the wakes are said as they are.
  const counted = structuredClone(d);
  counted.rows[1].push(null, null, 3);
  const q = await boot({ file: seal(counted) });
  assert.match(q.app(), /last active 2\.\d days after it started, on [^·]+ · woke 3 times · /);
  assert.doesNotMatch(q.app(), /woke over|kept waking/);
  // What Duet's credit paid for still counts as a wake, and a session older than the rows loaded says so.
  counted.duet_credit = { start: T - 30 * D, reset: T - 30 * D, until: T - D, hide_after: T + D, weekly_usd: 500 };
  counted.rows.splice(1, 0, r(T - 2 * D, 1, 1, 300000, 300000).concat([5, null, 2]));
  assert.match((await boot({ file: seal(counted) })).app(), /last active 2\.\d days after it started, on [^·]+ · woke 5 times · /);
  counted.sessions[1].began = T - 9 * D;
  assert.match((await boot({ file: seal(counted) })).app(), /last active 8\.\d days after it started, on [^·]+ · woke at least 5 times · /);
  counted.rows[1][21] = -1;
  assert.match((await boot({ file: seal(counted) })).app(), /malformed: rows\[1\]/);
  // A parent field that is not well formed is refused with the rest of the document.
  const bad = structuredClone(d);
  bad.sessions[1].from = { key: 5 };
  assert.match((await boot({ file: seal(bad) })).app(), /malformed: sessions\[1\]/);
});
