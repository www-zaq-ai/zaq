# ZAQ Testing Handbook

This document is the authoritative source for testing policy, design, and
implementation across ZAQ. Domain documentation may add constraints, but must not
duplicate or contradict this handbook.

## Objectives

ZAQ tests must:

- protect production behavior and security boundaries;
- execute the real implementation through stable public contracts;
- remain deterministic, isolated, readable, and fast;
- fail with enough context to diagnose the regression;
- cover meaningful branches and invariants, not merely increase line coverage.

Prefer the smallest test that provides production-relevant confidence. Tests should
assert observable outcomes, not the internal sequence used to produce them.

## Choosing a Test Level

| Test level            | Use when                                                                                                  | Avoid when                                                                            |
| --------------------- | --------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------- |
| Unit                  | One module's public contract can be exercised with deterministic inputs and collaborators                 | The behavior depends on an Ecto query, supervision, routing, or another real boundary |
| Collaborator contract | A behavior-backed boundary must be exercised with controlled responses                                    | Mocking an internal module would bypass the implementation under test                 |
| Integration           | Confidence depends on multiple real modules, the database, processes, events, or routing working together | The same behavior can be proven cheaply through one public module                     |
| Property              | A stable invariant must hold over a broad or combinatorial input space                                    | The requirement is a single concrete workflow or side effect                          |
| E2E                   | A critical user journey must be proven through the deployed interface                                     | Unit or integration tests already provide equivalent confidence                       |

Use contracted collaborator tests plus thin integration tests by default. A thin
integration test crosses only the boundaries necessary to prove the behavior; it is
not a broad test of unrelated subsystems.

Property tests complement example-based tests. E2E guidance, fixtures, and commands
live in `docs/e2e-testing.md`.

## Existing test behavior approval gate

**Do not change what an existing test verifies without explicit human approval.**
This applies at every test level, including unit, integration, property, LiveView,
component, and E2E tests. Approval of the feature or implementation plan does not
implicitly approve a test behavior change that was not disclosed.

- During planning, identify existing tests whose behavioral expectations would
  change. Present the current and proposed contract, the affected assertions or
  scenarios, and why production behavior should change. Obtain explicit approval
  for that scope before implementing the test behavior change; record the decision,
  approver, and source in Beadwork.
- If implementation or validation reveals an unplanned need to change a test's
  behavior, pause that change, investigate whether the failure is a regression,
  and ask for explicit approval with the same current/proposed contract and
  rationale. Record the decision before proceeding. A failing test or a desired
  production change is not itself authorization to change its expectations.
- Treat changes to expected values, removal or weakening of assertions, skipped
  or deleted tests, and changes to fixtures, mocks, setup, or generators that alter
  the scenario or what it verifies as test behavior changes. Do not relabel them
  as cleanup or mechanical repairs to bypass this gate. Approval does not permit
  hiding a regression; resolve conflicting behavior and keep regression coverage.
- New tests and mechanical repairs that preserve an existing test's assertions,
  scenario, and intent do not need this approval. Additional coverage that leaves
  the existing contract intact may proceed under the usual testing rules. Verify
  repairs and describe them in the PR.

This gate is distinct from the feature E2E authoring/UX approval gate below;
approval under one does not waive the other.

## Feature E2E approval gate

**Plan E2E early; author it only at feature finalization, after explicit human
UX/UI approval.** This applies to new or substantially rewritten feature journey
tests, not to running existing tests or testing behavior at smaller test levels.

### Track scope throughout development

- Assess E2E need during planning and whenever feature scope changes. Use the test
  level guidance above: not every feature or UI correction needs a browser test.
- When E2E is needed, create or reuse one dedicated Beadwork E2E issue for the
  feature. Keep it across iterations and PRs; do not create one per correction.
- Keep its description current with affected journeys/routes, scenarios and
  expected outcomes, acceptance criteria, existing specs to reuse, prerequisites,
  and approval status. Record removed or superseded scenarios and their rationale.
- If E2E is unnecessary, record why in the feature issue. Reassess when scope
  changes; do not generate tests merely to satisfy a planning template.

### Block authoring until approval

- Create a human UX/UI approval issue and make it depend on the feature's
  implementation steps. Make the E2E issue depend on that approval issue. Keep
  the approval issue open while awaiting the human, so E2E is not in `bw ready`.
- Do not write new feature specs, expand journeys, or substantially rewrite them
  during implementation, prototyping, or correction loops. Update the E2E issue
  instead. Stop and report the approval blocker rather than self-approving.
- Close the approval issue only after implementation is complete and the human
  explicitly approves the feature's UX/UI for E2E finalization. Record who approved,
  when, the source message or review reference, and the approved scope in Beadwork.
  Passing tests, silence, a merged iteration PR, prototype acceptance, and approval
  of individual components or replacement rows are not final feature approval.
- If material UX/UI changes reopen the approved scope before finalization, reopen
  the approval gate, update scenarios and prerequisites, and pause E2E authoring
  until renewed approval. Do not rewrite tests for each intermediate revision.
- After approval, implement the consolidated coverage against the completed
  feature, run the required E2E validation, and record results before closing its
  issue. An iteration can finish with E2E blocked; the overall feature cannot be
  declared complete while required E2E work is outstanding. If scope removes the
  need for E2E, record the reassessment and rationale rather than silently closing it.

### Keep immediate regression protection

- Continue unit, integration, LiveView/component, and applicable property tests,
  coverage checks, `mix q`, and browser-based UI inspection during iterations.
- Continue running existing E2E tests wherever required by the workflow. Deferring
  authoring does not waive execution or permit ignoring failures.
- Existing E2E tests may receive minimal repairs when spotted, such as selector
  changes, **only if they preserve the assertions and original intent**. Changes
  to their behavioral expectations require the [existing test behavior approval
  gate](#existing-test-behavior-approval-gate); never weaken/remove assertions,
  skip tests, or change expected behavior to hide a regression.
- A confirmed regression still needs a reproducing test. Prefer a smaller test
  level; if only new browser coverage can prove it, ask the human for an explicit
  exception to the authoring gate and record the decision in Beadwork. Do not
  silently defer regression protection or treat behavior changes as selector repairs.

## Selecting Scenarios

Start from the public contract and enumerate only applicable scenarios:

- successful behavior and meaningful output variants;
- validation boundaries, empty values, malformed input, and invalid transitions;
- collaborator errors, timeouts, retries, and exhausted retries;
- authorization and scope defaults, especially missing identity;
- duplicate, reordered, or concurrent events where ordering or idempotency matters;
- persistence success, rollback, uniqueness, and not-found behavior;
- regression cases that reproduce a confirmed defect.

Every regression fix must include a test that fails for the original defect. Do not
create Cartesian-product test suites when one property or boundary example proves the
same rule more clearly.

## Assertions and Observable Behavior

Assert what a caller or collaborating boundary can observe:

- returned values and errors;
- persisted records and transaction outcomes;
- emitted `%Zaq.Event{}` values and messages;
- process lifecycle or state exposed through a supported interface;
- external requests made through a behavior contract;
- rendered UI and user-visible effects.

Prefer exact assertions for required fields and important values. Avoid assertions
that merely confirm a broad shape when incorrect content would still pass. Include
identifiers and relevant values in assertion patterns so failures remain diagnostic.

Do not assert private function calls, incidental message order, internal state layout,
or query count unless that detail is itself a required contract. Never copy production
logic into a test to calculate the expected result; use independently known examples or
invariants.

## Collaborators and Mox

Exercise real internal modules whenever practical. Introduce a controlled collaborator
only at a genuine boundary such as HTTP, email, storage, an LLM provider, time, or
another nondeterministic service.

Use Mox when the boundary has a behavior and the test must deterministically control or
verify its response:

- define mocks once under `test/support/`;
- use `setup :verify_on_exit!` so unmet expectations fail the owning test;
- prefer process-private expectations and stubs so tests remain `async: true`;
- use `Mox.allow/3` when a known child process invokes the mock;
- use global Mox mode only when ownership cannot be expressed; isolate those tests in an
  `async: false` module;
- use `expect/4` when the call is part of the behavior under test and `stub/3` when it is
  incidental setup shared by multiple calls;
- verify contract-relevant arguments rather than matching every incidental field.

For NodeRouter, never blanket-stub `Zaq.NodeRouterMock`. Stub `dispatch/1` per test with
a `%Zaq.Event{}` pattern, or assert the exact event when dispatch is the behavior under
test.

Prefer a small deterministic fake over many Mox expectations when stateful behavior is
the contract and call order is not. Never call external networks from automated tests.

## Dependency Injection and Global State

Global state includes application environment, globally registered processes, global
Mox mode, persistent terms, shared ETS tables, filesystem paths, and other resources
visible across test processes. Avoid it as a test seam.

Follow the production dependency-boundary rules in `docs/conventions.md`. Test coverage
should use seams designed with the implementation, not trigger a later refactor or the
addition of test-only hooks.

When production code reads runtime configuration:

- read it through `Zaq.Config.get/4`;
- let the public call accept an opts keyword list;
- pass `config: TestConfig` for direct calls;
- pass the override through `%Zaq.Event{opts: [config: TestConfig]}` or the event helper's
  opts argument for routed calls;
- thread opts into spawned processes that need the same override.

Tests should override dependencies at the public boundary. Internal pure functions
should receive resolved modules or values and should not need their own opts parameter.

Only mutate application environment when injection is impossible and the global
behavior itself is under test. Put those scenarios in a dedicated `async: false` module,
capture the original value, and restore it with `on_exit/1`.

Do not add public functions, test-only branches, compile-time test flags, test callbacks,
or test-library calls to production modules solely to make them testable. Add a
production-meaningful seam or test through the public contract instead. Test-only
modules and Ecto SQL Sandbox calls belong under `test/`, never in production code.

## Determinism

Control every nondeterministic input that affects the assertion:

- inject clocks or pass explicit timestamps when time is part of the behavior;
- inject or seed randomness and assert invariant properties rather than random values;
- use unique factories or identifiers for globally constrained records;
- isolate filesystem work in per-test temporary directories and remove it in `on_exit/1`;
- avoid fixed process names unless the name is the contract;
- do not depend on local environment variables, test execution order, or data left by
  another test.

Freeze only the inputs relevant to the scenario. Avoid brittle snapshots of large
structures when focused assertions express the contract better.

## Processes, Concurrency, and Synchronization

Start processes with `start_supervised!/1` so ExUnit cleans them up. Monitor processes
when termination is part of the behavior:

```elixir
pid = start_supervised!({Worker, opts})
ref = Process.monitor(pid)

assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
```

Synchronize on observable events rather than elapsed time:

- use `assert_receive` for completion, emitted events, and state-change notifications;
- use `Process.monitor/1` and assert the `:DOWN` message for termination;
- use `_ = :sys.get_state(pid)` as a synchronization barrier after messages sent to a
  GenServer when its state need not be asserted;
- subscribe to the relevant PubSub topic before triggering the action, then assert the
  published event;
- use `Task.await/2` when the task handle is part of the production API;
- query persistence only after receiving the production completion signal.

Do not use `Process.sleep/1`, `:timer.sleep/1`, arbitrary delays, repeated polling, or
`Process.alive?/1` to coordinate tests. Timeouts on `assert_receive`, `Task.await/2`, and
similar calls are failure bounds, not delays; keep them as short as reliability permits.

A sleep is allowed only when elapsed wall-clock time is itself the behavior under test
and no injectable clock or timer seam exists. Such a test must be `async: false`, use the
minimum duration, and include a comment explaining why event-based synchronization is
not possible.

Do not add test-only notifications to production code. Prefer an existing production
boundary or introduce an event that has production meaning.

## Async Test Isolation

Default to `use ExUnit.Case, async: true`. Keep async-safe scenarios separate from tests
that mutate global state so one exceptional test does not serialize an entire unrelated
suite.

Use `async: false` when a test mutates or relies on shared VM state, including:

- application environment without per-call injection;
- global Mox mode;
- fixed global process names;
- shared filesystem paths, ETS tables, or persistent terms;
- SQL Sandbox shared mode.

An `async: false` test is not automatically isolated from async modules. It must still
restore global state and avoid keys or resources concurrently used by async tests.

## Database Tests

Use `Zaq.DataCase` and Ecto SQL Sandbox for database isolation. Build the minimum data
needed for the behavior and assert persisted outcomes through the public context where
possible.

When a process started by the test needs database access, start it first and allow its
PID from test setup:

```elixir
pid = start_supervised!({Worker, opts})
Ecto.Adapters.SQL.Sandbox.allow(Zaq.Repo, self(), pid)
```

Never call SQL Sandbox from a production module or from `init/1`. Use shared sandbox mode
only in `async: false` tests where explicit ownership cannot model the process tree.

When a test verifies committed state across independent database connections or
stops an Engine process while another process must still access the database,
use `Zaq.TestSupport.EngineRuntimeCase`. It runs a real Engine peer with an
ordinary pool against a disposable, migrated PostgreSQL database. The test can
read committed state through an independent observer. Synchronize on process
monitors or lifecycle events, and keep intentional database-unavailability
tests separate from normal startup and shutdown tests. Pass the module
namespaces under test so coverage runs include their code executed in the peer.

Prefer factories or builders that produce valid records, then override only fields
relevant to the scenario. Use changesets or public contexts when their behavior matters;
insert directly only when the test is intentionally arranging unrelated persisted state.
Use unique values for database constraints so async tests cannot collide.

## Test Data and Support Code

Before adding support code, inspect `test/support/` and nearby tests for existing:

- factories and builders;
- fixtures and data-case helpers;
- event and NodeRouter helpers;
- Mox definitions, fakes, and stubs;
- authentication and connection setup.

Reuse helpers when they preserve the scenario's intent. Keep important inputs visible in
the test instead of hiding them behind a generic setup function. Extract a helper after
meaningful duplication appears, not in anticipation of reuse.

Keep fixtures minimal and deterministic. Prefer builders with explicit overrides over
large shared fixtures. Avoid setup that creates data unused by most tests in the module.

### Agent tool-call integration tests

Use `Zaq.TestSupport.ToolCallingLLMStub` for a single tool call followed by a
final answer. It replaces only the LLM HTTP boundary; invoke the configured
agent through `Executor.run/2` so Factory and Jido.AI execute the registered tool.

The disk, HTTP and browser flows use `Zaq.TestSupport.IntegrationAgent.create!/4`
for common credential/agent creation and monitored runtime shutdown. Pass the
local LLM endpoint, unique Executor scope, scenario job and enabled tool keys
explicitly. Keep routes, stub startup, completion waits and assertions in each
flow test so their behavioral differences remain visible.

```elixir
routes = [
  %{match: &String.contains?(&1, "add 2 and 3"), tool: "add",
    arguments: fn _message -> %{value: 2, amount: 3} end}
]

{child, endpoint} = ToolCallingLLMStub.server(routes,
  final_response: fn %{tool_result: result} -> "Observed: #{Jason.encode!(result)}" end)
start_supervised!(child)
# Point a fixture credential at endpoint, enable arithmetic.add, and run Executor.
assert_received {:llm_tool_call, "add", %{"value" => 2, "amount" => 3}}
assert_received {:llm_tool_result, "add", result}
assert result === %{"ok" => true, "result" => %{"result" => 5.0}}
refute_received {:llm_stub_error, _}
```

Create the helper inside the test/setup process: its unnamed state Agent is
automatically supervised by ExUnit. `handler/1` also supports direct composition
with `OpenAIStub.server/2`. Observations default to the caller; override with
`:test_pid`. Both entry points require `:final_response` (text or unary callback).
Each instance defaults to one interaction. For sequential incoming messages on
the same live agent, set `max_interactions: N`: each message still has exactly one
tool call followed by a final answer. The stub requires previously observed input
and its emitted final answer to remain in history before the next user message;
it rejects replayed, altered, or excess turns. Raw callback requests remain intact.
Ordered predicate routes match the latest user text, which may
include a runtime timestamp. Only advertised function names can be selected.

Results correlate by `call_id` and preserve the actual Jido envelope: JSON is
decoded without unwrapping it; plain text and content arrays remain unchanged.
The final-response callback also receives `:raw_output`, `:raw_request_body`,
`:user_message`, `:tool`, `:arguments`, and `:call_id`. The call observation alone
does not prove execution: always assert the independently expected tool result
and normal final agent response. See `ToolCallLoopStubTest` for two-route coverage.

Decision requests reuse `OpenAIStub` with an explicit route handler and
`decision_response/2` for scripted provider answers. Keep method, path, payload and
expected answers visible in the test; the fixture does not infer decisions from
input. Compose decision and conversational handlers by route when a tool calls an
evaluation model, leaving ReqLLM encoding and decoding real.

`DiskDocumentFlowIntegrationTest` demonstrates four sequential messages: search,
download using the returned alias, create, and list. It retains one runtime scope
so Factory can expand the server-scoped alias. Files use a UUID-named directory
inside the existing `default` volume; a readable neighboring directory verifies
search/list scope and that unrelated files remain unchanged. The disk config and
read/write grants live in the database sandbox. This full-runtime test uses
`async: false`: the singleton ServerManager performs startup database reads and
cannot be allowed by multiple independent sandbox owners at once. Cleanup waits
for its agent to stop and deletes only the owned directory tree.

`HttpRequestFlowIntegrationTest` uses six sequential messages against a local
API: GET, OPTIONS, PUT, DELETE, POST without authentication (401), and POST with
a persisted header credential (200). It reuses `OpenAIStub` for the external API
and `ToolCallingLLMStub` for the LLM. Engine policy/credential preparation,
NodeRouter and Channels transport remain real. The sandboxed policy permits
loopback only on the API server's port and only for the tested methods; other
address protections retain their defaults. Tests assert actual method/path,
query encoding, JSON bodies, header injection, correlated tool results and final
answers. The credential is checked as ciphertext in storage, and its value must
not appear in LLM requests, arguments, results or answers. Before the next message,
the test uses Jido's event-driven completion wait: stream completion can precede
the parent agent's terminal state update. QUERY is deliberately
excluded pending [transport support (#729)](https://github.com/www-zaq-ai/zaq/issues/729).

`BrowserFlowIntegrationTest` is opt-in (`--include real_browser`) and drives
actual Chromium through the registered `web_browsing` tool. It checks a two-page
local site's content, link navigation, entered form data, and one server-observed
submission with confirmation. The real browser is never mocked. See
`docs/e2e-testing.md` for pinned CLI prerequisites, session cleanup, and the manual
CI job that reuses Docker's production browser runtime.

Unmatched routes, malformed requests, mismatched calls/results and extra turns
raise and send `{:llm_stub_error, diagnostic}`; failed instances stay failed.
Diagnostics omit content to avoid leaking private data. Nested-agent and
materialization flows with multiple calls per ask, pre-existing unobserved history,
or context rewriting/compaction should keep
using `MultiAgentOpenAIStub` SSE builders directly. Its structured
`latest_user_message/1` and `tool_results/1` helpers understand Responses API
input arrays, not Chat Completions messages.

## Property-Based Testing

Use `ExUnitProperties` and `StreamData` when at least one condition applies:

- the valid input space is large or unbounded;
- logic enforces idempotency, monotonicity, normalization, round-trip consistency, or
  ordering;
- permission or security boundaries depend on defaults and guards;
- branch combinations are impractical to cover reliably with examples;
- mappings or state transitions must reject all malformed values.

Common ZAQ properties include:

- `normalize(normalize(value)) == normalize(value)`;
- `decode(encode(value))` equals the original value or its documented canonical form;
- absent identity never widens permissions;
- scores, ranks, and counters remain within valid bounds;
- required result keys and types are preserved;
- deterministic mappings never emit malformed IDs or invalid transitions.

Define the invariant in plain language before writing the property. Keep generators
domain-constrained and bounded. Prefer several focused properties over one mega-property.
Do not generate unrealistic garbage unless rejection of arbitrary input is the contract.

Property tests do not replace concrete regression examples or integration tests. Use a
fixed seed while investigating a failure and commit a minimal example test for a
confirmed defect. When an applicable change has no property test, document why in the
PR.

## Anti-Patterns

Do not:

- mock the module under test or every internal collaborator;
- reproduce the implementation in test assertions;
- expose private internals solely for testing;
- depend on sleeps, polling, execution order, or another test's data;
- blanket-stub a router or collaborator so unexpected calls silently pass;
- assert only that a result is non-nil or has a broad shape;
- test framework or library behavior ZAQ does not own;
- create oversized setup blocks or fixtures unrelated to most scenarios;
- use line coverage as a substitute for branch, error, and invariant coverage;
- add test-specific behavior to production code.

## Coverage and Validation

Review coverage alongside:

- public and critical behaviors and meaningful branches exercised;
- failures and boundary conditions covered;
- permissions
- applicable invariants tested;
- production code actually executed;
- tests remaining deterministic and async-safe.

Read and follow the [validation lifecycle](WORKFLOW_AGENT.md#phase-4--validate) for issue checks, coverage handoff, failure handling and final human approval. This handbook owns test design, not command timing; numerical targets remain in coverage-specific instructions.

- For invariant-heavy changes, reviewers should expect at least one property test.

---

## Review Checklist

- The chosen test level is the smallest one that provides production-relevant confidence.
- Tests execute real production paths and assert observable behavior.
- Success, failure, boundary, security, and concurrency scenarios are covered where applicable.
- Mox is used only at behavior-backed boundaries and expectations are process-safe.
- Runtime dependencies use `Zaq.Config` or another explicit production seam.
- Async tests do not mutate shared state; unavoidable global-state tests are isolated and restore it.
- Processes are supervised and synchronization relies on events, monitors, or barriers, not sleeps.
- Database ownership and child-process access are explicit.
- Existing support helpers are reused without hiding scenario intent.
- Applicable invariants have focused property tests.
- Changes to existing test behavior have explicit, recorded human approval.
- No test concerns leak into production code.
- Coverage is at least 95%, or the exception is documented.
- `mix q` passes.
