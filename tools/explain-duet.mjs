// What Claude Duet's credit estimate for one credit week is made of, from the decrypted timeline, to compare with the
// figure Duet itself shows.
// Read-only and offline: it runs week.html's own functions on a document already on disk, calls no model and spends no
// allowance. It prints counts and dollars only, never a session title, name, project or repository, so its output can be
// pasted into an issue.
//
//   node tools/explain-duet.mjs --doc plain.json [--week -1] [--said 322.91 --at 2026-12-05T11:00:00-05:00]
//   node tools/explain-duet.mjs --gist gist.json [--week -1]      (key in AI_USAGE_KEY)
//
// --week -1 is the credit week still running, -2 the one before. --said and --at, Duet's own "used" figure and when it
// was shown, add the estimate up to that time and the ratio, as the collector's calibration would take it.
import fs from "node:fs";
import { args as readArgs, loadDoc } from "./page.mjs";

const args = readArgs();
const weights = JSON.parse(fs.readFileSync(new URL("../collector/timeline-weights.json", import.meta.url), "utf8"));
const doc = await loadDoc(args);
const credit = doc.duet_credit;
if (!credit) throw new Error("This document has no Duet credit: turn on timeline.duetCredit in config.json");

const WEEK = 7 * 86400;
const now = Date.parse(doc.generated_at) / 1000;
const current = credit.reset + Math.floor((now - credit.reset) / WEEK) * WEEK;
const from = current + (Number(args.week ?? -1) + 1) * WEEK, to = from + WEEK;
const said = args.said != null ? Number(args.said) : null, saidAt = args.at ? Date.parse(args.at) / 1000 : null;
if (said != null && !(saidAt >= from && saidAt < to)) throw new Error("--at must be a time with an offset inside the week");

// List prices as the collector takes them (Get-ListCost): a model the table lacks is priced like its family's newest.
const prices = weights.list_usd_per_million.models;
const KINDS = ["input", "cache_write_5m", "cache_write_1h", "cache_read", "output"];
function priceOf(model) {
  const name = String(model).replace(/\[.*\]$/, "").replace(/-\d{8}$/, "");
  if (prices[name]) return prices[name];
  const fam = name.match(/^claude-([a-z]+)-/);
  const near = fam ? Object.keys(prices).filter((k) => k.startsWith(`claude-${fam[1]}-`)).sort() : [];
  return near.length ? prices[near.at(-1)] : null;
}
const r2 = (n) => Math.round(n * 100) / 100;
const add = (map, key, n) => map.set(key, (map.get(key) || 0) + n);

const duet = new Set(doc.sessions.map((s, i) => (s.surface === "duet" ? i : -1)).filter((i) => i >= 0));
const inWeek = (t) => t >= from && t < to && t >= credit.start && t < credit.until;
const byModel = new Map(), byKind = new Map(), byEntry = new Map(), mainModel = new Map();
let rows = 0, unpriced = 0, unpricedTokens = 0, rowsUsd = 0, coveredRows = 0, upTo = 0, sessionsSeen = new Set();
for (const r of doc.rows) {
  if (!duet.has(r[1]) || !inWeek(r[0])) continue;
  rows++; sessionsSeen.add(r[1]);
  const model = doc.models[r[3]], p = priceOf(model), toks = r.slice(6, 11);
  add(mainModel, `${r[1]}|${model}`, toks.reduce((a, b) => a + b, 0));
  if (!p) { unpriced++; unpricedTokens += toks.reduce((a, b) => a + b, 0); continue; }
  let usd = 0;
  toks.forEach((n, i) => { const d = (n / 1e6) * p[KINDS[i]]; usd += d; add(byKind, KINDS[i], d); });
  rowsUsd += usd; add(byModel, model, usd);
  add(byEntry, doc.sessions[r[1]].kind || doc.sessions[r[1]].entrypoint || "unknown", usd);
  if (r[19] != null) coveredRows += r[19];
  if (saidAt != null && r[0] < saidAt) upTo += usd;
}
// A span the service counted beyond a session's log: [from, to, session, points, input, cache write, cache read, output,
// covered]. The collector prices its cache writes at the 5-minute rate; the 1-hour rate is shown beside it.
let spans = 0, spansUsd = 0, spans1h = 0, coveredSpans = 0, spanTokens = [0, 0, 0, 0];
const modelOf = (at) => [...mainModel].filter(([k]) => k.startsWith(at + "|")).sort((a, b) => b[1] - a[1])[0]?.[0].split("|")[1] || "claude-opus-5-5";
for (const g of doc.gaps || []) {
  if (!duet.has(g[2]) || !inWeek(g[0])) continue;
  spans++; sessionsSeen.add(g[2]);
  const p = priceOf(modelOf(g[2]));
  if (!p) continue;
  const [i, w, rd, o] = g.slice(4, 8);
  spanTokens = spanTokens.map((n, k) => n + [i, w, rd, o][k]);
  const base = (i * p.input + rd * p.cache_read + o * p.output) / 1e6;
  spansUsd += base + (w * p.cache_write_5m) / 1e6; spans1h += base + (w * p.cache_write_1h) / 1e6;
  if (g[8] != null) coveredSpans += g[8];
  if (saidAt != null && g[0] < saidAt) upTo += base + (w * p.cache_write_5m) / 1e6;
}
const ratio = (credit.ratios || []).filter(([s]) => s <= from).at(-1);
const iso = (t) => new Date(t * 1000).toISOString();
const out = {
  week: { start: iso(from), end: iso(to), document_as_of: doc.generated_at, complete: doc.complete, pending_cloud: doc.pending_cloud, pending_files: doc.pending_files },
  duet_sessions: sessionsSeen.size,
  estimate_usd: { total: r2(rowsUsd + spansUsd), logged_rows: r2(rowsUsd), service_spans: r2(spansUsd), service_spans_if_1h_writes: r2(spans1h), covered_by_credit: r2(coveredRows + coveredSpans) },
  rows: { count: rows, unpriced, unpriced_tokens: unpricedTokens },
  spans: { count: spans, tokens: { input: spanTokens[0], cache_write: spanTokens[1], cache_read: spanTokens[2], output: spanTokens[3] } },
  by_model_usd: Object.fromEntries([...byModel].sort((a, b) => b[1] - a[1]).map(([k, v]) => [k, r2(v)])),
  by_token_kind_usd: Object.fromEntries(KINDS.map((k) => [k, r2(byKind.get(k) || 0)])),
  by_session_kind_usd: Object.fromEntries([...byEntry].sort((a, b) => b[1] - a[1]).map(([k, v]) => [k, r2(v)])),
  calibration: ratio ? { ratio: Math.round(ratio[1] * 10000) / 10000, from_reading_at: iso(ratio[2]) } : null,
  readings_in_week: (credit.readings || []).filter(([t]) => t >= from && t < to).map(([t, used, est]) => ({ at: iso(t), duet_used: r2(used), estimate_then: r2(est) })),
};
if (said != null) out.said = { at: iso(saidAt), duet_used: said, estimate_then: r2(upTo), gap: r2(said - upTo), ratio: upTo > 0 ? Math.round((said / upTo) * 10000) / 10000 : null };
console.log(JSON.stringify(out, null, 2));
