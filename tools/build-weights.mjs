// Builds collector/timeline-weights.json, which the collector reads, from two inputs and nothing else:
//   - claude-plan-usage-estimator's files pinned under tests/fixtures/usage-core/ (see usage-core.lock.json): the table
//     index (which table prices from when, and its dollars a point), the accepted weight tables (of which only each
//     all-models weight's point and basis are kept, since the collector uses only the single value) and the list prices,
//   - tools/weights-input.json, which holds what this repo owns: the ids of the tables it accepts, the id of the price
//     file and the wording. It holds no number.
// The top-level `id`, `usd_per_point` and `models` are the newest accepted table's, for readers that take that one
// (tools/*.mjs); `tables` holds every accepted table, oldest first, and the collector picks one by the time of a call.
// The committed file must equal a fresh build (tests/usage-core.test.mjs). To accept another table, vendor it (and
// update the lock), add its id to the input file, then run this script.
//
//   node tools/build-weights.mjs            writes collector/timeline-weights.json
//   node tools/build-weights.mjs --check    exits 1 when the committed file differs from a fresh build
import fs from "node:fs";
import { fileURLToPath } from "node:url";

const root = new URL("../", import.meta.url);
const OUT = new URL("collector/timeline-weights.json", root);
const CORE = "tests/fixtures/usage-core/usage_weights/data";
const KINDS = ["input", "output", "cache_read", "cache_write_5m", "cache_write_1h"];

const readJson = (rel) => JSON.parse(fs.readFileSync(new URL(rel, root), "utf8"));

function modelsOf(table) {
  const models = {};
  for (const [name, row] of Object.entries(table.meters.all_models.models)) {
    models[name] = {};
    for (const kind of KINDS) {
      const w = row[kind];
      if (!w || typeof w.point !== "number" || typeof w.basis !== "string") throw new Error(`table ${table.id}: ${name} has no ${kind} point and basis`);
      models[name][kind] = { point: w.point, basis: w.basis };
    }
  }
  return models;
}

// The collector prices a call on a model the table in force lacks at the earliest later table that has its row, and
// names that later table for the hour in usage-hourly.json, so a reader prices the hour's other calls at it too. That
// is true only while a table that lends a row holds every row of the table it lends to, unchanged, at the same rate.
export function assertLendersAgree(tables) {
  const lends = (i, j) => Object.keys(tables[j].models).some((m) => !tables.slice(i, j).some((t) => t.models[m]));
  for (let j = 1; j < tables.length; j++) {
    for (let i = 0; i < j; i++) {
      if (!lends(i, j)) continue;
      const [a, b] = [tables[i], tables[j]];
      if (a.usd_per_point !== b.usd_per_point) throw new Error(`table ${b.id} lends to ${a.id} at another usd_per_point`);
      for (const [name, row] of Object.entries(a.models)) {
        if (JSON.stringify(row) !== JSON.stringify(b.models[name])) throw new Error(`table ${b.id} lends to ${a.id} but ${name}'s row differs`);
      }
    }
  }
}

export function build() {
  const input = readJson("tools/weights-input.json");
  const index = readJson(`${CORE}/index.json`);
  for (const id of input.tables) if (!index.tables.some((e) => e.id === id)) throw new Error(`the pinned index has no table ${id}`);
  const tables = index.tables.filter((e) => input.tables.includes(e.id)).map((e) => {
    const table = readJson(`${CORE}/weights/${e.id}.json`);
    if (table.id !== e.id) throw new Error(`pinned table is ${table.id}, the index names ${e.id}`);
    return { id: e.id, effective: e.effective, usd_per_point: e.usd_per_point, models: modelsOf(table) };
  });
  assertLendersAgree(tables);
  const newest = tables[tables.length - 1];
  const prices = readJson(`${CORE}/prices/${input.prices}.json`);
  const list = {};
  for (const name of Object.keys(newest.models)) {
    const p = prices.models[name];
    if (p) list[name] = { input: p.input, cache_write_5m: p.cache_write_5m, cache_write_1h: p.cache_write_1h, cache_read: p.cache_read, output: p.output };
  }
  return {
    id: newest.id,
    source: `usage-weights table ${newest.id} (Apache-2.0), ${input.source}`,
    unit: input.unit,
    usd_per_point: newest.usd_per_point,
    list_usd_per_million: { source: input.list_prices_source, models: list },
    models: newest.models,
    tables,
  };
}

// One space per level, as the file has always been written; a row of plain numbers (a list price) stays on one line.
function format(value, level = 0) {
  if (value === null || typeof value !== "object") return JSON.stringify(value);
  const pad = " ".repeat(level + 1);
  if (Array.isArray(value)) return `[\n${value.map((v) => pad + format(v, level + 1)).join(",\n")}\n${" ".repeat(level)}]`;
  const entries = Object.entries(value);
  if (entries.every(([, v]) => typeof v === "number")) return `{ ${entries.map(([k, v]) => `${JSON.stringify(k)}: ${v}`).join(", ")} }`;
  return `{\n${entries.map(([k, v]) => `${pad}${JSON.stringify(k)}: ${format(v, level + 1)}`).join(",\n")}\n${" ".repeat(level)}}`;
}

export const text = () => format(build());

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const fresh = text();
  if (process.argv.includes("--check")) {
    const have = fs.readFileSync(OUT, "utf8").replace(/\r\n?/g, "\n");
    if (have !== fresh) {
      console.error("collector/timeline-weights.json differs from a fresh build; run node tools/build-weights.mjs");
      process.exit(1);
    }
  } else {
    fs.writeFileSync(OUT, fresh);
  }
}
