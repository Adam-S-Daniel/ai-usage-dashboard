// Builds collector/timeline-weights.json, which the collector reads, from two inputs and nothing else:
//   - the weight table pinned under tests/fixtures/usage-core/ (claude-plan-usage-estimator, see usage-core.lock.json),
//     of which only each all-models weight's point and basis are kept (the collector uses only the single value), and
//   - tools/weights-input.json, which holds what this repo owns and the table does not carry: the table's id, the
//     source and unit wording, usd_per_point and the list prices in dollars.
// The committed file must equal a fresh build (tests/usage-core.test.mjs). To move to another pinned table, change
// both the vendored files (and their lock) and the "table" in the input file, then run this script.
//
//   node tools/build-weights.mjs            writes collector/timeline-weights.json
//   node tools/build-weights.mjs --check    exits 1 when the committed file differs from a fresh build
import fs from "node:fs";
import { fileURLToPath } from "node:url";

const root = new URL("../", import.meta.url);
const OUT = new URL("collector/timeline-weights.json", root);
const KINDS = ["input", "output", "cache_read", "cache_write_5m", "cache_write_1h"];

const readJson = (rel) => JSON.parse(fs.readFileSync(new URL(rel, root), "utf8"));

export function build() {
  const input = readJson("tools/weights-input.json");
  const table = readJson(`tests/fixtures/usage-core/usage_weights/data/weights/${input.table}.json`);
  if (table.id !== input.table) throw new Error(`pinned table is ${table.id}, tools/weights-input.json names ${input.table}`);
  const models = {};
  for (const [name, row] of Object.entries(table.meters.all_models.models)) {
    models[name] = {};
    for (const kind of KINDS) {
      const w = row[kind];
      if (!w || typeof w.point !== "number" || typeof w.basis !== "string") throw new Error(`table ${table.id}: ${name} has no ${kind} point and basis`);
      models[name][kind] = { point: w.point, basis: w.basis };
    }
  }
  for (const name of Object.keys(input.list_usd_per_million.models)) {
    if (!models[name]) throw new Error(`list prices name ${name}, which the pinned table has no weights for`);
  }
  return {
    id: table.id,
    source: input.source,
    unit: input.unit,
    usd_per_point: input.usd_per_point,
    list_usd_per_million: input.list_usd_per_million,
    models,
  };
}

// One space per level, as the file has always been written; a row of plain numbers (a list price) stays on one line.
function format(value, level = 0) {
  if (value === null || typeof value !== "object") return JSON.stringify(value);
  const entries = Object.entries(value);
  if (entries.every(([, v]) => typeof v === "number")) return `{ ${entries.map(([k, v]) => `${JSON.stringify(k)}: ${v}`).join(", ")} }`;
  const pad = " ".repeat(level + 1);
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
