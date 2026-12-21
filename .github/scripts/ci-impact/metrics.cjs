const { validatePlan } = require("./result.cjs");
const { policyVersion } = require("./plan.cjs");

const workflows = {
  "elixir-ci.yml": {
    scope: "checks",
    workers: {
      protobuf: "Protobuf bindings",
      format: "Formatting and asset checks",
      credo: "Run Credo",
      native: "ExUnit (native Postgres)",
      paradedb: "ExUnit (ParadeDB)",
      docs: "Compile documentation",
    },
  },
  "e2e.yml": {
    scope: "browsers",
    workers: { chromium: "E2E Chromium", firefox: "E2E Firefox", webkit: "E2E WebKit" },
  },
};
const timings = new Set(["success", "failure", "cancelled", "timed_out"]);
const impacts = new Set([
  "docs", "css", "application", "migration", "journeys", "unknown",
  "build_config", "ci_infrastructure", "generated_bindings", "shared_tests",
  "backend", "frontend", "ingestion", "test_only", "release_metadata",
]);
const fallbacks = new Set(["diff_unverified", "unmapped_paths", "empty_diff"]);
const diffFailures = new Set([
  "missing_commits", "merge_mismatch", "base_mismatch", "ambiguous_ancestry",
  "malformed_diff", "unsupported_diff", "git_error",
]);
const dayMs = 86_400_000;

function isoDate(value) {
  const date = new Date(value);
  if (!Number.isFinite(date.getTime())) throw new Error("Missing GitHub run date");
  return date.toISOString();
}

function durationSeconds(start, end) {
  if (!start || !end) return null;
  const duration = (Date.parse(end) - Date.parse(start)) / 1000;
  return Number.isFinite(duration) && duration >= 0 ? Math.round(duration) : null;
}

function scheduled(selection) {
  return selection === true || selection === "full" || selection === "parity";
}

function runRecord(filename, run, evidence, jobs) {
  const { scope, workers } = workflows[filename];
  if (
    run.event !== "pull_request" || run.status !== "completed" ||
    evidence.version !== 1 || evidence.runId !== run.id || evidence.attempt !== run.run_attempt ||
    evidence.headSha !== run.head_sha || !/^[0-9a-f]{40}$/.test(run.head_sha)
  ) {
    throw new Error("Evidence does not match the GitHub run");
  }
  const plan = evidence.plan;
  validatePlan(plan, "pull_request");

  const observed = Object.entries(workers).map(([id, name]) => {
    // Reusable browser jobs appear as "caller / called job" in the Jobs API.
    const matches = jobs.filter(job => job.name === name ||
      (scope === "browsers" && [`${name} / Run full journeys`, `${name} / Run parity journeys`].includes(job.name)));
    if (matches.length > 1) throw new Error("Ambiguous worker in GitHub jobs");
    const [job] = matches;
    const expected = scheduled(plan.run[scope][id]);
    const status = timings.has(job?.conclusion) || job?.conclusion === "skipped"
      ? job.conclusion
      : expected ? "missing" : "skipped";
    return {
      id,
      os: id === "webkit" ? "macOS" : "Linux",
      profile: scope === "browsers" && timings.has(status)
        ? job.name.endsWith(" / Run parity journeys") ? "parity" : "full"
        : null,
      status,
      expected,
      seconds: timings.has(status) ? durationSeconds(job.started_at, job.completed_at) : null,
      candidateRuns: scheduled(plan.candidate[scope][id]),
    };
  });

  const pullRequest = run.pull_requests?.find(pr => pr.number === evidence.pullRequest)?.number;
  return {
    id: run.id,
    attempt: run.run_attempt,
    workflow: filename,
    pullRequest: Number.isSafeInteger(pullRequest) && pullRequest > 0 ? pullRequest : null,
    head: run.head_sha,
    createdAt: isoDate(run.created_at),
    elapsedSeconds: durationSeconds(run.run_started_at, run.updated_at),
    mode: plan.mode,
    impacts: [...impacts].filter(impact => plan.impacts?.includes(impact)),
    fallback: fallbacks.has(plan.fallback) ? plan.fallback : null,
    policyVersion: plan.policyVersion === policyVersion ? policyVersion : null,
    fullValidation: plan.fullValidation === true && !fallbacks.has(plan.fallback),
    diffFailure: plan.fallback === "diff_unverified" && diffFailures.has(plan.diffFailure) ? plan.diffFailure : null,
    workers: observed,
  };
}

function startOfWeek(timestamp) {
  const day = new Date(timestamp.slice(0, 10));
  day.setUTCDate(day.getUTCDate() - ((day.getUTCDay() + 6) % 7));
  return day.toISOString().slice(0, 10);
}

function dashboard(records, now, scan, rates, { includeHistoricalCandidates = false } = {}) {
  const cutoff = now.getTime() - 90 * dayMs;
  const recent = records.filter(record => Date.parse(record.createdAt) >= cutoff)
    .sort((left, right) => right.createdAt.localeCompare(left.createdAt));
  const weeks = new Map();
  const workers = new Map();
  const missed = [];
  const selection = { assessedRuns: 0, eligibleRuns: 0, fullValidationRuns: 0, fallbackReasons: {}, actualSeconds: 0 };
  const assessed = recent.filter(record => includeHistoricalCandidates || record.policyVersion === policyVersion);
  const assessedSet = new Set(assessed);
  const shadow = assessed.filter(record => record.mode === "shadow");
  const shadowWorkflows = new Map();
  for (const record of shadow) {
    if (record.workers.some(worker => worker.expected && !timings.has(worker.status))) continue;
    if (!shadowWorkflows.has(record.head)) shadowWorkflows.set(record.head, new Set());
    shadowWorkflows.get(record.head).add(record.workflow);
  }
  const totals = { actualSeconds: 0, proposedSavingsSeconds: 0, missedFailures: 0, missingWorkers: 0 };
  for (const record of recent) {
    const hasCandidate = assessedSet.has(record);
    if (hasCandidate) {
      selection.assessedRuns++;
      if (record.fallback) {
        const reason = record.diffFailure ?? record.fallback;
        selection.fallbackReasons[reason] = (selection.fallbackReasons[reason] ?? 0) + 1;
      } else if (record.fullValidation) {
        selection.fullValidationRuns++;
      } else if (record.workers.some(worker => !worker.candidateRuns)) {
        selection.eligibleRuns++;
      }
    }

    const weekStart = startOfWeek(record.createdAt);
    if (!weeks.has(weekStart)) {
      weeks.set(weekStart, { weekStart, actualSeconds: 0, proposedSavingsSeconds: 0, browsers: {} });
    }
    const week = weeks.get(weekStart);
    for (const worker of record.workers) {
      if (!workers.has(worker.id)) {
        workers.set(worker.id, {
          id: worker.id, os: worker.os, runs: 0, proposedSkips: 0, missedFailures: 0,
          actualSeconds: 0, proposedSavingsSeconds: 0,
        });
      }
      const summary = workers.get(worker.id);
      if (worker.expected && !timings.has(worker.status)) totals.missingWorkers++;
      if (!timings.has(worker.status)) continue;
      const seconds = worker.seconds ?? 0;
      summary.runs++;
      for (const bucket of [totals, week, summary]) bucket.actualSeconds += seconds;
      if (worker.profile && worker.seconds !== null) {
        const browser = week.browsers[worker.id] ??= { runs: 0, seconds: 0 };
        browser.runs++;
        browser.seconds += seconds;
      }
      if (!hasCandidate || record.mode === "impact") continue;
      selection.actualSeconds += seconds;
      if (worker.candidateRuns) continue;

      summary.proposedSkips++;
      for (const bucket of [totals, week, summary]) bucket.proposedSavingsSeconds += seconds;
      if (worker.status === "failure" || worker.status === "timed_out") {
        summary.missedFailures++;
        totals.missedFailures++;
        if (missed.length < 50) {
          missed.push({ runId: record.id, worker: worker.id, status: worker.status, createdAt: record.createdAt });
        }
      }
    }
  }
  return {
    version: 1,
    generatedAt: now.toISOString(),
    windowDays: 90,
    totalRuns: recent.length,
    shadowRuns: shadow.length,
    shadowRevisions: [...shadowWorkflows.values()].filter(files => files.size === Object.keys(workflows).length).length,
    shadowDays: shadow.length
      ? Math.floor((Date.parse(shadow[0].createdAt) - Date.parse(shadow.at(-1).createdAt)) / dayMs)
      : 0,
    fallbackRuns: assessed.filter(record => record.fallback).length,
    selection,
    scan,
    rates,
    totals,
    workers: [...workers.values()],
    weeks: [...weeks.values()].sort((left, right) => left.weekStart.localeCompare(right.weekStart)),
    missed,
    recentRuns: recent.slice(0, 60),
  };
}

module.exports = { dashboard, dayMs, runRecord, workflows };
