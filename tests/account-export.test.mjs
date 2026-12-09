import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { page } from "../tools/page.mjs";

// The account export's hourly file (docs/ports/account-export.md): the schema and its cases, and one real pair of files
// from one run of the collector (the timeline document and the export beside it), against which the sums the page
// promises are checked. collector/tests/Timeline.Tests.ps1 makes the pair again and requires it to be what the
// collector writes.

const here = new URL("./fixtures/ports/account-export/", import.meta.url);
const portDoc = new URL("../docs/ports/account-export.md", import.meta.url);
const tool = fileURLToPath(new URL("../tools/explain-inferred.mjs", import.meta.url));
const schema = JSON.parse(fs.readFileSync(new URL("schema.json", here), "utf8"));
const load = (name) => JSON.parse(fs.readFileSync(new URL(name, here), "utf8"));
const cases = fs.readdirSync(here).filter((n) => /^(valid|invalid)-.*\.json$/.test(n)).sort();
const exported = load("open-weeks.usage-hourly.json");
const timeline = load("open-weeks.timeline.json");
const HOUR = 3600;
const epoch = (iso) => Date.parse(iso) / 1000;

// ---- a small validator for the keywords the schema uses (the repo has no schema library and takes none) ----
const KEYWORDS = new Set(["$schema", "$id", "$defs", "$ref", "title", "description", "type", "const", "properties", "required",
  "additionalProperties", "patternProperties", "maxProperties", "enum", "items", "minItems", "maxItems", "minimum", "maximum",
  "maxLength", "pattern"]);

function typeOk(type, v) {
  switch (type) {
    case "object": return v !== null && typeof v === "object" && !Array.isArray(v);
    case "array": return Array.isArray(v);
    case "string": return typeof v === "string";
    case "number": return typeof v === "number" && Number.isFinite(v);
    case "boolean": return typeof v === "boolean";
    case "integer": return typeof v === "number" && Number.isInteger(v);
    default: throw new Error(`unsupported type ${type}`);
  }
}

// Returns a list of { path, message }. A path is `usage_feed.records[0].spans`; the file itself is "".
function validate(node, value, path = "", root = node) {
  const errors = [];
  const bad = (message, at = path) => errors.push({ path: at, message });
  for (const key of Object.keys(node)) if (!KEYWORDS.has(key)) throw new Error(`the test's validator does not support "${key}"`);
  if (node.$ref) {
    const target = node.$ref.replace(/^#\//, "").split("/").reduce((n, k) => n[k], root);
    return validate(target, value, path, root);
  }
  if ("const" in node && value !== node.const) bad(`expected ${JSON.stringify(node.const)}`);
  if (node.enum && !node.enum.includes(value)) bad(`expected one of ${node.enum.join(", ")}`);
  if (node.type && !typeOk(node.type, value)) { bad(`expected ${node.type}`); return errors; }
  if (typeof value === "number") {
    if ("minimum" in node && value < node.minimum) bad("below the minimum");
    if ("maximum" in node && value > node.maximum) bad("above the maximum");
  }
  if (typeof value === "string") {
    if ("maxLength" in node && [...value].length > node.maxLength) bad("too long");
    if (node.pattern && !new RegExp(node.pattern, "u").test(value)) bad("does not match its pattern");
  }
  if (Array.isArray(value)) {
    if ("minItems" in node && value.length < node.minItems) bad("too few items");
    if ("maxItems" in node && value.length > node.maxItems) bad("too many items");
    if (node.items) value.forEach((v, i) => errors.push(...validate(node.items, v, `${path}[${i}]`, root)));
  }
  if (value !== null && typeof value === "object" && !Array.isArray(value)) {
    const keys = Object.keys(value);
    for (const k of node.required ?? []) if (!(k in value)) bad(`missing ${k}`);
    if ("maxProperties" in node && keys.length > node.maxProperties) bad("too many properties");
    const patterns = Object.entries(node.patternProperties ?? {}).map(([p, s]) => [new RegExp(p, "u"), s]);
    for (const k of keys) {
      const at = path ? `${path}.${k}` : k;
      const subs = [];
      if (node.properties?.[k]) subs.push(node.properties[k]);
      for (const [re, s] of patterns) if (re.test(k)) subs.push(s);
      if (subs.length) subs.forEach((s) => errors.push(...validate(s, value[k], at, root)));
      else if (node.additionalProperties === false) bad(`unexpected key ${k}`);
    }
  }
  return errors;
}


// ---- the schema and its cases ----
test("every case agrees with the schema as its name says", () => {
  assert.ok(cases.filter((n) => n.startsWith("valid-")).length >= 5);
  assert.ok(cases.filter((n) => n.startsWith("invalid-")).length >= 15);
  for (const name of cases) {
    const errors = validate(schema, load(name));
    assert.equal(errors.length === 0, name.startsWith("valid-"), `${name}: ${JSON.stringify(errors)}`);
  }
});

test("the export of the pair agrees with the schema", () => {
  assert.deepEqual(validate(schema, exported), []);
});

// ---- the rules the schema cannot state (docs/ports/account-export.md, "Checks beyond the schema") ----
function beyondSchema(file) {
  const found = [];
  const from = epoch(file.from), to = epoch(file.to);
  if (!(from <= to)) found.push("span");
  for (let i = 1; i < file.tables.length; i++) if (!(epoch(file.tables[i - 1].from) < epoch(file.tables[i].from))) found.push("tables-order");
  const hours = (map, label) => {
    const keys = Object.keys(map);
    if (keys.join() !== [...keys].sort().join()) found.push(`${label}-order`);
    for (const k of keys) if (!(epoch(k) + HOUR > from && epoch(k) <= to)) found.push(`${label}-span`);
  };
  hours(file.logged, "logged");
  for (const [name, feed] of Object.entries(file.feeds)) {
    hours(feed.by_hour, name);
    for (const [h, points] of Object.entries(feed.by_hour)) {
      if (!(h in file.logged)) found.push(`${name}-not-in-logged`);
      else if (points > file.logged[h] * (1 + 1e-9)) found.push(`${name}-above-logged`);
    }
  }
  return found;
}

test("every valid case and the pair keep the rules the schema cannot state", () => {
  for (const name of cases.filter((n) => n.startsWith("valid-"))) assert.deepEqual(beyondSchema(load(name)), [], name);
  assert.deepEqual(beyondSchema(exported), []);
});

test("the checks beyond the schema find what they say", () => {
  const base = () => structuredClone(load("valid-one-feed.json"));
  const unordered = base(); unordered.logged = { "2026-12-09T09:00:00Z": 1, "2026-12-08T14:00:00Z": 3.25 };
  assert.deepEqual(beyondSchema(unordered), ["logged-order"]);
  const outside = base(); outside.logged = { "2026-11-29T09:00:00Z": 1, ...outside.logged };
  assert.deepEqual(beyondSchema(outside), ["logged-span"]);
  const above = base(); above.feeds["public-results"].by_hour["2026-12-08T14:00:00Z"] = 4;
  assert.deepEqual(beyondSchema(above), ["public-results-above-logged"]);
  const missing = base(); missing.feeds["public-results"].by_hour["2026-12-09T10:00:00Z"] = 0.5;
  assert.deepEqual(beyondSchema(missing), ["public-results-not-in-logged"]);
  const late = base(); late.tables.push({ id: "x", usd_per_point: 1, from: "2026-11-01T00:00:00Z" });
  assert.deepEqual(beyondSchema(late), ["tables-order"]);
});

// ---- the sums the page promises, on the pair ----
// What the Week page's estimate holds of the document (week.html, entries()): its rows at the weights (place 11), without
// what Claude Duet's credit paid for (place 19), and each cloud routine run at its dollars over the table's rate, spread
// evenly over the five-minute buckets it lasted (at most 288). Inferred use is made from the meter and is in neither.
const BUCKET = 300;
const logged = timeline.rows.filter((r) => r[11] != null && !(r.length > 19 && r[19] != null));
const hourOf = (t) => t - (t % HOUR);
function pageEstimate(doc) {
  const parts = doc.rows.filter((r) => r[11] != null && !(r.length > 19 && r[19] != null)).map((r) => [r[0], r[11]]);
  for (const [start, end, , , usd] of doc.routines) {
    if (usd == null) continue;
    const first = start - (start % BUCKET), n = Math.min(288, Math.max(1, Math.ceil((end - first) / BUCKET)));
    for (let k = 0; k < n; k++) parts.push([first + k * BUCKET, usd / doc.usd_per_point / n]);
  }
  return parts;
}
const iso = (t) => new Date(t * 1000).toISOString().replace(".000Z", "Z");
const sum = (a) => a.reduce((t, x) => t + x, 0);
const near = (a, b) => Math.abs(a - b) <= 1e-9 * Math.max(1, Math.abs(a), Math.abs(b));

test("the hours add up to the timeline document's unscaled points for the same span, and hour by hour", () => {
  assert.ok(logged.length > 8);
  assert.equal(timeline.routines.length, 2);
  assert.ok(timeline.routines.some((r) => r[4] == null) && timeline.routines.some((r) => r[4] > 0));
  const parts = pageEstimate(timeline);
  assert.ok(parts.length > logged.length);
  assert.ok(near(sum(Object.values(exported.logged)), sum(parts.map((p) => p[1]))));
  const want = new Map();
  for (const [t, p] of parts) want.set(iso(hourOf(t)), (want.get(iso(hourOf(t))) ?? 0) + p);
  assert.deepEqual([...want.keys()].sort(), Object.keys(exported.logged));
  for (const [h, p] of want) assert.ok(near(exported.logged[h], p), h);
  assert.equal(exported.from, "2026-09-21T00:00:00Z");
  assert.equal(exported.generated_at, timeline.generated_at.replace(/\.\d+/, ""));
  assert.equal(epoch(exported.from), timeline.from);
});

test("the hours are the page's own entries(), summed by UTC hour, before the page scales them", () => {
  // week.html's script run as it is (tools/page.mjs): entries() is what its estimate is made of.
  const run = page();
  const list = run("entries(input)", run("validate(input)", structuredClone(timeline)));
  const byHour = new Map();
  // A routine run with no cost is an entry of no points, and an hour of none is absent from the file.
  for (const e of list.filter((x) => x.points > 0)) byHour.set(iso(hourOf(e.t)), (byHour.get(iso(hourOf(e.t))) ?? 0) + e.points);
  assert.deepEqual([...byHour.keys()].sort(), Object.keys(exported.logged));
  for (const [h, p] of byHour) assert.ok(near(exported.logged[h], p), h);
});

test("a routine run of one hour is in both hours it lasted, and in no feed", () => {
  const run = timeline.routines.find((r) => r[4] > 0);
  assert.equal(run[1] - run[0], HOUR);
  const own = run[4] / timeline.usd_per_point;
  const first = hourOf(run[0]);
  const here = (h) => exported.logged[iso(h)] ?? 0;
  assert.ok(here(first) > 0 && here(first + HOUR) > 0);
  assert.ok(near(here(first) + here(first + HOUR), own) );
  for (const f of Object.values(exported.feeds)) assert.ok(!(iso(first) in f.by_hour) && !(iso(first + HOUR) in f.by_hour));
});

test("the logged hours leave out what Claude Duet's credit paid for, and a row the table does not price", () => {
  // The pair holds neither, so the rule is tested on the same rows with one of each added by hand.
  const rows = [...timeline.rows, [...timeline.rows[0].slice(0, 11), null, 0, [], [], "", "", 0, 0], [...timeline.rows[0].slice(0, 19), 0.4]];
  rows[rows.length - 1][11] = 99;
  const kept = rows.filter((r) => r[11] != null && !(r.length > 19 && r[19] != null));
  assert.equal(kept.length, logged.length);
  assert.equal(rows.filter((r) => r.length > 19 && r[19] != null && r[11] === 99).length, 1);
});

// A week as the page draws it, and the points of its eval runs, from the repository's own tool.
function week(day) {
  const out = spawnSync(process.execPath, [tool, "--doc", fileURLToPath(new URL("open-weeks.timeline.json", here)), "--week", day], { encoding: "utf8" });
  assert.equal(out.status, 0, out.stderr);
  const r = JSON.parse(out.stdout);
  return { start: epoch(r.week.start), end: epoch(r.week.end), evalRuns: r.eval_runs };
}

test("a week of the sources' hours adds up to that week's eval_runs block, with the runs of a source with no name", () => {
  // `r-e` is read by the source with no name (tests/fixtures/ports/account-export/README.md), so it is in the block of
  // the document and in no feed.
  const unnamed = new Set(["r-e"]);
  const harness = (r) => r[2] >= 0 && timeline.agents[r[2]].harness && r[11] != null && !(r.length > 19 && r[19] != null);
  let checked = 0;
  for (const day of ["2026-09-21", "2026-09-28"]) {
    const w = week(day);
    const inWeek = (t) => t >= w.start && t < w.end;
    const named = sum(Object.values(exported.feeds).flatMap((f) => Object.entries(f.by_hour).filter(([h]) => inWeek(epoch(h))).map(([, p]) => p)));
    const without = sum(timeline.rows.filter((r) => harness(r) && inWeek(r[0]) && unnamed.has(timeline.agents[r[2]].desc.split(" ").at(-1))).map((r) => r[11]));
    // The tool prints the block to the hundredth.
    assert.ok(Math.abs(named + without - w.evalRuns.points_at_weights) <= 0.005 + 1e-9, `${day}: ${named} + ${without} for ${w.evalRuns.points_at_weights}`);
    assert.ok(w.evalRuns.points_at_weights > 1, day);
    checked++;
  }
  assert.equal(checked, 2);
  // Both named sources are in a week, and the one with no name is not in any.
  assert.deepEqual(Object.keys(exported.feeds).sort(), ["other-results", "public-results"]);
  assert.ok(!("2026-10-01T03:00:00Z" in exported.feeds["public-results"].by_hour) && "2026-10-01T03:00:00Z" in exported.logged);
});

test("a run read by two sources is in the hours of the first to read it only", () => {
  const hour = "2026-09-30T09:00:00Z";
  assert.ok(hour in exported.feeds["public-results"].by_hour);
  assert.ok(!(hour in exported.feeds["other-results"].by_hour));
  assert.ok(near(exported.logged[hour], exported.feeds["public-results"].by_hour[hour]));
});

// ---- numbers, times and the sources' own names, and no other system's ----
test("the file holds nothing that names work: only its own keys, numbers, times, and the names of sources", () => {
  const keys = new Set(["schema", "generated_at", "tables", "id", "usd_per_point", "from", "to", "complete", "logged", "feeds", "readings",
    "files", "mismatched", "not_compared", "sealed_weeks", "by_hour", "compared", "disagree"]);
  const walk = (node, path, where) => {
    if (Array.isArray(node)) return node.forEach((x, i) => walk(x, `${path}[${i}]`, where));
    if (node !== null && typeof node === "object") {
      for (const [k, v] of Object.entries(node)) {
        // A key is one of the port's own, an hour, or the name of a source (the keys of `feeds`).
        const own = keys.has(k) || /^\d{4}-\d{2}-\d{2}T\d{2}:00:00Z$/.test(k) || (path === "feeds" && /^[a-z][a-z0-9-]{0,31}$/.test(k));
        assert.ok(own, `${path}.${k}`);
        walk(v, path ? `${path}.${k}` : k, where);
      }
      return;
    }
    assert.ok(["number", "boolean"].includes(typeof node) || (typeof node === "string" && /^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z|[A-Za-z0-9][A-Za-z0-9._-]{0,63})$/.test(node)), `${path}: ${node}`);
  };
  for (const name of cases.filter((n) => n.startsWith("valid-"))) walk(load(name), "", name);
  walk(exported, "", "pair");
  const text = fs.readFileSync(new URL("open-weeks.usage-hourly.json", here), "utf8");
  for (const word of ["cse_", "session", "sample", "r-a", "r-e", "title", "routine"]) assert.ok(!text.includes(word), word);
});

test("the port's files never name the system that writes the file's sources", () => {
  const files = [portDoc, ...fs.readdirSync(here).filter((n) => !n.startsWith("open-weeks.timeline")).map((n) => new URL(n, here))];
  for (const f of files) {
    const text = fs.readFileSync(f, "utf8");
    assert.ok(!/skills-evals|loop_status|self-improvement|forecast|harness/i.test(text), fileURLToPath(f));
  }
});
