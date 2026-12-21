const { appendFileSync } = require("node:fs");
const { browsers, checks, execution, policyVersion } = require("./plan.cjs");

function validatePlan(plan, event, manualProfile) {
  if (plan.event !== event || !["shadow", "impact", "full"].includes(plan.mode)) {
    throw new Error("Invalid CI plan event or mode");
  }
  for (const selection of [plan.candidate, plan.run]) {
    if (
      Object.keys(selection.checks).length !== checks.length ||
      checks.some(check => typeof selection.checks[check] !== "boolean") ||
      Object.keys(selection.browsers).length !== browsers.length ||
      browsers.some(browser => !["skip", "full", "parity"].includes(selection.browsers[browser]))
    ) {
      throw new Error("Invalid CI worker selection");
    }
    const profiles = selection.browsers;
    const releaseChromiumOnly = plan.policyVersion === policyVersion && plan.prProfile === "parity" &&
      plan.impacts?.length === 1 && plan.impacts[0] === "release_metadata" &&
      checks.every(check => selection.checks[check]);
    if (
      profiles.chromium === "parity" ||
      (profiles.chromium === "skip" && browsers.some(browser => profiles[browser] !== "skip")) ||
      profiles.firefox !== profiles.webkit ||
      (event === "pull_request" && profiles.chromium === "full" && profiles.firefox === "skip" && !releaseChromiumOnly) ||
      (event === "pull_request" && profiles.chromium === "skip" &&
        !checks.some(check => selection.checks[check])) ||
      (event === "merge_group" && profiles.firefox !== "skip")
    ) {
      throw new Error("Invalid CI browser scope");
    }
  }
  const actualChecks = checks.filter(check => plan.run.checks[check]);
  const actualProfiles = browsers.map(browser => plan.run.browsers[browser]);
  const assertExecution = (requiredChecks, requiredProfiles) => {
    if (
      checks.some(check => actualChecks.includes(check) !== requiredChecks.includes(check)) ||
      actualProfiles.some((profile, index) => profile !== requiredProfiles[index])
    ) {
      throw new Error(`Invalid execution scope for ${event}`);
    }
  };
  if (event === "merge_group") assertExecution(checks, ["full", "skip", "skip"]);
  if (event === "push") assertExecution(["protobuf", "native", "paradedb"], ["skip", "skip", "skip"]);
  if (event === "schedule") assertExecution([], ["full", "full", "full"]);
  if (event === "workflow_dispatch") {
    const profile = manualProfile === "parity" ? "parity" : "full";
    assertExecution([], ["full", profile, profile]);
  }
  if (event === "pull_request") {
    if (!["full", "parity"].includes(plan.prProfile)) throw new Error("Invalid PR browser profile");
    const expected = plan.mode === "impact" ? plan.candidate : execution(event, checks, plan.prProfile);
    assertExecution(
      checks.filter(check => expected.checks[check]),
      browsers.map(browser => expected.browsers[browser]),
    );
  }
}

function verifyResults(event, needs, workers, manualProfile) {
  if (needs.plan?.result !== "success") throw new Error("CI plan did not succeed");
  const plan = JSON.parse(needs.plan.outputs.plan);
  validatePlan(plan, event, manualProfile);
  if (workers.length === 0 || workers.length !== Object.keys(needs).length - 1 ||
      new Set(workers).size !== workers.length) {
    throw new Error("Required result does not cover its declared workers");
  }

  const results = [];
  for (const worker of workers) {
    if (!checks.includes(worker) && !browsers.includes(worker)) {
      throw new Error(`Unknown CI worker: ${worker}`);
    }
    const selection = plan.run.checks[worker] ?? plan.run.browsers[worker];
    const candidate = plan.candidate.checks[worker] ?? plan.candidate.browsers[worker];
    const expected = selection !== false && selection !== "skip" ? "success" : "skipped";
    results.push({ worker, candidate, expected, actual: needs[worker]?.result ?? "missing" });
  }
  return results;
}

if (require.main === module) {
  const { env, argv } = process;
  const results = verifyResults(
    env.GITHUB_EVENT_NAME, JSON.parse(env.CI_NEEDS), argv.slice(2), env.CI_MANUAL_PROFILE,
  );
  const lines = ["| Worker | Candidate | Expected | Actual |", "| --- | --- | --- | --- |"];
  for (const { worker, candidate, expected, actual } of results) {
    const candidateLabel = candidate === true ? "run" : candidate === false ? "skip" : candidate;
    lines.push(`| ${worker} | ${candidateLabel} | ${expected} | ${actual} |`);
    if (expected !== actual) {
      console.error(`${worker}: expected ${expected}, got ${actual}`);
      process.exitCode = 1;
    }
    if (candidateLabel === "skip" && actual === "failure") {
      lines.push(`\nThe proposed selection would have skipped the ${worker} failure.\n`);
    }
  }
  appendFileSync(env.GITHUB_STEP_SUMMARY, `${lines.join("\n")}\n`);
}

module.exports = { validatePlan, verifyResults };
