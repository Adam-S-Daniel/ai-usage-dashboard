// Turns the dashboard's own logs and meter readings into a run folder for the measuring kit of
// claude-plan-usage-estimator, so its fit can check the weights against everyday use without spending anything.
// Read-only and offline: it calls no model. It writes timestamps, model names, token counts and meter percents
// only, never a session, title, project or repository.
//
//   node tools/export-kit-run.mjs --gist gist.json --out RUN_DIR     (key in AI_USAGE_KEY)
//   node tools/export-kit-run.mjs --doc plain.json --out RUN_DIR
//   ... --evals EVAL_RESULTS_DIR                                    (also leave out skills-evals runs; see below)
//   python kit/fit.py RUN_DIR                                       (in the estimator's checkout)
//   node tools/export-kit-run.mjs --compare RUN_DIR/fit.json        (fitted weights against the dashboard's)
//
// Only stretches with no known outside use go in, each as its own segment: no cloud session's trace, scheduled run
// or uncounted service tokens within 15 minutes, no gap of over an hour between readings, no meter reset, and every
// model weighted. Use the dashboard cannot see (a chat, another device) still gets in; a segment whose meter rose
// more than twice what its logs explain, plus a point, is left out as plainly holding some.
//
// --evals names a folder of skills-evals results (a checkout of its persistent/eval-results branch, or a local copy):
// every summary.json under it whose run was billed to the subscription marks its run's span as outside use too. Those
// runs call `claude -p` without keeping a session log, so a routine that runs them shows in the logs as a cloud session
// with few or no tokens of its own while the meter rises (found 2026-12-07: 14 routine eval sessions, 6:58 to 9:38 AM
// Eastern on 2026-11-10, were the one stretch that made the first everyday fit infeasible).
// The collector now counts those runs' tokens from the same summaries (config.json timeline.evalRuns), and their spans
// are still left out here, on purpose: this tool cannot tell from a document whether a run's tokens are in it (a week
// sealed before, a run that does not say its billing and an arm with only an aggregate summary are not), and the
// tokens that are in it sit at the end of each call rather than at each request. Leaving a span out costs the fit a
// little coverage; letting in use the rows lack, or have at the wrong time, would bend it.
import fs from "node:fs";
import path from "node:path";
import { args as readArgs, page, loadDoc } from "./page.mjs";

const args = readArgs();
const weights = JSON.parse(fs.readFileSync(new URL("../collector/timeline-weights.json", import.meta.url), "utf8"));
const KINDS = ["input", "cache_write_5m", "cache_write_1h", "cache_read", "output"]; // a row's places 6 to 10
const NEAR = 900, BUCKET = 300, MAX_GAP = 3600;
const family = (name) => {
  const bare = (name || "").replace(/\[.*\]$/, "").replace(/-\d{8}$/, "");
  if (weights.models[bare]) return bare;
  const f = bare.match(/^claude-([a-z]+)-/);
  return f ? Object.keys(weights.models).filter((k) => k.startsWith(`claude-${f[1]}-`)).sort().at(-1) ?? null : null;
};
const iso = (t) => new Date(t * 1000).toISOString();
const r6 = (n) => Math.round(n * 1e6) / 1e6;

if (args.compare) {
  // The fit's points per million tokens beside the dashboard's, per model and kind of token.
  const fit = JSON.parse(fs.readFileSync(args.compare, "utf8"));
  const out = {};
  for (const [name, s] of Object.entries(fit.solves)) {
    if (!s.feasible) { out[name] = { feasible: false, readings: s.readings }; continue; }
    const rows = {};
    for (const e of fit.spec.free) for (const m of e.meters) {
      const key = `${m}/${e.name}`;
      if (!(key in s.point)) continue;
      const now = m === "all_models" ? weights.models[e.model]?.[e.types[0]]?.point ?? null : null;
      const [lo, hi] = s.range[key] ?? [null, null];
      rows[key] = { fitted: r6(s.point[key]), low: lo == null ? null : r6(lo), high: hi == null ? null : r6(hi), dashboard: now == null ? null : r6(now), fitted_over_dashboard: now ? Math.round((s.point[key] / now) * 100) / 100 : null };
    }
    out[name] = { feasible: true, readings: s.readings, segments: s.segments ?? 1, margin: r6(s.margin), weights: rows };
  }
  console.log(JSON.stringify(out, null, 1));
  process.exit(0);
}

if (!args.out) throw new Error("Give --out RUN_DIR");
const doc = await loadDoc(args);
const run = page();
const wk = run("weeks(input)", doc);
const weekOf = (t) => wk.findIndex((w) => t >= w.start && t < w.end);

// Times that may hold use the logs do not.
const dirty = [];
for (const c of doc.cloud) for (const t of c[1]) dirty.push([t - NEAR, t + BUCKET + NEAR]);
for (const r of doc.routines) dirty.push([r[0] - NEAR, r[1] + NEAR]);
for (const g of doc.gaps || []) dirty.push([g[0] - NEAR, g[1] + NEAR]);
let evalRuns = 0;
if (args.evals) {
  const walk = (dir) => fs.readdirSync(dir, { withFileTypes: true }).flatMap((e) =>
    e.isDirectory() ? walk(path.join(dir, e.name)) : e.name === "summary.json" ? [path.join(dir, e.name)] : []);
  for (const file of walk(args.evals)) {
    let s;
    try { s = JSON.parse(fs.readFileSync(file, "utf8")); } catch { continue; }
    // A run billed to an API key moves no plan meter; one that does not say how it was billed is taken as plan use.
    if (s?.run?.billing && s.run.billing !== "subscription") continue;
    const a = Date.parse(s?.usage?.started_at) / 1000, b = Date.parse(s?.usage?.ended_at) / 1000;
    if (!Number.isFinite(a)) continue;
    dirty.push([a - NEAR, (Number.isFinite(b) && b >= a ? b : a) + NEAR]);
    evalRuns++;
  }
}
dirty.sort((a, b) => a[0] - b[0]);
const clean = (a, b) => !dirty.some(([x, y]) => x < b && y > a); // (a, b] holds none

// Rows that touched the plan meter, by five-minute window.
const rows = doc.rows.filter((r) => !doc.duet_credit || r[19] == null);
const unweighted = new Set(rows.filter((r) => r[11] == null || !family(doc.models[r[3]])).map((r) => r[0]));

// Segments: runs of readings with clean, short, same-week steps between them.
const meter = doc.meter.filter((m) => m[1] != null).sort((a, b) => a[0] - b[0]);
const segments = [];
let cur = null;
for (let i = 0; i < meter.length; i++) {
  const m = meter[i], prev = meter[i - 1];
  const ok = prev && m[0] - prev[0] <= MAX_GAP && weekOf(m[0]) === weekOf(prev[0]) && weekOf(m[0]) >= 0 && m[1] >= prev[1] &&
    clean(prev[0] - BUCKET, m[0]) && ![...unweighted].some((t) => t + BUCKET > prev[0] - BUCKET && t < m[0]);
  if (ok && cur) cur.push(m);
  else { if (cur && cur.length >= 2) segments.push(cur); cur = [m]; }
}
if (cur && cur.length >= 2) segments.push(cur);

const calls = [], readings = [], kept = [];
let dropped = 0;
for (const seg of segments) {
  const from = seg[0][0], to = seg.at(-1)[0];
  // A window that ended before the segment's first reading is in its offset; one that reaches into it may not be.
  const inSeg = rows.filter((r) => r[0] + BUCKET > from && r[0] < to);
  const explained = inSeg.reduce((t, r) => t + (r[11] || 0), 0);
  const rose = seg.at(-1)[1] - seg[0][1];
  if (rose - 1 > 2 * explained + 1) { dropped++; continue; }
  const id = `s${kept.length + 1}`;
  kept.push({ id, hours: (to - from) / 3600, rose, explained });
  const byWindow = new Map();
  for (const r of inSeg) {
    const model = family(doc.models[r[3]]), k = `${r[0]}|${model}`;
    if (!byWindow.has(k)) byWindow.set(k, { tag: "log", model, started: iso(r[0]), ended: iso(r[0] + BUCKET), tokens: Object.fromEntries(KINDS.map((x) => [x, 0])), segment: id });
    const c = byWindow.get(k);
    KINDS.forEach((x, i) => { c.tokens[x] += r[6 + i]; });
  }
  calls.push(...byWindow.values());
  for (const m of seg) {
    readings.push({ at: iso(m[0]), meter: "all_models", reader: "usage_endpoint", percent: m[1], segment: id });
    if (m[2] != null) readings.push({ at: iso(m[0]), meter: "fable", reader: "usage_endpoint", percent: m[2], segment: id });
  }
}
calls.sort((a, b) => (a.ended < b.ended ? -1 : a.ended > b.ended ? 1 : 0));

// What to fit: each model with tokens in the run, by kind; uncached input goes with 5-minute writes, as in the kit's
// own runs. Haiku is held at the table, too little of it to fit. Fable is fitted on its own meter too.
const total = {};
for (const c of calls) { total[c.model] ??= Object.fromEntries(KINDS.map((x) => [x, 0])); KINDS.forEach((x) => { total[c.model][x] += c.tokens[x]; }); }
const short = { "claude-opus-5-6": "opus-5-6", "claude-sonnet-5-6": "sonnet-5-6", "claude-opus-5-5": "opus", "claude-sonnet-5-5": "sonnet", "claude-fable-5-2": "fable" };
const free = [], fixed = [];
for (const [model, t] of Object.entries(total)) {
  if (!short[model]) { fixed.push({ model, types: KINDS, meters: ["all_models"], factor: 1.0 }); continue; }
  const meters = model === "claude-fable-5-2" ? ["all_models", "fable"] : ["all_models"];
  const groups = [["output", ["output"]], ["cache_read", ["cache_read"]], ["cache_write_1h", ["cache_write_1h"]], ["cache_write_5m", ["cache_write_5m", "input"]]];
  for (const [name, types] of groups) if (types.some((x) => t[x] > 0)) free.push({ name: `${short[model]}.${name}`, model, types, meters });
}
const spec = { prior: weights.id, charge: "bounds", tolerance: 0.03, free, fixed };

fs.mkdirSync(args.out, { recursive: true });
const lines = (a) => a.map((x) => JSON.stringify(x) + "\n").join("");
fs.writeFileSync(path.join(args.out, "calls.jsonl"), lines(calls));
fs.writeFileSync(path.join(args.out, "readings.jsonl"), lines(readings));
fs.writeFileSync(path.join(args.out, "fit-spec.json"), JSON.stringify(spec, null, 1) + "\n");
const r2 = (n) => Math.round(n * 100) / 100;
console.log(JSON.stringify({
  segments: kept.length, left_out_for_unexplained_rise: dropped, hours: r2(kept.reduce((t, s) => t + s.hours, 0)),
  meter_rise: r2(kept.reduce((t, s) => t + s.rose, 0)), explained_at_dashboard_weights: r2(kept.reduce((t, s) => t + s.explained, 0)),
  calls: calls.length, readings: readings.length, free: free.map((e) => e.name),
  ...(args.evals ? { eval_runs_left_out: evalRuns } : {}),
}, null, 1));
