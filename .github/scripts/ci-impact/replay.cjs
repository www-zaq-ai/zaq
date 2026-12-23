const { execFileSync } = require("node:child_process");
const { mkdtempSync, rmSync } = require("node:fs");
const { tmpdir } = require("node:os");
const { join } = require("node:path");
const { evidenceFor, githubApi, InvalidEvidence, loadHistory } = require("./collect.cjs");
const { dashboard, dayMs, workflows } = require("./metrics.cjs");
const { makePlan, pullRequestChanges } = require("./plan.cjs");
const { isReleasePathSet } = require("./release-metadata.cjs");
const { validatePlan } = require("./result.cjs");

function replayRecord(record, evidence, git) {
  if (
    evidence.version !== 1 || evidence.runId !== record.id ||
    evidence.attempt !== record.attempt || evidence.headSha !== record.head ||
    !Array.isArray(evidence.paths) || !evidence.paths.every(path => typeof path === "string" && path)
  ) {
    throw new InvalidEvidence("CI evidence does not match the recorded run");
  }
  try {
    validatePlan(evidence.plan, "pull_request");
  } catch {
    throw new InvalidEvidence("Invalid recorded CI plan");
  }

  let changes = { paths: evidence.paths };
  if (record.fallback === "diff_unverified" || isReleasePathSet(evidence.paths)) {
    try {
      changes = pullRequestChanges({
        base: { sha: evidence.baseSha },
        head: { sha: evidence.headSha },
      }, evidence.mergeSha, git);
    } catch {
      return null;
    }
  }

  const plan = makePlan({ event: "pull_request", ...changes, requestedPrProfile: evidence.plan.prProfile });
  const { scope } = workflows[record.workflow];
  return {
    ...record,
    impacts: plan.impacts,
    fallback: plan.fallback,
    fullValidation: plan.fullValidation,
    policyVersion: plan.policyVersion,
    diffFailure: null,
    workers: record.workers.map(worker => ({
      ...worker,
      candidateRuns: ![false, "skip"].includes(plan.candidate[scope][worker.id]),
    })),
  };
}

async function replay(api, records, now, git) {
  const baseline = [];
  const proposed = [];
  const cutoff = now.getTime() - 90 * dayMs;
  const coverage = { eligibleRuns: 0, replayedRuns: 0, missingEvidence: 0, invalidEvidence: 0, unverifiedDiff: 0 };
  const staging = mkdtempSync(join(tmpdir(), "zaq-ci-replay-"));
  try {
    for (const record of records) {
      if (record.mode !== "shadow" || Date.parse(record.createdAt) < cutoff) continue;
      coverage.eligibleRuns++;
      try {
        const evidence = await evidenceFor(api, { id: record.id, run_attempt: record.attempt }, staging);
        if (!evidence) {
          coverage.missingEvidence++;
          continue;
        }
        const replayed = replayRecord(record, evidence, git);
        if (!replayed) {
          coverage.unverifiedDiff++;
          continue;
        }
        baseline.push(record);
        proposed.push(replayed);
      } catch (error) {
        if (!(error instanceof InvalidEvidence)) throw error;
        coverage.invalidEvidence++;
      }
    }
  } finally {
    rmSync(staging, { recursive: true, force: true });
  }
  coverage.replayedRuns = proposed.length;
  function summarize(matchedRecords, options) {
    const { fallbackRuns, selection, totals, workers, missed } = dashboard(matchedRecords, now, null, null, options);
    return { fallbackRuns, selection, totals, workers, missed };
  }
  return {
    coverage,
    baseline: summarize(baseline, { includeHistoricalCandidates: true }),
    proposed: summarize(proposed),
  };
}

if (require.main === module) {
  const { env, argv } = process;
  if (!argv[2]) throw new Error("Usage: node replay.cjs <ci-metrics records directory> [as-of timestamp]");
  const now = argv[3] ? new Date(argv[3]) : new Date();
  if (!Number.isFinite(now.getTime())) throw new Error("Invalid as-of timestamp");
  const api = githubApi(env.GITHUB_REPOSITORY, env.GITHUB_TOKEN);
  const git = (...args) => execFileSync("git", ["--no-replace-objects", ...args], {
    maxBuffer: 8 * 1024 * 1024,
    stdio: ["ignore", "pipe", "pipe"],
  });
  replay(api, loadHistory(argv[2]).values(), now, git).then(report => {
    console.log(JSON.stringify(report, null, 2));
  }).catch(error => {
    console.error(error.message);
    process.exitCode = 1;
  });
}

module.exports = { replay, replayRecord };
