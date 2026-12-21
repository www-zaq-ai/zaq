const assert = require("node:assert/strict");
const { spawnSync } = require("node:child_process");
const { test } = require("node:test");
const { makePlan, parseDiff, pullRequestChanges } = require("./plan.cjs");
const { isReleaseMetadataChange } = require("./release-metadata.cjs");
const { validatePlan, verifyResults } = require("./result.cjs");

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

test("classifies application tests and stories without narrowing shadow execution", () => {
  const plan = makePlan({ event: "pull_request", paths: [
    "test/zaq/agent/example_test.exs",
    "test/zaq_web/live/example_test.exs",
    "storybook/components/example.story.exs",
  ] });
  assert.deepEqual(plan.impacts, ["application"]);
  assert.equal(plan.fallback, null);
  assert.equal(plan.candidate.checks.protobuf, false);
  assert.equal(plan.run.checks.protobuf, true);
  assert.deepEqual(plan.candidate.browsers, plan.run.browsers);
});

test("v1 unions worker coverage for isolated ExUnit tests, ingestion and browser helpers", () => {
  const testPath = "test/zaq_web/components/bo_layout_test.exs";
  const helper = "test/e2e/support/workflow-editing-browser.cjs";
  const input = { event: "pull_request" };
  const testOnly = makePlan({ ...input, paths: [testPath] });
  assert.equal(testOnly.policyVersion, 1);
  assert.deepEqual(Object.keys(testOnly.candidate.checks).filter(check => testOnly.candidate.checks[check]),
    ["format", "credo", "native"]);
  assert.equal(testOnly.candidate.browsers.chromium, "skip");
  assert.ok(Object.values(testOnly.run.checks).every(Boolean));
  assert.equal(testOnly.run.browsers.chromium, "full");

  const helperOnly = makePlan({ ...input, paths: [helper] });
  assert.equal(helperOnly.fallback, null);
  assert.equal(helperOnly.candidate.browsers.webkit, "parity");
  assert.equal(helperOnly.candidate.checks.native, false);

  const mixed = makePlan({ ...input, paths: [testPath, helper, "lib/zaq/ingestion/api.ex"] });
  assert.equal(mixed.candidate.checks.paradedb, true);
  assert.equal(mixed.candidate.browsers.chromium, "full");
  assert.equal(mixed.candidate.checks.protobuf, false);

  const rendered = makePlan({ ...input, paths: ["lib/zaq_web/components/design_system/button.ex"] });
  assert.equal(rendered.candidate.checks.paradedb, false);
  assert.equal(rendered.candidate.browsers.webkit, "parity");
});

test("release metadata requires matching version-only Git blobs across every comparison", () => {
  const paths = ["mix.exs", ".release-please-manifest.json", "CHANGELOG.md"];
  const comparison = { from: "before", to: "after", paths };
  const project = (version, dependency = ":old") =>
    `  def project do\n    [\n      app: :zaq,\n      version: "${version}",\n      deps: [${dependency}]\n    ]\n  end\n`;
  const verify = ({ mixAfter = project("0.20.0"), manifestAfter = "0.20.0", mode = "100644", ranges = [comparison] } = {}) => {
    const git = (command, ...args) => {
      if (command === "ls-tree") {
        return Buffer.from(paths.map(path => `${mode} blob abc\t${path}`).join("\0") + "\0");
      }
      assert.equal(command, "cat-file");
      const [commit, path] = args[1].split(":");
      if (path === "mix.exs") return Buffer.from(commit === "before" ? project("0.19.2") : mixAfter);
      return Buffer.from(JSON.stringify({ ".": commit === "before" ? "0.19.2" : manifestAfter }));
    };
    return isReleaseMetadataChange(ranges, git);
  };
  assert.equal(verify(), true);
  assert.equal(verify({ mixAfter: project("0.20.0", ":new") }), false);
  assert.equal(verify({ manifestAfter: "0.21.0" }), false);
  assert.equal(verify({ mode: "100755" }), false);
  assert.equal(verify({ ranges: [{ ...comparison, paths: [...paths, "mix.lock"] }] }), false);
});

test("only verified release metadata can propose Chromium alone and the full profile remains available", () => {
  const paths = ["mix.exs", ".release-please-manifest.json", "CHANGELOG.md"];
  const plan = makePlan({ event: "pull_request", paths, releaseMetadata: true });
  assert.deepEqual(plan.impacts, ["release_metadata"]);
  assert.deepEqual(Object.values(plan.candidate.browsers), ["full", "skip", "skip"]);
  assert.deepEqual(Object.values(plan.run.browsers), ["full", "parity", "parity"]);
  assert.ok(Object.values(plan.candidate.checks).every(Boolean));
  assert.doesNotThrow(() => validatePlan(plan, "pull_request"));
  assert.throws(() => validatePlan({ ...plan, impacts: ["build_config"] }, "pull_request"),
    /Invalid CI browser scope/);

  const full = makePlan({ event: "pull_request", paths, releaseMetadata: true, requestedPrProfile: "full" });
  assert.deepEqual(Object.values(full.candidate.browsers), ["full", "full", "full"]);
  const unverified = makePlan({ event: "pull_request", paths });
  assert.equal(unverified.fullValidation, true);
  assert.deepEqual(unverified.candidate.browsers, unverified.run.browsers);
});

test("mixed changes keep intentional full validation distinct from unknown paths", () => {
  const paths = ["README.md", "unknown", "test/zaq/example_test.exs"];
  const unknown = makePlan({ event: "pull_request", paths });
  assert.equal(unknown.fallback, "unmapped_paths");
  assert.equal(unknown.fullValidation, false);

  for (const fullPath of ["mix.lock", ".github/workflows/pages.yml", "test/support/factory.ex"]) {
    const full = makePlan({ event: "pull_request", paths: [...paths, fullPath] });
    assert.equal(full.fallback, null);
    assert.equal(full.fullValidation, true);
    assert.equal(full.impacts.includes("unknown"), true);
    assert.ok(Object.values(full.candidate.checks).every(Boolean));
  }
});

test("PR browser rollback leaves suite selection in shadow mode", () => {
  const plan = makePlan({ event: "pull_request", paths: ["README.md"], requestedPrProfile: "full" });
  assert.equal(plan.mode, "shadow");
  assert.deepEqual(Object.values(plan.candidate.browsers), ["skip", "skip", "skip"]);
  assert.deepEqual(Object.values(plan.run.browsers), ["full", "full", "full"]);
});

test("renames cover both paths and deletions retain their old path", () => {
  assert.deepEqual(
    parseDiff(Buffer.from("R100\0docs/old.md\0assets/css/new.css\0M\0README.md\0D\0docs/obsolete.md\0")),
    ["docs/old.md", "assets/css/new.css", "README.md", "docs/obsolete.md"],
  );
  const paths = parseDiff(Buffer.from("D\0docs/obsolete.md\0"));
  const plan = makePlan({ event: "pull_request", paths });
  assert.equal(plan.fallback, null);
  assert.equal(plan.candidate.browsers.chromium, "skip");
  assert.equal(plan.run.browsers.chromium, "full");
  for (const diff of ["D\0", "R100\0old\0", "M\0README.md", "T\0README.md\0"]) {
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
  assert.deepEqual(pullRequestChanges(pr, merge, git).paths, ["README.md", "mix.lock"]);
  assert.throws(() => pullRequestChanges(pr, merge, () => Buffer.from(`${base} ${merge}`)),
    /does not match/);
});

test("base changes must stay on the same first-parent history and preserve both branch diffs", () => {
  const [older, newer, head, merge, root, divergent] = ["1", "2", "3", "4", "5", "6"]
    .map(char => char.repeat(40));
  const history = {
    [older]: [older, root],
    [newer]: [newer, older, root],
    [divergent]: [divergent, root],
  };
  for (const [eventBase, testedBase] of [[older, newer], [newer, older], [divergent, newer]]) {
    const pr = { base: { sha: eventBase }, head: { sha: head } };
    const git = (command, ...args) => {
      switch (command) {
        case "show":
          return Buffer.from(`${testedBase} ${head}`);
        case "rev-list":
          assert.ok(args.includes("--first-parent"));
          return Buffer.from(history[args.at(-1)].join("\n"));
        case "merge-base":
          assert.equal(args.at(-1), head);
          return Buffer.from(args.at(-2) === older ? root : older);
        case "diff": {
          const [from, to] = args.slice(-2);
          if (to === merge) {
            assert.equal(from, testedBase);
            return Buffer.from("D\0docs/merge.md\0");
          }
          assert.equal(to, head);
          return Buffer.from(from === root ? "M\0docs/original.md\0" : "M\0docs/newer.md\0");
        }
      }
      throw new Error(`Unexpected git command: ${command}`);
    };
    if (eventBase === divergent) {
      assert.throws(() => pullRequestChanges(pr, merge, git), { code: "base_mismatch" });
    } else {
      assert.deepEqual(pullRequestChanges(pr, merge, git).paths.sort(),
        ["docs/merge.md", "docs/newer.md", "docs/original.md"]);
    }
  }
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
