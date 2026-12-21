const assert = require("node:assert/strict");
const { test } = require("node:test");
const { makePlan, checks } = require("./plan.cjs");
const { replay, replayRecord } = require("./replay.cjs");

const head = "a".repeat(40);
const record = {
  id: 21,
  attempt: 2,
  workflow: "elixir-ci.yml",
  head,
  createdAt: "2026-12-20T00:00:00Z",
  mode: "shadow",
  fallback: "unmapped_paths",
  workers: checks.map(id => ({
    id,
    os: "Linux",
    status: "success",
    expected: true,
    seconds: 60,
    candidateRuns: true,
  })),
};
const evidence = {
  version: 1,
  runId: record.id,
  attempt: record.attempt,
  headSha: head,
  paths: ["README.md"],
  plan: makePlan({ event: "pull_request", paths: ["unmapped"] }),
};

test("replay uses current selection and preserves historical worker outcomes", () => {
  const replayed = replayRecord(record, evidence, () => assert.fail("verified paths must be reused"));
  assert.equal(replayed.fallback, null);
  assert.deepEqual(replayed.workers.filter(worker => worker.candidateRuns).map(worker => worker.id), ["docs"]);
  assert.deepEqual(replayed.workers.map(({ status, seconds }) => [status, seconds]),
    record.workers.map(({ status, seconds }) => [status, seconds]));
  assert.equal(record.workers.every(worker => worker.candidateRuns), true);
});

test("replay rejects evidence from another attempt and excludes unrecoverable diffs", () => {
  assert.throws(() => replayRecord(record, { ...evidence, attempt: 1 }), /does not match/);
  assert.equal(replayRecord({ ...record, fallback: "diff_unverified" }, evidence), null);
});

test("unavailable evidence is counted outside the before and after sample", async () => {
  const api = { async *list() {} };
  const report = await replay(api, [record], new Date("2026-12-21"));
  assert.equal(report.coverage.eligibleRuns, 1);
  assert.equal(report.coverage.missingEvidence, 1);
  assert.equal(report.coverage.replayedRuns, 0);
  assert.deepEqual(report.baseline, report.proposed);
});
