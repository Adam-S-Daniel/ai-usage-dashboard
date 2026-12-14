import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

// tools/ci-salient.sh decides whether each required CI job tests (.github/workflows/ci.yml, "Detect salient changes").
// Each case is a real commit in a scratch repository with no remote, compared with the commit before it.

const script = fileURLToPath(new URL("../tools/ci-salient.sh", import.meta.url));
const dir = fs.mkdtempSync(path.join(os.tmpdir(), "ci-salient-"));
test.after(() => fs.rmSync(dir, { recursive: true, force: true }));

const git = (...args) => {
  const r = spawnSync("git", ["-c", "user.email=test@example.com", "-c", "user.name=test", "-c", "commit.gpgsign=false", ...args],
    { cwd: dir, encoding: "utf8" });
  assert.equal(r.status, 0, `git ${args[0]}: ${r.stderr}`);
  return r.stdout.trim();
};
git("init", "-q", "-b", "main");
fs.writeFileSync(path.join(dir, "README.md"), "start\n");
git("add", "-A");
git("commit", "-q", "-m", "start");

// A commit changing only `file`; returns [before, after].
const change = (file) => {
  const before = git("rev-parse", "HEAD");
  fs.mkdirSync(path.dirname(path.join(dir, file)), { recursive: true });
  fs.appendFileSync(path.join(dir, file), `${Math.random()}\n`);
  git("add", "-A");
  git("commit", "-q", "-m", file);
  return [before, git("rev-parse", "HEAD")];
};
const decide = (job, base, head) => spawnSync("bash", [script, job, base, head], { cwd: dir, encoding: "utf8" });

const cases = [
  // [job, the one changed path, run?]
  ["node-test", "week.html", true],
  ["node-test", "tools/ci-salient.sh", true],
  ["node-test", "docs/ports/x.md", true],
  ["node-test", "README.md", false],
  ["node-test", "collector/tests/AiUsage.Tests.ps1", false],
  ["pester", "collector/tests/AiUsage.Tests.ps1", true],
  ["pester", "tools/ci-salient.sh", true],
  ["pester", ".github/workflows/agent-checks.yml", true],
  ["pester", "docs/ports/x.md", true],
  ["pester", "week.html", false],
  ["pester", "tools/page.mjs", false],
];
for (const [job, file, run] of cases) {
  test(`${job}: a change to ${file} only ${run ? "runs" : "skips"} the suite`, () => {
    const [base, head] = change(file);
    const r = decide(job, base, head);
    assert.equal(r.status, 0, r.stderr);
    assert.equal(r.stdout, `run=${run}\n`);
  });
}

test("one salient path among others runs the suite", () => {
  const before = git("rev-parse", "HEAD");
  change("README.md");
  const [, head] = change("collector/Timeline.psm1");
  for (const job of ["node-test", "pester"]) assert.equal(decide(job, before, head).stdout, "run=true\n");
});

test("a comparison it cannot make for certain runs the suite", () => {
  const [base, head] = change("README.md");
  for (const job of ["node-test", "pester"]) {
    assert.equal(decide(job, base, head).stdout, "run=false\n");
    // The push event's `before` on a new branch, a commit the clone lacks, an empty or short value.
    for (const b of ["0".repeat(40), "f".repeat(40), "", base.slice(0, 7)]) {
      const r = decide(job, b, head);
      assert.equal(r.status, 0, r.stderr);
      assert.equal(r.stdout, "run=true\n", `base '${b}'`);
    }
  }
});

test("an unknown job fails the step instead of deciding", () => {
  const [base, head] = change("README.md");
  for (const job of ["", "Pester", "node"]) {
    const r = decide(job, base, head);
    assert.equal(r.status, 2);
    assert.equal(r.stdout, "");
  }
});
