const assert = require("node:assert/strict");
const { test } = require("node:test");
const { compare } = require("./ci-shadow.cjs");

test("shadow comparison only counts failures and time omitted by the candidate", () => {
  const suite = {
    suites: [{
      specs: [
        {
          tags: ["ui-parity"], file: "components.spec.js", line: 12, title: "dialog",
          tests: [{ status: "unexpected", results: [{ duration: 10 }] }],
        },
        {
          tags: [], file: "components.spec.js", line: 22, title: "workflow",
          tests: [{ status: "unexpected", results: [{ duration: 20 }] }],
        },
      ],
    }],
  };
  assert.deepEqual(compare([suite], "parity"), {
    kept: 1,
    omitted: 1,
    omittedMs: 20,
    omittedFailures: ["components.spec.js:22 workflow"],
  });
  assert.deepEqual(compare([suite], "skip"), {
    kept: 0,
    omitted: 2,
    omittedMs: 30,
    omittedFailures: ["components.spec.js:12 dialog", "components.spec.js:22 workflow"],
  });
});
