const { execFileSync } = require("node:child_process");
const { appendFileSync, readFileSync, writeFileSync } = require("node:fs");
const { isReleasePathSet, isReleaseMetadataChange } = require("./release-metadata.cjs");

const policyVersion = 1;
const baseHistoryLimit = 256;
const checks = ["protobuf", "format", "credo", "native", "paradedb", "docs"];
const browsers = ["chromium", "firefox", "webkit"];
const applicationChecks = ["format", "credo", "native", "paradedb", "docs"];
const allWorkers = { checks, browsers: true };
const coverage = {
  docs: { checks: ["docs"], browsers: false },
  css: { checks: ["format", "native", "paradedb"], browsers: true },
  application: { checks: applicationChecks, browsers: true },
  backend: { checks: applicationChecks, browsers: true },
  ingestion: { checks: applicationChecks, browsers: true },
  frontend: { checks: ["format", "credo", "native", "docs"], browsers: true },
  test_only: { checks: ["format", "credo", "native"], browsers: false },
  journeys: { checks: [], browsers: true },
  build_config: allWorkers,
  ci_infrastructure: allWorkers,
  generated_bindings: allWorkers,
  migration: allWorkers,
  shared_tests: allWorkers,
};

function impactOf(path) {
  if (/^(docs\/.+\.md|README\.md|CHANGELOG\.md|CONTRIBUTING\.md)$/.test(path)) {
    return "docs";
  }
  if (path === "DESIGN.md" || /^assets\/css\/.+\.css$/.test(path)) return "css";
  if (path.endsWith(".pb.ex")) return "generated_bindings";
  if (
    /^(mix\.(exs|lock)|\.release-please-manifest\.json|release-please-config\.json)$/.test(path) ||
    /^(config|lib\/mix)\/.+\.exs?$/.test(path)
  ) return "build_config";
  if (/^\.github\/(workflows|scripts)\//.test(path)) return "ci_infrastructure";
  if (/^test\/(support|fixtures|tooling|mix)\//.test(path)) return "shared_tests";
  if (/^(lib|test)\/zaq\/ingestion\//.test(path) || /^priv\/python\//.test(path)) return "ingestion";
  if (/^lib\/zaq_web\/components\/design_system\/.+\.(ex|heex)$/.test(path)) return "frontend";
  if (/^lib\/zaq\/(accounts|channels|people|utils)\/.+\.ex$/.test(path)) return "backend";
  if (/^test\/(zaq\/(accounts|channels|people|utils)|zaq_web\/components)\/.+_test\.exs$/.test(path)) {
    return "test_only";
  }
  if (/^test\/e2e\/support\/[^/]+-browser\.cjs$/.test(path)) return "journeys";
  if (
    path === "lib/zaq.ex" ||
    /^lib\/(zaq\/.+\.ex|zaq_web\/.+\.(ex|heex))$/.test(path) ||
    /^test\/(zaq|zaq_web)\/.+_test\.exs$/.test(path) ||
    /^storybook\/(.+\.story\.exs|(.+\/)?\.index\.exs)$/.test(path)
  ) return "application";
  if (/^priv\/[^/]+\/migrations\/.+\.exs$/.test(path)) return "migration";
  if (/^test\/e2e\/specs\/[^/]+\.spec\.js$/.test(path)) return "journeys";
  return "unknown";
}

function parseDiff(buffer) {
  if (buffer.length === 0) return [];
  let fields;
  try {
    fields = new TextDecoder("utf-8", { fatal: true }).decode(buffer).split("\0");
  } catch {
    throw diffFailure("malformed_diff", "git diff contains invalid UTF-8");
  }
  if (fields.pop() !== "") throw diffFailure("malformed_diff", "truncated git diff");

  const paths = [];
  for (let index = 0; index < fields.length;) {
    const status = fields[index++];
    if (/^R[0-9]{1,3}$/.test(status) && fields[index] && fields[index + 1]) {
      paths.push(fields[index++], fields[index++]);
    } else if (["A", "M", "D"].includes(status) && fields[index]) {
      paths.push(fields[index++]);
    } else {
      throw diffFailure("unsupported_diff", "unsupported change or missing path in git diff");
    }
  }
  return paths;
}

function diffFailure(code, message) {
  return Object.assign(new Error(message), { code });
}

function pullRequestChanges(pr, mergeSha, git) {
  const { base, head } = pr ?? {};
  const sha = /^[a-f0-9]{40}$/;
  if (![base?.sha, head?.sha, mergeSha].every(value => sha.test(value))) {
    throw diffFailure("missing_commits", "missing pull request commit information");
  }
  const parents = git("show", "-s", "--format=%P", mergeSha).toString().trim().split(/\s+/);
  const [testedBase, testedHead] = parents;
  if (parents.length !== 2 || !sha.test(testedBase) || testedHead !== head.sha) {
    throw diffFailure("merge_mismatch", "checkout does not match the event's tested merge");
  }

  const bases = [...new Set([base.sha, testedBase])];
  if (bases.length === 2) {
    // GitHub can regenerate a synthetic merge when the target branch advances.
    // A merge through a side branch does not put both bases on the same target history.
    const firstParentIncludes = (tip, ancestor) =>
      git("rev-list", "--first-parent", `--max-count=${baseHistoryLimit}`, tip)
        .toString().trim().split("\n").includes(ancestor);
    if (!firstParentIncludes(testedBase, base.sha) && !firstParentIncludes(base.sha, testedBase)) {
      throw diffFailure("base_mismatch", "event base and tested merge base have no verified first-parent relationship");
    }
  }

  const branchPoints = new Set(bases.map(baseSha => {
    const branchPoint = git("merge-base", "--all", baseSha, head.sha).toString().trim();
    if (!sha.test(branchPoint)) throw diffFailure("ambiguous_ancestry", "no unique merge base");
    return branchPoint;
  }));
  // Keep the PR changes relative to both bases, plus changes visible only in the tested merge.
  const ranges = [...Array.from(branchPoints, point => [point, head.sha]), [testedBase, mergeSha]];
  const comparisons = ranges.map(([from, to]) => ({
    from, to, paths: parseDiff(git("diff", "--name-status", "-z", "--no-ext-diff", "--find-renames", from, to)),
  }));
  const paths = [...new Set(comparisons.flatMap(comparison => comparison.paths))];
  return { paths, releaseMetadata: isReleasePathSet(paths) && isReleaseMetadataChange(comparisons, git) };
}

function execution(event, selectedChecks, profile) {
  const checkRuns = Object.fromEntries(checks.map(check => [
    check, selectedChecks.includes(check),
  ]));
  const browserRuns = Object.fromEntries(browsers.map(browser => {
    if (profile === "skip" || ((profile === "chromium" || event === "merge_group") && browser !== "chromium")) {
      return [browser, "skip"];
    }
    const chromiumFull = browser === "chromium" && ["parity", "chromium"].includes(profile);
    return [browser, chromiumFull ? "full" : profile];
  }));
  return { checks: checkRuns, browsers: browserRuns };
}

function makePlan({
  event, paths = [], releaseMetadata, diffError, diffFailureCode, requestedMode, manualProfile, requestedPrProfile,
}) {
  const mode = ["full", "impact"].includes(requestedMode) ? requestedMode : "shadow";
  const prProfile = requestedPrProfile === "full" ? "full" : "parity";
  const release = event === "pull_request" && !diffError && releaseMetadata && isReleasePathSet(paths);
  const impacts = release ? ["release_metadata"] : [...new Set(paths.map(impactOf))].sort();
  let fallback = null;
  let fullValidation = false;
  let selectedChecks = checks;
  let profile = "full";
  let reason = "No path-based selection for this event";

  switch (event) {
    case "pull_request":
      profile = prProfile;
      if (diffError || impacts.length === 0) {
        fallback = diffError ? "diff_unverified" : "empty_diff";
        reason = diffError || "Empty diff; run full validation";
      } else if (release) {
        profile = prProfile === "full" ? "full" : "chromium";
        reason = "Verified release metadata: retain Elixir checks and at least Chromium";
      } else if (impacts.some(impact => coverage[impact] === allWorkers)) {
        fullValidation = true;
        reason = `Full validation required for: ${impacts.filter(impact => coverage[impact] === allWorkers).join(", ")}`;
      } else if (impacts.includes("unknown")) {
        fallback = "unmapped_paths";
        reason = "Unclassified paths; run full validation";
      } else {
        selectedChecks = [...new Set(impacts.flatMap(impact => coverage[impact].checks))];
        if (!impacts.some(impact => coverage[impact].browsers)) profile = "skip";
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
  return {
    event, mode, prProfile, policyVersion, impacts, fallback, fullValidation,
    diffFailure: fallback === "diff_unverified" ? diffFailureCode : undefined,
    reason, candidate, run,
  };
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
  let changes;
  let diffError;
  let diffFailureCode;
  if (env.GITHUB_EVENT_NAME === "pull_request") {
    const git = (...args) => execFileSync("git", ["--no-replace-objects", ...args], {
      maxBuffer: 8 * 1024 * 1024,
      stdio: ["ignore", "pipe", "pipe"],
    });
    try {
      if (git("rev-parse", "--verify", "HEAD").toString().trim() !== env.GITHUB_SHA) {
        throw diffFailure("merge_mismatch", "checkout does not match the event's tested merge");
      }
      changes = pullRequestChanges(payload.pull_request, env.GITHUB_SHA, git);
    } catch (error) {
      console.warn(error.message);
      diffError = "Could not verify the cumulative PR diff; run full validation";
      diffFailureCode = typeof error.code === "string" ? error.code : "git_error";
    }
  }
  const plan = makePlan({
    event: env.GITHUB_EVENT_NAME,
    ...changes,
    diffError,
    diffFailureCode,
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
      paths: changes?.paths ?? [],
      plan,
    }));
  }
}

module.exports = { browsers, checks, execution, makePlan, parseDiff, policyVersion, pullRequestChanges };
