// What the inferred groups ("Cloud, one of several sessions", "Cloud, inferred", "Chats or other apps, inferred") are made of,
// for one week, from the decrypted timeline.
// Read-only and offline: it runs week.html's own functions on a document already on disk, calls no model and
// spends no allowance. It prints counts and points only, never a session title, name, project or repository,
// so its output can be pasted into an issue.
//
//   node tools/explain-inferred.mjs --doc plain.json [--week -1]
//   node tools/explain-inferred.mjs --gist gist.json [--week -1]      (key in AI_USAGE_KEY)
//
// plain.json is one decrypted timeline document. gist.json is `gh api gists/<id>` saved to a file: the page's own
// open() decrypts it with the key from the dashboard link (the part after the dot), read from AI_USAGE_KEY.
// --week -1 is the week still running, -2 the one before.
import fs from "node:fs";
import vm from "node:vm";

const args = Object.fromEntries(process.argv.slice(2).reduce((out, a, i, all) => (a.startsWith("--") ? out.concat([[a.slice(2), all[i + 1]]]) : out), []));
const html = fs.readFileSync(new URL("../week.html", import.meta.url), "utf8").replace(/\r\n?/g, "\n");
const script = html.match(/<script>([\s\S]*?)<\/script>/i)[1];
const weights = JSON.parse(fs.readFileSync(new URL("../collector/timeline-weights.json", import.meta.url), "utf8"));

// The page needs a document and a few browser objects to load; none of them is used for what is measured here.
const el = () => ({ textContent: "", innerHTML: "", disabled: false, style: {}, clientWidth: 900, addEventListener() {} });
const els = {};
const ctx = {
  document: { querySelector: (s) => (els[s] ||= el()), querySelectorAll: () => [], addEventListener() {}, hidden: true },
  addEventListener() {}, history: null, setInterval() {}, setTimeout, clearTimeout, console, Date, Intl, atob, TextDecoder, Response, DecompressionStream,
  crypto: globalThis.crypto, URL, location: { hash: "" }, localStorage: { getItem: () => null, setItem() {} },
  // Offline, except that --gist may download a file the gist listing cut short (over about 1 MB), from GitHub's raw host
  // only, as the page itself does.
  fetch: async (url, init) => {
    if (args.gist && new URL(url).hostname === "gist.githubusercontent.com") return fetch(url, init);
    throw new Error("offline");
  },
};
vm.createContext(ctx);
vm.runInContext(script, ctx);
const run = (code, input) => { ctx.input = input; return vm.runInContext(code, ctx); };

let doc;
if (args.doc) doc = run("validate(input)", JSON.parse(fs.readFileSync(args.doc, "utf8")));
else if (args.gist) {
  const key = process.env.AI_USAGE_KEY;
  if (!key) throw new Error("Set AI_USAGE_KEY to the key part of the dashboard link.");
  doc = (await run("open(input.files, input.key)", { files: JSON.parse(fs.readFileSync(args.gist, "utf8")).files, key })).doc;
} else throw new Error("Give --doc plain.json or --gist gist.json");

const list = run("entries(input)", doc);
const split = run("infer(input.doc, input.list)", { doc, list });
const all = list.concat(split.extra, split.traced).sort((a, b) => a.t - b.t);
const wk = run("weeks(input)", doc);
const pick = Number(args.week ?? -1);
const week = wk.at(pick);
if (!week) throw new Error("No such week");
const m = run("weekModel(input.doc, input.all, input.week, input.split)", { doc, all, week, split });
const inWeek = (t) => t >= week.start && t < week.end;
const sum = (a, f = (e) => e.points) => a.reduce((t, e) => t + f(e), 0);
const r2 = (n) => Math.round(n * 100) / 100;
const pct = (a, b) => (b > 0 ? Math.round((a / b) * 1000) / 10 : 0);
const HOUR = 3600, BUCKET = 300, NEAR = 900;

// ---------- 1. the week as the page splits it ----------
const extra = split.extra.filter((e) => inWeek(e.t)), traced = split.traced.filter((e) => inWeek(e.t)), covered = split.covered.filter((e) => inWeek(e.t));
const guess = extra.filter((e) => e.surface === "guess"), several = extra.filter((e) => e.surface === "several"), none = extra.filter((e) => e.surface === "unlogged");
const rise = sum(covered) + sum(extra) + sum(traced);
const out = {
  week: { start: new Date(week.start * 1000).toISOString(), end: new Date(week.end * 1000).toISOString(), meter_now: m.used, complete: doc.complete, pending_cloud: doc.pending_cloud, pending_files: doc.pending_files },
  split: { meter_rise: r2(rise), covered_by_logs: r2(sum(covered)), traced: r2(sum(traced)), one_of_several_sessions: r2(sum(several)), cloud_inferred: r2(sum(guess)), chats_or_other_apps: r2(sum(none)), logged_estimate: r2(m.estimated), scale: r2(m.scale) },
};

// ---------- 2. what lies near each inferred bucket ----------
// The same windows the page uses: a gap span within NEAR of the bucket, a cloud trace within NEAR.
const gaps = (doc.gaps || []).filter((g) => !doc.duet_credit || g[8] == null);
const nearGaps = (t) => new Set(gaps.filter((g) => g[0] - NEAR < t + BUCKET && g[1] + NEAR >= t).map((g) => g[2]));
const traces = doc.cloud.filter(([, times]) => times.some(inWeek)).map(([surface, times, , id, , matched]) => ({ surface, times: new Set(times), id, matched }));
const nearTraces = (t) => traces.filter((c) => { for (let a = t - NEAR; a <= t + NEAR; a += BUCKET) if (c.times.has(a)) return true; return false; });
const keys = new Set(doc.sessions.map((s) => s.key).filter(Boolean));
const classes = {};
const add = (k, e) => { classes[k] ??= { points: 0, buckets: 0 }; classes[k].points += e.points; classes[k].buckets++; };
for (const e of extra) {
  const g = nearGaps(e.t), c = nearTraces(e.t);
  if (g.size >= 2) add("several sessions with uncounted tokens nearby", e);
  else if (g.size === 1) add("one session with uncounted tokens nearby, already used up", e);
  else if (c.length) add(c.some((x) => !x.id || !keys.has(x.id)) ? "cloud trace nearby whose session has no log here" : "cloud traces nearby, every one a logged session", e);
  else add("nothing nearby", e);
}
for (const v of Object.values(classes)) v.points = r2(v.points);
const linked = traces.filter((c) => c.id && keys.has(c.id)).length;
// A session whose log was seen to hold all the service counted for it carries that time on its traces (newer collectors).
const matched = traces.filter((c) => c.matched != null).length;
out.near = { classes, cloud_traces: traces.length, traces_linked_to_a_logged_session: linked, traces_with_a_matched_time: matched };

// ---------- 3. uncounted tokens the service reported ----------
const weekGaps = gaps.filter((g) => inWeek(g[0]));
out.gaps = { spans: weekGaps.length, sessions: new Set(weekGaps.map((g) => g[2])).size, points_at_weights: r2(sum(weekGaps, (g) => g[3])), placed_by_trace: r2(sum(traced)) };

// ---------- 4. when in the day (US Eastern) ----------
const hourOf = (t) => Number(new Intl.DateTimeFormat("en-US", { timeZone: "America/New_York", hour: "numeric", hourCycle: "h23" }).format(new Date(t * 1000)));
const byHour = (a) => { const h = Array(24).fill(0); for (const e of a) h[hourOf(e.t)] += e.points; return h.map(r2); };
const logged = m.list.filter((e) => !e.inferred && !e.traced);
out.by_hour_eastern = { logged: byHour(logged), cloud_inferred: byHour(guess), not_logged: byHour(none) };

// ---------- 5. the weights ----------
// Rows in the week, unscaled, by model and kind of token, with what the current weights and list prices make of them.
const kinds = ["input", "cache_write_5m", "cache_write_1h", "cache_read", "output"];
const family = (name) => {
  const bare = (name || "").replace(/\[.*\]$/, "").replace(/-\d{8}$/, "");
  if (weights.models[bare]) return bare;
  const f = bare.match(/^claude-([a-z]+)-/);
  return f ? Object.keys(weights.models).filter((k) => k.startsWith(`claude-${f[1]}-`)).sort().at(-1) ?? null : null;
};
const rows = doc.rows.filter((r) => inWeek(r[0]) && (!doc.duet_credit || r[19] == null));
const models = {}, unweighted = {};
let haikuLong = 0;
for (const r of rows) {
  const name = doc.models[r[3]], f = family(name);
  if (r[11] == null) { unweighted[name || "(none)"] = (unweighted[name || "(none)"] || 0) + r[6] + r[7] + r[8] + r[9] + r[10]; continue; }
  const k = f || name;
  models[k] ??= { tokens: [0, 0, 0, 0, 0], points: 0 };
  for (let i = 0; i < 5; i++) models[k].tokens[i] += r[6 + i];
  models[k].points += r[11];
  // Claude Haiku 5.5's listed rate holds up to 100k of prompt; beyond it the list price is five times as much.
  if (f === "claude-haiku-5-5" && (r[17] || 0) > 100000) haikuLong += r[11];
}
const listPoints = (f, tokens) => { const p = weights.list_usd_per_million.models[f]; return p ? kinds.reduce((t, k, i) => t + (tokens[i] / 1e6) * p[k], 0) / weights.usd_per_point : null; };
out.weights = {
  by_model: Object.fromEntries(Object.entries(models).map(([k, v]) => [k, {
    points_now: r2(v.points),
    points_by_kind_now: Object.fromEntries(kinds.map((kind, i) => [kind, r2(weights.models[k] ? (v.tokens[i] / 1e6) * weights.models[k][kind].point : 0)])),
    points_at_list_ratios: listPoints(k, v.tokens) == null ? null : r2(listPoints(k, v.tokens)),
    mtokens_by_kind: Object.fromEntries(kinds.map((kind, i) => [kind, r2(v.tokens[i] / 1e6)])),
  }])),
  unweighted_tokens: unweighted,
  haiku_over_100k_points: r2(haikuLong),
};
// Every five minutes' meter rise against its logged estimate, over three-hour windows. Use with no log only adds to the
// rise, so where the rise is below the estimate the weights are too high there; the low end of the ratio bounds them.
const win = 3 * HOUR, est = new Map(), rose = new Map();
for (const e of m.list) if (!e.inferred && !e.traced) { const w = Math.floor(e.t / win); est.set(w, (est.get(w) || 0) + e.points / m.scale); }
for (const e of covered.concat(extra, traced)) { const w = Math.floor(e.t / win); rose.set(w, (rose.get(w) || 0) + e.points); }
const ratios = [...est].filter(([, v]) => v >= 1).map(([w, v]) => (rose.get(w) || 0) / v).sort((a, b) => a - b);
const q = (p) => (ratios.length ? r2(ratios[Math.min(ratios.length - 1, Math.floor(p * ratios.length))]) : null);
out.weights.rise_over_estimate_3h = { windows: ratios.length, min: q(0), p10: q(0.1), p25: q(0.25), median: q(0.5), p75: q(0.75), max: ratios.length ? r2(ratios.at(-1)) : null };

// Arrays of numbers stay on one line.
console.log(JSON.stringify(out, null, 1).replace(/\[\s*([-\d.,\s]+?)\s*\]/g, (all, inner) => "[" + inner.replace(/\s+/g, " ").trim() + "]"));
