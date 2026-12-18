const { appendFileSync, readFileSync } = require("node:fs");

function compare(suites, profile) {
  const counts = { kept: 0, omitted: 0, omittedMs: 0, omittedFailures: [] };
  function visit(suite) {
    for (const spec of suite.specs ?? []) {
      const keep = profile === "full" ||
        (profile === "parity" && spec.tags?.includes("ui-parity"));
      for (const test of spec.tests) {
        if (keep) {
          counts.kept++;
        } else {
          counts.omitted++;
          counts.omittedMs += test.results.reduce((total, result) => total + result.duration, 0);
          if (test.status === "unexpected" || test.status === "flaky") {
            counts.omittedFailures.push(`${spec.file}:${spec.line} ${spec.title}`);
          }
        }
      }
    }
    for (const child of suite.suites ?? []) visit(child);
  }
  for (const suite of suites) visit(suite);
  return counts;
}

if (require.main === module) {
  const { env, argv } = process;
  const profile = env.CANDIDATE_PROFILE;
  let summary = `### ${env.E2E_AUTH_BROWSER}: actual run compared with candidate \`${profile}\`\n\n`;
  try {
    const report = JSON.parse(readFileSync(argv[2], "utf8"));
    const { kept, omitted, omittedMs, omittedFailures } = compare(report.suites, profile);
    summary += `Candidate kept ${kept} cases and omitted ${omitted} ` +
      `(${Math.round(omittedMs / 1000)} seconds of test time; excludes setup and teardown).\n\n`;
    if (omittedFailures.length) {
      summary += `Cases with failures the candidate would omit:\n\n${omittedFailures.join("\n\n")}\n`;
    }
    if (report.errors?.length) {
      summary += `\nThe full run recorded ${report.errors.length} global errors; review the full report.\n`;
    }
  } catch (error) {
    summary += `No comparable Playwright results: ${error.message}\n`;
  }
  appendFileSync(env.GITHUB_STEP_SUMMARY, summary);
  console.log(summary);
}

module.exports = { compare };
