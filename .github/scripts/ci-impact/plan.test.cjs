const assert = require("node:assert/strict");
const { spawnSync } = require("node:child_process");
const { test } = require("node:test");
const { makePlan, parseDiff, pullRequestPaths } = require("./plan.cjs");
const { verifyResults } = require("./result.cjs");

for (const [label, paths, checks, profiles] of [
  ["docs", ["docs/e2e-testing.md"], ["docs"], ["skip", "skip", "skip"]],
  ["CSS", ["assets/css/app.css"], ["format", "native", "paradedb"], ["full", "parity", "parity"]],
  ["UI and docs", ["lib/zaq_web/components/layouts/root.html.heex", "docs/e2e-testing.md"],
    ["format", "credo", "native", "paradedb", "docs"], ["full", "parity", "parity"]],
  ["backend with potentially observable effects", ["lib/zaq/engine/example.ex"],
    ["format", "credo", "native", "paradedb", "docs"], ["full", "parity", "parity"]],
  ["migration", ["priv/repo/migrations/20260101000000_change.exs"],
    ["protobuf", "format", "credo", "native", "paradedb", "docs"], ["full", "parity", "parity"]],
  ["journey change", ["test/e2e/specs/agents.spec.js"], [], ["full", "parity", "parity"]],
  ["shared helper", ["test/e2e/support/bo.js"],
    ["protobuf", "format", "credo", "native", "paradedb", "docs"], ["full", "parity", "parity"]],
  ["CI + docs", [".github/workflows/e2e.yml", "docs/e2e-testing.md"],
    ["protobuf", "format", "credo", "native", "paradedb", "docs"], ["full", "parity", "parity"]],
  ["generated bindings", ["lib/zaq/engine/extension/rpc/gateway/v1/action_list.pb.ex"],
    ["protobuf", "format", "credo", "native", "paradedb", "docs"], ["full", "parity", "parity"]],
]) {
  test(`cumulative selection: ${label}`, () => {
    const plan = makePlan({ event: "pull_request", paths, requestedMode: "impact" });
    assert.deepEqual(Object.keys(plan.run.checks).filter(check => plan.run.checks[check]), checks);
    assert.deepEqual(Object.values(plan.run.browsers), profiles);
  });
}

test("shadow reports a candidate while running every suite with the PR browser profile", () => {
  for (const requestedMode of [undefined, "full", "unrecognized"]) {
    const plan = makePlan({ event: "pull_request", paths: ["README.md"], requestedMode });
    assert.equal(plan.candidate.browsers.chromium, "skip");
    assert.deepEqual(Object.values(plan.run.browsers), ["full", "parity", "parity"]);
    assert.ok(Object.values(plan.run.checks).every(Boolean));
  }
});

test("incomplete or empty diffs select all suites even when selection is enabled", () => {
  for (const inputs of [{ diffError: "incomplete" }, { paths: [] }]) {
    const plan = makePlan({ event: "pull_request", requestedMode: "impact", ...inputs });
    assert.ok(Object.values(plan.run.checks).every(Boolean));
    assert.deepEqual(Object.values(plan.run.browsers), ["full", "parity", "parity"]);
    assert.ok(plan.fallback);
  }
});

test("PR browser rollback leaves suite selection in shadow mode", () => {
  const plan = makePlan({ event: "pull_request", paths: ["README.md"], requestedPrProfile: "full" });
  assert.equal(plan.mode, "shadow");
  assert.deepEqual(Object.values(plan.candidate.browsers), ["skip", "skip", "skip"]);
  assert.deepEqual(Object.values(plan.run.browsers), ["full", "full", "full"]);
});

test("rename covers both paths; deletions, type changes and incomplete records fail closed", () => {
  assert.deepEqual(
    parseDiff(Buffer.from("R100\0docs/old.md\0assets/css/new.css\0M\0README.md\0")),
    ["docs/old.md", "assets/css/new.css", "README.md"],
  );
  for (const diff of ["D\0docs/old.md\0", "R100\0old\0", "M\0README.md", "T\0README.md\0"]) {
    assert.throws(() => parseDiff(Buffer.from(diff)));
  }
});

test("pull request selection verifies both checkout parents and includes the actual merge tree", () => {
  const [base, head, merge, mergeBase] = ["a", "b", "c", "d"].map(char => char.repeat(40));
  const pr = { base: { sha: base }, head: { sha: head } };
  const git = (command, ...args) => {
    switch (command) {
      case "show": return Buffer.from(`${base} ${head}\n`);
      case "merge-base": return Buffer.from(`${mergeBase}\n`);
      case "diff":
        if (args.at(-1) === head) {
          assert.equal(args.at(-2), mergeBase);
          return Buffer.from("M\0README.md\0");
        }
        assert.deepEqual(args.slice(-2), [base, merge]);
        return Buffer.from("M\0mix.lock\0");
    }
    throw new Error(`Unexpected git command: ${command}`);
  };
  assert.deepEqual(pullRequestPaths(pr, merge, git), ["README.md", "mix.lock"]);
  assert.throws(() => pullRequestPaths(pr, merge, () => Buffer.from(`${base} ${merge}`)),
    /does not match/);
});

test("merge queue stays Chromium-only; scheduled and default manual runs use all engines", () => {
  for (const [event, expected] of [
    ["merge_group", ["full", "skip", "skip"]],
    ["schedule", ["full", "full", "full"]],
    ["workflow_dispatch", ["full", "full", "full"]],
    ["push", ["skip", "skip", "skip"]],
  ]) {
    const plan = makePlan({ event, requestedMode: "impact" });
    assert.deepEqual(Object.values(plan.run.browsers), expected);
  }
  const manualParity = makePlan({ event: "workflow_dispatch", manualProfile: "parity" });
  assert.deepEqual(Object.values(manualParity.run.browsers), ["full", "parity", "parity"]);
});

function dependencies(plan) {
  return {
    plan: { result: "success", outputs: { plan: JSON.stringify(plan) } },
    chromium: { result: "success" },
    firefox: { result: "skipped" },
    webkit: { result: "skipped" },
  };
}

test("required result accepts the expected queue results and rejects a bad plan", () => {
  const plan = makePlan({ event: "merge_group" });
  const workers = ["chromium", "firefox", "webkit"];
  const needs = dependencies(plan);
  assert.ok(verifyResults(plan.event, needs, workers).every(row => row.expected === row.actual));
  assert.throws(() => verifyResults(plan.event, { ...needs, plan: { result: "cancelled" } }, workers),
    /did not succeed/);
  assert.throws(() => verifyResults(plan.event, needs, ["chromium", "firefox", "firefox"]),
    /does not cover/);

  plan.run.browsers.firefox = "full";
  assert.throws(() => verifyResults(plan.event, dependencies(plan), workers), /Invalid CI browser scope/);
});

test("manual parity requires the explicit manual profile", () => {
  const plan = makePlan({ event: "workflow_dispatch", manualProfile: "parity" });
  const needs = dependencies(plan);
  const workers = ["chromium", "firefox", "webkit"];
  assert.throws(() => verifyResults(plan.event, needs, workers), /Invalid execution scope/);
  needs.firefox.result = "success";
  needs.webkit.result = "success";
  assert.ok(verifyResults(plan.event, needs, workers, "parity")
    .every(row => row.expected === row.actual));
});

test("required job exits unsuccessfully for failures, cancellations and unexpected skips", () => {
  const needs = dependencies(makePlan({ event: "merge_group" }));
  for (const result of ["failure", "cancelled", "skipped", undefined]) {
    needs.chromium = { result };
    const command = spawnSync(process.execPath, [`${__dirname}/result.cjs`, "chromium", "firefox", "webkit"], {
      env: {
        ...process.env,
        CI_NEEDS: JSON.stringify(needs),
        GITHUB_EVENT_NAME: "merge_group",
        GITHUB_STEP_SUMMARY: process.platform === "win32" ? "NUL" : "/dev/null",
      },
    });
    assert.equal(command.status, 1, command.stderr.toString());
    assert.match(command.stderr.toString(), /chromium: expected success, got/);
  }
});
