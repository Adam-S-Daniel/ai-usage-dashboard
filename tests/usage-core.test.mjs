// The vendored usage core (claude-plan-usage-estimator's weight table and test vectors) matches its lock, and the
// collector's weights file is what tools/build-weights.mjs builds from it.
import test from "node:test";
import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { build, text } from "../tools/build-weights.mjs";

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
    const table = path.join(dir, "usage_weights/data/weights/2026-11-20.json");
    fs.writeFileSync(table, fs.readFileSync(table, "utf8").replace('"point": 1.7645546443165139', '"point": 1.7645546443165138'));
    assert.match(lockProblems(dir).join("\n"), /2026-11-20\.json does not match its sha256/);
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

test("every weight in the collector file is the pinned table's all-models point, and its prices are the input file's", () => {
  const table = JSON.parse(fs.readFileSync(path.join(core, "usage_weights/data/weights/2026-11-20.json"), "utf8"));
  const input = JSON.parse(fs.readFileSync(new URL("../tools/weights-input.json", import.meta.url), "utf8"));
  const made = build();
  assert.equal(made.id, table.id);
  assert.deepEqual(Object.keys(made.models), Object.keys(table.meters.all_models.models));
  for (const [name, row] of Object.entries(table.meters.all_models.models)) {
    for (const [kind, w] of Object.entries(row)) {
      assert.equal(made.models[name][kind].point, w.point, `${name} ${kind}`);
      assert.equal(made.models[name][kind].basis, w.basis, `${name} ${kind}`);
    }
  }
  assert.equal(made.usd_per_point, input.usd_per_point);
  assert.deepEqual(made.list_usd_per_million, input.list_usd_per_million);
});
