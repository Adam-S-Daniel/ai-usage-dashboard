import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";

// The usage feed port (docs/ports/usage-feed.md): the schema, and the fixtures that both readers must reproduce.
// No reader exists yet, so this checks the fixtures against the schema as their names say, checks each expected-rows
// file against itself, and keeps the port files free of any name of the system that writes the feed.

const here = new URL("./fixtures/ports/usage-feed/", import.meta.url);
const portDir = new URL("../docs/ports/", import.meta.url);
const schema = JSON.parse(fs.readFileSync(new URL("schema.json", here), "utf8"));
const load = (name) => JSON.parse(fs.readFileSync(new URL(name, here), "utf8"));
const names = fs.readdirSync(here).filter((n) => n.endsWith(".summary.json")).map((n) => n.slice(0, -".summary.json".length)).sort();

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

// ---- the rules the schema cannot state (docs/ports/usage-feed.md, "Checks beyond the schema") ----
const modelName = (m) => m.replace(/\[.*\]$/, "").replace(/-\d{8}$/, "");
function beyondSchema(block) {
  const found = [];
  if (Buffer.byteLength(JSON.stringify(block), "utf8") > 16384) found.push("size");
  const ids = new Set();
  for (const r of block.records) {
    if (ids.has(r.id)) found.push("record-id-twice");
    ids.add(r.id);
    for (const [a, b] of r.spans) if (Date.parse(b) < Date.parse(a)) found.push("span-order");
    const seen = new Set();
    for (const u of r.usage ?? []) {
      if (seen.has(modelName(u.model))) found.push("model-twice");
      seen.add(modelName(u.model));
    }
  }
  const times = [...(block.readings ?? []).map((x) => x.at), ...block.records.flatMap((r) => r.spans.flat())];
  if (times.some((t) => Number.isNaN(Date.parse(t)))) found.push("time");
  return [...new Set(found)];
}

test("the schema is draft 2020-12 and uses only keywords the test's validator checks", () => {
  assert.equal(schema.$schema, "https://json-schema.org/draft/2020-12/schema");
  validate(schema.$defs.block, { v: 1 }, "", schema); // throws on an unsupported keyword
  for (const def of Object.values(schema.$defs)) validate(def, {}, "", schema);
});

test("the schema states every cap of the port", () => {
  const { block, record, tags } = schema.$defs;
  assert.equal(block.properties.records.maxItems, 8);
  assert.equal(record.properties.usage.maxItems, 8);
  assert.equal(record.properties.spans.maxItems, 64);
  assert.equal(tags.maxProperties, 8);
  assert.deepEqual(Object.keys(tags.patternProperties), ["^[a-z][a-z0-9_]{0,23}$"]);
  assert.equal(Object.values(tags.patternProperties)[0].maxLength, 96);
  assert.equal(block.properties.v.const, 1);
  assert.deepEqual(block.properties.location.enum, ["cloud", "local"]);
});

test("the fixtures cover each case the port names", () => {
  for (const n of ["valid-single-record", "valid-multi-span-sharing", "valid-no-usage-priced-from-cost", "valid-unknown-model-priced-from-cost",
    "valid-unpriced", "valid-billing-api", "valid-billing-absent", "valid-publisher-mismatch", "valid-publisher-other-table",
    "valid-caps-at-limit", "valid-at-size-cap", "valid-ignored-tag", "valid-tags-out-of-shape", "valid-location-cloud", "valid-location-local",
    "valid-location-ignored-with-session", "valid-no-session", "invalid-location-value", "invalid-unknown-version", "invalid-too-many-records", "invalid-too-many-usage-entries",
    "invalid-too-many-spans", "invalid-too-many-tags", "limit-over-size-cap"]) assert.ok(names.includes(n), n);
  for (const n of names) assert.match(n, /^(valid|invalid|limit)-/, n);
});

for (const name of names) {
  test(`fixture ${name} is ${name.split("-")[0] === "valid" ? "accepted" : "refused"} as its name says`, () => {
    const summary = load(`${name}.summary.json`);
    const expected = load(`${name}.expected.json`);
    assert.ok(Object.keys(summary).some((k) => k !== "usage_feed"), "a fixture carries top-level keys the reader must ignore");
    const errors = validate(schema, summary);
    const extra = beyondSchema(summary.usage_feed);
    if (name.startsWith("valid-")) {
      assert.deepEqual(errors, []);
      assert.deepEqual(extra, []);
      assert.equal(expected.is_feed, true);
    } else if (name.startsWith("invalid-")) {
      assert.ok(errors.length > 0, "the schema must refuse it");
      assert.ok(errors.some((e) => e.path === expected.fails_at), `${expected.fails_at} not among ${JSON.stringify(errors)}`);
      assert.equal(expected.is_feed, false);
    } else {
      assert.deepEqual(errors, [], "the schema alone cannot refuse it");
      assert.deepEqual(extra, [expected.rule]);
      assert.equal(expected.is_feed, false);
    }
  });
}

test("the size-cap fixtures sit one byte either side of 16 KB as compact JSON", () => {
  const bytes = (n) => Buffer.byteLength(JSON.stringify(load(`${n}.summary.json`).usage_feed), "utf8");
  assert.equal(bytes("valid-at-size-cap"), 16384);
  assert.equal(bytes("limit-over-size-cap"), 16385);
});

// ---- the expected rows hold together: they are derived by tools/feed-fixture-rows.py, and this catches a file edited by hand ----
const TOKEN_KEYS = ["input", "output", "cache_read", "cache_write_5m", "cache_write_1h"];
const near = (a, b) => Math.abs(a - b) <= 1e-9 * Math.max(1, Math.abs(a), Math.abs(b));

for (const name of names.filter((n) => n.startsWith("valid-"))) {
  test(`expected rows of ${name} conserve tokens, calls and points`, () => {
    const block = load(`${name}.summary.json`).usage_feed;
    const exp = load(`${name}.expected.json`);
    assert.equal(exp.counted, block.billing === "subscription");
    assert.equal(exp.group, block.group);
    if (!exp.counted) {
      assert.deepEqual(exp.rows, []);
      assert.deepEqual(exp.hourly, []);
      assert.equal(exp.compare, null);
      return;
    }
    // Per record and model name: the rows hold the entry's tokens (an unsplit write counted as a 5-minute one), and the record's calls.
    for (const rec of block.records) {
      const rows = exp.rows.filter((r) => r.record === rec.id);
      const sum = (key) => rows.reduce((s, r) => s + (typeof key === "function" ? key(r) : r.tokens[key]), 0);
      if (rec.usage) {
        for (const u of rec.usage) {
          const mine = rows.filter((r) => r.model === modelName(u.model));
          for (const k of TOKEN_KEYS) {
            const want = (u.tokens[k] ?? 0) + (k === "cache_write_5m" ? (u.tokens.cache_write ?? 0) : 0);
            assert.equal(mine.reduce((s, r) => s + r.tokens[k], 0), want, `${rec.id} ${u.model} ${k}`);
          }
        }
      } else {
        assert.ok(rows.every((r) => r.model === "" && TOKEN_KEYS.every((k) => r.tokens[k] === 0)));
      }
      const filed = sum((r) => r.calls);
      const turns = rec.calls || rec.spans.length;
      const named = rec.usage ? rec.usage.filter((u) => Object.values(u.tokens).some((n) => n > 0) || u.cost_usd > 0).length : (rec.cost_usd > 0 && rec.calls > 0 ? 1 : 0);
      assert.equal(filed, named ? Math.max(1, turns - (named - 1)) + (named - 1) : 0, `${rec.id} calls`);
      if (!named) assert.deepEqual(rows, [], `${rec.id} files nothing`);
    }
    // A row says what it is known by: the four tags the reader keeps, in the shape the collector takes, and no other key.
    const SHAPE = { target: /^[A-Za-z0-9][A-Za-z0-9._:-]{0,79}$/, arm: /^[A-Za-z0-9][A-Za-z0-9._-]{0,47}$/, effort: /^[a-z]{1,12}$/ };
    for (const r of exp.rows) {
      assert.equal(r.tags, undefined);
      const rec = block.records.find((x) => x.id === r.record);
      const t = { ...(block.tags ?? {}), ...(rec.tags ?? {}) };
      const named = (t.subject === "skill" || t.subject === "guidance") && SHAPE.target.test(t.target ?? "");
      assert.equal(r.subject, named ? t.subject : "");
      assert.equal(r.target, named ? t.target : "");
      assert.equal(r.arm, SHAPE.arm.test(t.arm ?? "") ? t.arm : "");
      assert.equal(r.effort, SHAPE.effort.test(t.effort ?? "") && t.effort !== "advisor" ? t.effort : "");
    }
    // The place of a piece of work with no session: its own location; with a session, the session's (cloud).
    assert.equal(exp.place, block.session ? "cloud" : block.location === "cloud" ? "cloud" : null);
    // Hourly points are the rows' points, hour by hour.
    const hours = new Map();
    for (const r of exp.rows) {
      const hour = new Date(Math.floor(Date.parse(r.bucket) / 3600000) * 3600000).toISOString().replace(".000Z", "Z");
      const h = hours.get(hour) ?? { tokens: 0, dollars: 0, unpriced: 0 };
      if (r.basis === "tokens") h.tokens += r.points;
      else if (r.basis === "dollars") h.dollars += r.points;
      else { assert.equal(r.basis, "none"); assert.equal(r.points, null); h.unpriced += r.calls; }
      hours.set(hour, h);
    }
    assert.deepEqual(exp.hourly.map((h) => h.hour), [...hours.keys()].sort());
    for (const h of exp.hourly) {
      const w = hours.get(h.hour);
      assert.ok(near(h.points_tokens, w.tokens) && near(h.points_dollars, w.dollars) && near(h.points, w.tokens + w.dollars), h.hour);
      assert.equal(h.unpriced_calls, w.unpriced);
    }
    // A dollar-priced row is its dollars over the table's usd_per_point.
    for (const r of exp.rows.filter((x) => x.basis === "dollars")) {
      assert.ok(near(r.points, r.usd / exp.usd_per_point));
      assert.equal(r.assumed, 1, "a row priced from dollars is marked as resting wholly on assumed weights");
    }
    for (const r of exp.rows.filter((x) => x.basis !== "dollars")) assert.equal(r.assumed, undefined);
    // The publisher check.
    const pub = block.publisher;
    assert.equal(exp.compare === null, pub === undefined);
    if (pub) {
      assert.equal(exp.compare.publisher_token_points, pub.token_points);
      if (exp.compare.result === "not_compared") assert.equal(exp.compare.reader_token_points, null);
      else {
        const mine = exp.rows.filter((r) => r.basis === "tokens").reduce((s, r) => s + r.points, 0);
        assert.ok(near(mine, exp.compare.reader_token_points));
        const differs = Math.abs(mine - pub.token_points) > 0.001 * Math.max(mine, pub.token_points);
        assert.equal(exp.compare.result, differs ? "mismatched" : "match");
      }
    }
  });
}

test("an ignored tag changes nothing a reader files", () => {
  const a = load("valid-single-record.expected.json");
  const b = load("valid-ignored-tag.expected.json");
  assert.deepEqual(b.rows, a.rows);
  assert.deepEqual(b.hourly, a.hourly);
  assert.deepEqual(b.compare, a.compare);
  const sum = load("valid-ignored-tag.summary.json").usage_feed;
  assert.ok(Object.keys(sum.tags).some((k) => !["subject", "target", "arm", "effort"].includes(k)));
  assert.ok(Object.keys(sum.records[0].tags).length > 0);
});

test("the port's files never name the system that writes the feed", () => {
  const files = [new URL("usage-feed.md", portDir), ...fs.readdirSync(here).map((n) => new URL(n, here))];
  for (const f of files) {
    const text = fs.readFileSync(f, "utf8");
    assert.doesNotMatch(text, /skills-evals|\bevals?\b|harness|self-improvement/i, f.pathname);
  }
});
