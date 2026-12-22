const assert = require("node:assert/strict");
const { execFileSync } = require("node:child_process");
const { mkdtempSync, readFileSync, rmSync, writeFileSync } = require("node:fs");
const { tmpdir } = require("node:os");
const { join } = require("node:path");
const { test } = require("node:test");
const { collect } = require("./collect.cjs");
const { dashboard, runRecord } = require("./metrics.cjs");
const { makePlan } = require("./plan.cjs");

const start = "2026-12-01T10:00:00Z";
const end = "2026-12-01T10:02:00Z";
const now = new Date("2026-12-02T00:00:00Z");
const run = {
  id: 123,
  run_attempt: 1,
  event: "pull_request",
  status: "completed",
  head_sha: "a".repeat(40),
  created_at: start,
  run_started_at: start,
  updated_at: end,
  pull_requests: [{ number: 456 }],
};
const evidence = {
  version: 1, runId: run.id, attempt: 1, headSha: run.head_sha, pullRequest: 456,
  paths: ["docs/raw-private-details.md"],
  plan: makePlan({ event: "pull_request", paths: ["docs/workflows.md"] }),
};
const browserJobs = [
  { name: "E2E Chromium / Run full journeys", conclusion: "success", started_at: start, completed_at: end },
  { name: "E2E Firefox / Run parity journeys", conclusion: "failure", started_at: start, completed_at: end },
  { name: "E2E WebKit / Run parity journeys", conclusion: "cancelled", started_at: start, completed_at: end },
];
const rates = { Linux: null, macOS: null };

test("evidence contributes only an allowlisted plan; actual timing and outcomes come from GitHub", () => {
  const record = runRecord("e2e.yml", run, evidence, browserJobs);
  assert.equal(record.pullRequest, 456);
  assert.equal(record.elapsedSeconds, 120);
  assert.equal(record.workers[1].profile, "parity");
  assert.equal(record.workers[1].seconds, 120);
  assert.equal(record.workers[1].status, "failure");
  assert.ok(record.workers.every(worker => !worker.candidateRuns));
  assert.ok(!JSON.stringify(record).includes("raw-private-details"));
  assert.throws(() => runRecord("e2e.yml", run, { ...evidence, attempt: 2 }, browserJobs),
    /does not match/);
  assert.equal(runRecord("e2e.yml", run, { ...evidence, pullRequest: 789 }, browserJobs).pullRequest, null);
});

test("dashboard counts hypothetical skips and missing workers without calling cancellations missed failures", () => {
  const older = { ...run, id: 321, created_at: "2026-07-01T10:00:00Z" };
  const record = runRecord("e2e.yml", run, evidence, browserJobs.slice(0, 2));
  const staleRecord = runRecord("e2e.yml", older, { ...evidence, runId: older.id }, browserJobs);
  const cancelledRecord = runRecord("e2e.yml", run, evidence, browserJobs);
  const snapshot = dashboard([record, staleRecord], now, {}, rates);
  assert.equal(snapshot.totalRuns, 1);
  assert.equal(snapshot.totals.actualSeconds, 240);
  assert.equal(snapshot.totals.proposedSavingsSeconds, 240);
  assert.equal(snapshot.totals.missedFailures, 1);
  assert.equal(snapshot.totals.missingWorkers, 1);
  assert.deepEqual(snapshot.weeks[0].browsers.firefox, { runs: 1, seconds: 120 });
  assert.equal(dashboard([cancelledRecord], now, {}, rates).totals.missedFailures, 1);
  assert.equal(dashboard([{ ...record, mode: "impact" }], now, {}, rates).totals.proposedSavingsSeconds, 0);
});

test("dashboard separates v1 policy-required runs, fallbacks and skips from historical observations", () => {
  const record = runRecord("e2e.yml", run, evidence, browserJobs);
  const buildChange = runRecord("e2e.yml", run, {
    ...evidence, plan: makePlan({ event: "pull_request", paths: ["mix.lock"] }),
  }, browserJobs);
  const mismatch = runRecord("e2e.yml", run, {
    ...evidence, plan: makePlan({ event: "pull_request", diffError: "unverified", diffFailureCode: "merge_mismatch" }),
  }, browserJobs);
  const legacy = { ...record, policyVersion: undefined, fallback: "diff_unverified" };
  const report = dashboard([record, buildChange, mismatch, legacy], now, {}, rates);
  assert.deepEqual(report.selection, {
    assessedRuns: 3,
    eligibleRuns: 1,
    fullValidationRuns: 1,
    fallbackReasons: { merge_mismatch: 1 },
    actualSeconds: 1080,
  });
  assert.equal(report.totalRuns, 4);
  assert.equal(report.totals.actualSeconds, 1440);
  assert.equal(report.totals.proposedSavingsSeconds, 360);
  const leaked = runRecord("e2e.yml", run, {
    ...evidence, plan: { ...evidence.plan, fallback: "diff_unverified", diffFailure: "private/path" },
  }, browserJobs);
  assert.equal(leaked.diffFailure, null);
});

test("collector archives sanitized records, tolerates missing or invalid evidence, and deduplicates scans", async () => {
  const directory = mkdtempSync(join(tmpdir(), "zaq-ci-metrics-test-"));
  try {
    const raw = join(directory, "ci-evidence.json");
    const zip = join(directory, "ci-evidence.zip");
    writeFileSync(raw, JSON.stringify(evidence));
    execFileSync("zip", ["-q", zip, "ci-evidence.json"], { cwd: directory });
    const archive = readFileSync(zip);
    const api = {
      async *list(path) {
        switch (path) {
          case "/actions/workflows/e2e.yml/runs":
            yield run;
            yield { ...run, id: 124 };
            yield { ...run, id: 125 };
            break;
          case "/actions/runs/123/artifacts":
          case "/actions/runs/125/artifacts":
            yield { name: "ci-impact-evidence-1", id: path.includes("/123/") ? 1 : 2, size_in_bytes: archive.length };
            break;
          case "/actions/runs/123/attempts/1/jobs":
            yield* browserJobs;
            break;
        }
      },
      async archive(id) { return id === 1 ? archive : Buffer.from("not a zip"); },
    };
    const first = await collect(api, directory, now, 7, rates);
    assert.equal(first.totalRuns, 1);
    assert.deepEqual(first.scan, { lookbackDays: 7, completedRuns: 3, missingEvidence: 1, invalidEvidence: 1 });
    const history = readFileSync(join(directory, "records", "2026-12.json"), "utf8");
    assert.ok(!history.includes("raw-private-details"));
    assert.equal(JSON.parse(history).length, 1);
    assert.equal((await collect(api, directory, now, 7, rates)).totalRuns, 1);
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});
