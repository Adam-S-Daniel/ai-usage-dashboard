import test from "node:test";
import assert from "node:assert/strict";
import vm from "node:vm";
import fs from "node:fs";
import { fileURLToPath } from "node:url";
import crypto from "node:crypto";
import zlib from "node:zlib";
import { spawnSync } from "node:child_process";

const html = fs.readFileSync(new URL("../week.html", import.meta.url), "utf8").replace(/\r\n?/g, "\n");
const script = html.match(/<script>([\s\S]*?)<\/script>/)[1];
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

async function boot({ hash = "#" + A + "." + KEY, saved = {}, file, status = 200 } = {}) {
  const els = {}, fetched = [], store = new Map(Object.entries(saved)), listeners = {};
  const el = () => ({ textContent: "", innerHTML: "", disabled: false, style: {}, clientWidth: 900, addEventListener(t, f) { this["on" + t] = f; } });
  const ctx = {
    document: { querySelector: (s) => (els[s] ||= el()), addEventListener(t, f) { listeners[t] = f; }, hidden: false },
    addEventListener() {}, setInterval() {}, setTimeout, clearTimeout, console, Date: FakeDate, Intl, atob, TextDecoder, Response, DecompressionStream,
    crypto: globalThis.crypto, location: { hash },
    localStorage: { getItem: (k) => (store.has(k) ? store.get(k) : null), setItem: (k, v) => store.set(k, String(v)) },
    fetch: async (url) => {
      fetched.push(url);
      return new Response(JSON.stringify({ files: file === undefined ? {} : { "timeline.json": { content: file } } }), { status });
    },
  };
  vm.createContext(ctx);
  vm.runInContext(script, ctx);
  const text = () => els["#app"]?.innerHTML ?? "";
  for (let i = 0; i < 20000 && !text(); i++) await new Promise((r) => setImmediate(r));
  return { ctx, els, fetched, store, listeners, app: text, run: (code) => vm.runInContext(code, ctx) };
}
// Objects made inside the page have another realm's prototypes; a JSON round trip makes them comparable.
const plain = (v) => JSON.parse(JSON.stringify(v));

function seal(d, key = KEY) {
  const iv = crypto.randomBytes(12), c = crypto.createCipheriv("aes-256-gcm", Buffer.from(key, "base64url"), iv);
  const ct = Buffer.concat([c.update(zlib.gzipSync(JSON.stringify(d))), c.final(), c.getAuthTag()]);
  return JSON.stringify({ v: 1, enc: "A256GCM", zip: "gzip", iv: iv.toString("base64url"), ct: ct.toString("base64url") });
}

test("the page's script is the one its content security policy allows", () => {
  const csp = html.match(/http-equiv="Content-Security-Policy" content="([^"]*)"/)[1];
  assert.ok(csp.includes(`script-src 'sha256-${crypto.createHash("sha256").update(script, "utf8").digest("base64")}'`));
  assert.ok(csp.startsWith("default-src 'none'"));
  assert.ok(html.indexOf("Content-Security-Policy") < html.indexOf("<script"));
});

test("an encrypted, gzipped timeline is drawn with its work, model, effort and confidence", async () => {
  const p = await boot({ file: seal(doc()) });
  assert.match(p.app(), /Sample work/);
  assert.match(p.app(), /opus-5-5/);
  assert.match(p.app(), /high effort/);
  assert.match(p.app(), /class="conf high"/);
  assert.match(p.app(), /https:\/\/github\.com\/example\/sample-repo\/pull\/4/);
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

test("meter movement beyond the logs is inferred, and called cloud only near a cloud session", async () => {
  const p = await boot({ file: seal(doc()) });
  const infer = (d) => plain(p.run(`(() => { const d = ${JSON.stringify(d)}; return infer(d, entries(d)); })()`));
  // The meter rose 5 and the logs explain 2.
  const none = infer(doc());
  assert.equal(none.reduce((a, e) => a + e.points, 0).toFixed(9), "3.000000000");
  assert.ok(none.every((e) => e.surface === "unlogged" && e.confidence === "low" && e.inferred));
  const near = infer(doc({ cloud: [[T - 2 * H, T - H, "remote_projects"]] }));
  assert.ok(near.every((e) => e.surface === "cloud"));
  // Logs that cover the whole rise leave nothing to infer.
  assert.deepEqual(infer(doc({ rows: [row(T - 2 * H + 300, 6)] })), []);
});

test("an estimate the meter shows later is not counted twice, and a weekly reset starts over", async () => {
  const p = await boot({ file: seal(doc()) });
  const total = (d) => p.run(`(() => { const d = ${JSON.stringify(d)}; return infer(d, entries(d)).reduce((a, e) => a + e.points, 0); })()`);
  assert.equal(total(doc({ meter: [[T - 2 * H, 10, 0, RESET], [T - 2 * H + 600, 10, 0, RESET], [T - H, 12, 0, RESET]] })), 0);
  const next = RESET + 7 * 86400;
  assert.equal(total(doc({ rows: [], meter: [[T - 2 * H, 90, 0, RESET], [T - H, 4, 0, next]] })), 4);
});

test("a routine's logged cost becomes cloud points spread over the minutes it ran", async () => {
  const p = await boot({ file: seal(doc()) });
  const list = plain(p.run(`entries(${JSON.stringify(doc({ rows: [], routines: [[T - H, T - H + 600, "Sample routine", "claude-sonnet-5-5", 5]] }))})`));
  assert.equal(list.length, 2);
  assert.ok(list.every((e) => e.surface === "cloud" && e.confidence === "medium" && e.points === 0.25));
});

test("confidence follows the share of assumed weights", async () => {
  const p = await boot({ file: seal(doc()) });
  assert.deepEqual(plain(p.run("[rowConfidence(1, 0.1), rowConfidence(1, 0.5), rowConfidence(1, 0.9), rowConfidence(null, null)]")), ["high", "medium", "low", "low"]);
});

test("the week starts a week before the meter's reset, and times are US Eastern", async () => {
  const p = await boot({ file: seal(doc()) });
  assert.deepEqual(plain(p.run("weeks(state.doc)")), [{ start: RESET - 7 * 86400, end: RESET }]);
  assert.match(p.els["#range"].textContent, /Mon, Sep 28, 12:00 PM to Mon, Oct 5, 12:00 PM ET/);
});

test("#demo draws sample data without fetching", async () => {
  const p = await boot({ hash: "#demo" });
  assert.match(p.app(), /Sample:/);
  assert.equal(p.fetched.length, 0);
});

test("a timeline encrypted by the PowerShell collector opens in the page", async (t) => {
  const psm1 = fileURLToPath(new URL("../collector/Timeline.psm1", import.meta.url));
  const r = spawnSync("pwsh", ["-NoProfile", "-Command", "Import-Module $env:T_MODULE -Force; Protect-TimelineJson -Json $env:T_JSON -Key $env:T_KEY"],
    { encoding: "utf8", env: { ...process.env, T_MODULE: psm1, T_KEY: KEY, T_JSON: JSON.stringify(doc()) } });
  if (r.error?.code === "ENOENT") return t.skip("pwsh is not on PATH");
  assert.equal(r.status, 0, r.stderr);
  const p = await boot({ file: r.stdout.trim() });
  assert.match(p.app(), /Sample work/);
});
