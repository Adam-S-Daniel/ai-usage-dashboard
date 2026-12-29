// The vendored usage core (claude-plan-usage-estimator's weight table and test vectors) matches its lock, and the
// collector's weights file is what tools/build-weights.mjs builds from it.
import test from "node:test";
import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { assertLendersAgree, build, text } from "../tools/build-weights.mjs";

const core = fileURLToPath(new URL("./fixtures/usage-core/", import.meta.url));
const lockName = "usage-core.lock.json";

function filesUnder(dir, base = dir) {
  return fs.readdirSync(dir, { withFileTypes: true }).flatMap((e) => {
    const p = path.join(dir, e.name);
    return e.isDirectory() ? filesUnder(p, base) : [path.relative(base, p).split(path.sep).join("/")];
  });
}

// What is wrong with a vendored folder against its lock, as a list of sentences (empty when it matches).
function lockProblems(dir) {
  const lock = JSON.parse(fs.readFileSync(path.join(dir, lockName), "utf8"));
  const problems = [];
  if (lock.repo !== "Adam-S-Daniel/claude-plan-usage-estimator") problems.push(`repo is ${lock.repo}`);
  if (!/^[0-9a-f]{40}$/.test(lock.commit)) problems.push("commit is not a full 40-hex commit");
  const have = filesUnder(dir).filter((f) => f !== lockName).sort();
  const locked = Object.keys(lock.files).sort();
  if (JSON.stringify(have) !== JSON.stringify(locked)) problems.push(`files differ: vendored ${have.join(", ")}; locked ${locked.join(", ")}`);
  for (const f of locked) {
    if (!have.includes(f)) continue;
    const sha = crypto.createHash("sha256").update(fs.readFileSync(path.join(dir, f))).digest("hex");
    if (sha !== lock.files[f]) problems.push(`${f} does not match its sha256 in the lock`);
  }
  return problems;
}

test("the vendored usage core matches its lock", () => {
  assert.deepEqual(lockProblems(core), []);
});

test("the lock check fails on a changed weight, an extra file and a missing file", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "usage-core-"));
  try {
    fs.cpSync(core, dir, { recursive: true });
    assert.deepEqual(lockProblems(dir), []);
    const table = path.join(dir, "usage_weights/data/weights/2026-12-27.json");
    fs.writeFileSync(table, fs.readFileSync(table, "utf8").replace('"point": 1.7645546443165139', '"point": 1.7645546443165138'));
    assert.match(lockProblems(dir).join("\n"), /2026-12-27\.json does not match its sha256/);
    fs.writeFileSync(path.join(dir, "stray.json"), "{}");
    assert.match(lockProblems(dir).join("\n"), /files differ/);
    fs.rmSync(path.join(dir, "stray.json"));
    fs.rmSync(path.join(dir, "LICENSE"));
    assert.match(lockProblems(dir).join("\n"), /files differ/);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("the vendored vectors are a schema 1 file of cases with unique ids", () => {
  const doc = JSON.parse(fs.readFileSync(path.join(core, "usage_weights/data/vectors/v1.json"), "utf8"));
  assert.equal(doc.schema, 1);
  const ids = doc.cases.map((c) => c.id);
  assert.ok(ids.length > 0);
  assert.equal(new Set(ids).size, ids.length);
  for (const c of doc.cases) assert.deepEqual(Object.keys(c).sort(), ["expect", "fn", "id", "input"]);
});

test("collector/timeline-weights.json equals a fresh build from the pinned table", () => {
  const committed = fs.readFileSync(new URL("../collector/timeline-weights.json", import.meta.url), "utf8").replace(/\r\n?/g, "\n");
  assert.equal(committed, text());
  assert.deepEqual(JSON.parse(committed), build());
});

test("every weight in the collector file is its pinned table's all-models point, at the pinned index's times and rates", () => {
  const read = (rel) => JSON.parse(fs.readFileSync(path.join(core, "usage_weights/data", rel), "utf8"));
  const input = JSON.parse(fs.readFileSync(new URL("../tools/weights-input.json", import.meta.url), "utf8"));
  const made = build();
  const index = read("index.json").tables.filter((e) => input.tables.includes(e.id));
  assert.deepEqual(made.tables.map((t) => [t.id, t.effective, t.usd_per_point]), index.map((e) => [e.id, e.effective, e.usd_per_point]));
  for (const held of made.tables) {
    const table = read(`weights/${held.id}.json`);
    assert.deepEqual(Object.keys(held.models), Object.keys(table.meters.all_models.models));
    for (const [name, row] of Object.entries(table.meters.all_models.models)) {
      for (const [kind, w] of Object.entries(row)) {
        assert.equal(held.models[name][kind].point, w.point, `${held.id} ${name} ${kind}`);
        assert.equal(held.models[name][kind].basis, w.basis, `${held.id} ${name} ${kind}`);
      }
    }
  }
  const newest = made.tables.at(-1);
  assert.deepEqual([made.id, made.usd_per_point, made.models], [newest.id, newest.usd_per_point, newest.models]);
  const prices = read(`prices/${input.prices}.json`).models;
  for (const [name, row] of Object.entries(made.list_usd_per_million.models)) assert.deepEqual(row, prices[name], name);
  assert.deepEqual(Object.keys(made.list_usd_per_million.models).sort(), Object.keys(prices).sort());
  assert.match(made.list_usd_per_million.source, /claude-haiku-5-5 is its rate for prompts up to 100k/);
});

// The span rule of usage-hourly.json rests on this: a table that lends a row holds the borrower's rows unchanged.
test("the build refuses a lending table that changes a row or the rate of the table it lends to", () => {
  const made = build().tables;
  assertLendersAgree(made);
  const [first, second] = made;
  for (const [name, row] of Object.entries(first.models)) assert.deepEqual(second.models[name], row, name);
  const change = (edit) => { const t = structuredClone(made); edit(t[1]); return t; };
  assert.throws(() => assertLendersAgree(change((t) => { t.models["claude-opus-5-5"].output.point += 1; })), /row differs/);
  assert.throws(() => assertLendersAgree(change((t) => { t.usd_per_point = 10; })), /another usd_per_point/);
  // A table that adds no model lends nothing, so it may change any row.
  const third = structuredClone(second);
  third.id = "third";
  third.models["claude-opus-5-5"].output.point += 1;
  assertLendersAgree([...made, third]);
});
