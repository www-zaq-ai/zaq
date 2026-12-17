const { execFileSync } = require("node:child_process");
const { appendFileSync, readFileSync, writeFileSync } = require("node:fs");

const checks = ["protobuf", "format", "credo", "native", "paradedb", "docs"];
const browsers = ["chromium", "firefox", "webkit"];
const checkGroups = {
  docs: ["docs"],
  css: ["format", "native", "paradedb"],
  application: ["format", "credo", "native", "paradedb", "docs"],
  migration: checks,
  journeys: [],
};

function impactOf(path) {
  if (/^(docs\/.+\.md|README\.md|CHANGELOG\.md|CONTRIBUTING\.md)$/.test(path)) {
    return "docs";
  }
  if (path === "DESIGN.md" || /^assets\/css\/.+\.css$/.test(path)) return "css";
  if (path.endsWith(".pb.ex")) return "unknown";
  if (/^lib\/(zaq\/.+\.ex|zaq_web\/.+\.(ex|heex))$/.test(path)) return "application";
  if (/^priv\/[^/]+\/migrations\/.+\.exs$/.test(path)) return "migration";
  if (/^test\/e2e\/specs\/[^/]+\.spec\.js$/.test(path)) return "journeys";
  return "unknown";
}

function parseDiff(buffer) {
  if (buffer.length === 0) return [];
  const fields = new TextDecoder("utf-8", { fatal: true }).decode(buffer).split("\0");
  if (fields.pop() !== "") throw new Error("truncated git diff");

  const paths = [];
  for (let index = 0; index < fields.length;) {
    const status = fields[index++];
    if (/^R[0-9]{1,3}$/.test(status) && fields[index] && fields[index + 1]) {
      paths.push(fields[index++], fields[index++]);
    } else if (["A", "M"].includes(status) && fields[index]) {
      paths.push(fields[index++]);
    } else {
      throw new Error("deletion, unsupported change, or missing path in git diff");
    }
  }
  return paths;
}

function pullRequestPaths(pr, mergeSha, git) {
  const { base, head } = pr ?? {};
  const sha = /^[a-f0-9]{40}$/;
  if (![base?.sha, head?.sha, mergeSha].every(value => sha.test(value))) {
    throw new Error("missing pull request commit information");
  }
  const parents = git("show", "-s", "--format=%P", mergeSha).toString().trim();
  if (parents !== `${base.sha} ${head.sha}`) {
    throw new Error("checkout does not match the event's tested merge");
  }
  const mergeBase = git("merge-base", "--all", base.sha, head.sha).toString().trim();
  if (!sha.test(mergeBase)) throw new Error("no unique merge base");
  // Include changes introduced by the actual merge as well as by the PR branch.
  const comparisons = [[mergeBase, head.sha], [base.sha, mergeSha]];
  return [...new Set(comparisons.flatMap(([from, to]) =>
    parseDiff(git("diff", "--name-status", "-z", "--find-renames", from, to))
  ))];
}

function execution(event, selectedChecks, profile) {
  const checkRuns = Object.fromEntries(checks.map(check => [
    check, selectedChecks.includes(check),
  ]));
  const browserRuns = Object.fromEntries(browsers.map(browser => {
    if (profile === "skip" || (event === "merge_group" && browser !== "chromium")) {
      return [browser, "skip"];
    }
    return [browser, profile === "parity" && browser === "chromium" ? "full" : profile];
  }));
  return { checks: checkRuns, browsers: browserRuns };
}

function makePlan({ event, paths, diffError, requestedMode, manualProfile, requestedPrProfile }) {
  const mode = ["full", "impact"].includes(requestedMode) ? requestedMode : "shadow";
  const prProfile = requestedPrProfile === "full" ? "full" : "parity";
  const impacts = [...new Set((paths || []).map(impactOf))].sort();
  let fallback = null;
  let selectedChecks = checks;
  let profile = "full";
  let reason = "No path-based selection for this event";

  switch (event) {
    case "pull_request":
      profile = prProfile;
      if (diffError || impacts.length === 0 || impacts.includes("unknown")) {
        fallback = diffError ? "diff_unverified" : impacts.length ? "unmapped_paths" : "empty_diff";
        reason = diffError || "Empty diff or unclassified paths; run full validation";
      } else {
        selectedChecks = [...new Set(impacts.flatMap(impact => checkGroups[impact]))];
        if (impacts.every(impact => impact === "docs")) profile = "skip";
        reason = `Cumulative PR impact: ${impacts.join(", ")}`;
      }
      break;
    case "push":
      selectedChecks = ["protobuf", "native", "paradedb"];
      profile = "skip";
      break;
    case "workflow_dispatch":
      selectedChecks = [];
      profile = manualProfile === "parity" ? "parity" : "full";
      break;
    case "schedule":
      selectedChecks = [];
      break;
    case "merge_group":
      break;
    default:
      throw new Error(`Unsupported validation event: ${event}`);
  }

  const candidate = execution(event, selectedChecks, profile);
  const run = event === "pull_request" && mode !== "impact"
    ? execution(event, checks, prProfile)
    : candidate;
  return { event, mode, prProfile, impacts, fallback, reason, candidate, run };
}

function summary(plan) {
  const rows = ["| Worker | Candidate | Actual |", "| --- | --- | --- |"];
  const label = value => value === true ? "run" : value === false ? "skip" : value;
  for (const group of ["checks", "browsers"]) {
    for (const [worker, value] of Object.entries(plan.candidate[group])) {
      rows.push(`| ${worker} | ${label(value)} | ${label(plan.run[group][worker])} |`);
    }
  }
  return `### CI selection (${plan.mode})\n\n${plan.reason}\n\n${rows.join("\n")}\n`;
}

if (require.main === module) {
  const { env } = process;
  const payload = JSON.parse(readFileSync(env.GITHUB_EVENT_PATH, "utf8"));
  let paths;
  let diffError;
  if (env.GITHUB_EVENT_NAME === "pull_request") {
    try {
      paths = pullRequestPaths(payload.pull_request, env.GITHUB_SHA, (...args) =>
        execFileSync("git", args, { maxBuffer: 8 * 1024 * 1024, stdio: ["ignore", "pipe", "pipe"] })
      );
    } catch (error) {
      console.warn(error.message);
      diffError = "Could not verify the cumulative PR diff; run full validation";
    }
  }
  const plan = makePlan({
    event: env.GITHUB_EVENT_NAME,
    paths,
    diffError,
    requestedMode: env.CI_VALIDATION_MODE,
    requestedPrProfile: env.CI_PR_BROWSER_PROFILE,
    manualProfile: payload.inputs?.profile,
  });
  appendFileSync(env.GITHUB_OUTPUT, `plan=${JSON.stringify(plan)}\n`);
  const report = summary(plan);
  appendFileSync(env.GITHUB_STEP_SUMMARY, report);
  console.log(report);
  if (env.CI_EVIDENCE_FILE && plan.event === "pull_request") {
    writeFileSync(env.CI_EVIDENCE_FILE, JSON.stringify({
      version: 1,
      runId: Number(env.GITHUB_RUN_ID),
      attempt: Number(env.GITHUB_RUN_ATTEMPT),
      pullRequest: payload.number,
      headSha: payload.pull_request?.head?.sha,
      baseSha: payload.pull_request?.base?.sha,
      mergeSha: env.GITHUB_SHA,
      paths: paths ?? [],
      plan,
    }));
  }
}

module.exports = { browsers, checks, execution, makePlan, parseDiff, pullRequestPaths };
