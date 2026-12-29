import test from "node:test";
import assert from "node:assert/strict";
import { modelRow } from "../tools/model-row.mjs";

const table = { "claude-opus-5": 1, "claude-opus-5-5": 2, "claude-opus-5-10": 3, "claude-opus-5-9": 4, "claude-haiku-5-5": 5 };

test("a tool picks a model's row as the collector does", () => {
  assert.equal(modelRow(table, "claude-opus-5-5-20261101"), "claude-opus-5-5");
  assert.equal(modelRow(table, "CLAUDE-OPUS-5-5[1m]"), "claude-opus-5-5");
  assert.equal(modelRow(table, "claude-opus-5-5-preview"), "claude-opus-5-5");
  assert.equal(modelRow(table, "claude-opus-6-0"), "claude-opus-5-10");
  assert.equal(modelRow(table, "claude-mystery-9"), null);
  assert.equal(modelRow(table, "us.claude-opus-5-5"), null);
});
