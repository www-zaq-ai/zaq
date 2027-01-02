# E2E Testing Guide

## Overview

E2E tests use [Playwright](https://playwright.dev/) and live in `test/e2e/`. The server runs on port `4002` with `MIX_ENV=test E2E=1`, which enables special `/e2e/*` endpoints for direct DB seeding.

For **when to author tests**, follow the authoritative
[feature E2E approval gate](testing-approach.md#feature-e2e-approval-gate): track
and update one Beadwork E2E issue during iterations, but implement consolidated
feature coverage only after implementation and explicit human UX/UI approval.
Running existing tests continues as required. Minimal repairs to existing tests
must preserve assertions and intent, never weaken them to hide regressions.

The separate [real browser-tool integration](#real-browser-tool-integration-flow-3)
uses ExUnit and the production `agent-browser` CLI, not the Playwright journey suite.

Storybook checks use the dev server on port `4000`. In dev, `mix assets.build`
builds both the production `app.css` and the separate `app.dev.css` preview bundle;
the dev server watches both. Storybook loads `app.dev.css`, so the production
asset build performed by `npm test` cannot overwrite its sandbox/theme styles.
Keep those output paths separate when changing asset profiles.

The dev-only Storybook entry also guards PhoenixStorybook 1.3's delayed iframe
height measurement against frames removed by LiveView patches. It preserves
per-variation iframe isolation and replaces only the upstream inline resizer;
JavaScript errors are not suppressed. Its lifecycle checks use a controlled
scheduler in `test/e2e/support/storybook-iframes.test.cjs`.

```
test/e2e/
├── playwright.config.js     # Playwright config (port, timeout, browser)
├── support/
│   ├── bo.js                # Shared page helpers — add ALL reusable functions here
│   └── global-setup.js      # One-time startup: asset check + /e2e/health
└── specs/
    ├── agents.spec.js
    ├── ingestion.spec.js
    ├── people.spec.js
    ├── system_config.spec.js
    └── ...
```

---

## Real browser-tool integration (Flow 3)

`test/zaq/agent/browser_flow_integration_test.exs` is tagged `:real_browser` and
excluded from normal test runs. Explicitly enabled runs **fail**, rather than
silently skip, when the pinned CLI or a usable Chromium is unavailable.

Prerequisites:
- Normal Mix test dependencies and PostgreSQL, using `config/test.exs` sandbox settings.
- `agent-browser` matching `priv/browser/agent-browser.version` (the same file
  Docker verifies after its Cargo install). Set `AGENT_BROWSER_BIN` to that executable
  when it is not the default on PATH. A global older CLI need not be replaced.
- For the Cargo-only installation, set `AGENT_BROWSER_NATIVE=1` to select the
  intended self-contained Rust/CDP backend explicitly. Do not infer the installed
  binary's default backend from the upstream source tag: CI reached URL validation
  with both `AGENT_BROWSER_NATIVE=0` and `1`. The previous missing-Node-daemon
  explanation was not established. A successful `--version` check does not verify
  browser launch.
- Chromium/Chrome executable; set `AGENT_BROWSER_EXECUTABLE_PATH` to its absolute
  path. The Docker runtime uses `/usr/bin/chromium`, `fonts-liberation`, writable
  `/app` as HOME, and `--no-sandbox,--disable-dev-shm-usage` container flags.

```sh
AGENT_BROWSER_BIN=/absolute/path/to/agent-browser \
AGENT_BROWSER_NATIVE=1 \
AGENT_BROWSER_EXECUTABLE_PATH=/absolute/path/to/chromium \
mix test test/zaq/agent/browser_flow_integration_test.exs --include real_browser
```

Do not set `E2E=1`; no Phoenix server, frontend build, Node, or Playwright package
is needed for this test. It starts its own loopback HTML site and mocked LLM,
then calls the real configured agent and `web_browsing` tool for every command.
The test checks presentation text, navigation URL, form input via a live preview,
the exact POST nonce/value, and a confirmation page. After the first successful
navigation, it also calls the real browsing tool against `localhost` on the same
fixture port while only `127.0.0.1` is allowed. It requires an explicit policy
denial and no new fixture request, then completes the flow in the same session.
The test configures the real administrator-owned domain policy rather than passing
a removed `allowed_domains` tool argument. A separate screenshot scenario opens a
local form page through the Agent, captures it twice using the real CLI, and verifies
two distinct signed Records and nonempty PNGs with valid dimensions in a unique
folder beneath the configured Disk volume. Temporary capture files must be gone.
Each incoming message waits
for Jido's actual terminal state before the next one. Selector waits replace
timed sleeps. A unique browser session is closed through the agent on success.
Teardown closes it only when the asserted tool close did not complete, so failed
assertions do not leave a session running or race a second close against daemon exit.

### GitHub CI

Manually dispatch **Browser Tool Integration** (`.github/workflows/browser-tool.yml`).
It builds Docker's `browser-runtime` target, starts it non-root with host networking,
and runs Mix on the Ubuntu runner against the PostgreSQL service. Host networking
lets container Chromium reach the ephemeral site on runner loopback. This job is
separate from the existing three-browser Playwright matrix and is not required by
normal test runs. A new dispatch-only workflow becomes discoverable in GitHub's
Actions UI once it exists on the default branch.

`test/support/bin/agent-browser-container` forwards argv with `docker exec` to
the **real** CLI in that container. It is not a fake executable and does not
fabricate tool output. The production `app` image inherits the same browser
runtime stage, including the CLI, Chromium, native backend selection, libraries,
fonts and launch flags. The workflow logs the CLI version, Chromium version and
local image ID, then runs `sh test/support/bin/browser-runtime-smoke` to check
**raw Chromium only**, using `--dump-dom about:blank` and an isolated temporary
profile. Each command has a 20-second deadline plus a 5-second kill grace inside
the container; the workflow also bounds the whole step. The profile is cleaned up
on success or failure. Its stdout/stderr is retained as a seven-day artifact.

Mix runs on the CI host while the browser runs in Docker with the host runner's
UID/GID. CI bind-mounts `TMPDIR` for screenshots and `AGENT_BROWSER_SOCKET_DIR`
for request-owned socket directories at the same absolute paths in the container.
The Disk datasource itself is **not** mounted into the browser container; the
stored PNG assertions therefore prove a real upload. To run the suite through
`test/support/bin/agent-browser-container` locally, set both variables and use
matching mounts and permissions before running `mix test`. Use a short socket
root so the session paths fit within the Unix socket path limit.
On Docker Desktop for macOS, container `127.0.0.1` does not reach the host fixture.
Set `ZAQ_BROWSER_FIXTURE_HOST=host.docker.internal` on the host test process and
set the container's `AGENT_BROWSER_ALLOWED_DOMAINS=host.docker.internal` instead.
Only for this explicit local override, the trusted fixture binds to all interfaces
so the container can reach it; CI keeps its loopback-only bind and policy.

All CLI navigation uses the existing Bandit `BrowserFlowSite` in the integration
test. There is no extra server, CLI probe session or warm-up navigation. The first
`Executor` request opens its `http://127.0.0.1:<port>` URL with the domain allowlist
unchanged. Do not navigate the CLI to `about:blank`: its missing hostname is
rejected by allowlist validation, even though raw Chromium can render it.

If the first open or its assertions fail, the original assertion is re-raised with
whether the test observed the fixture's `GET /` notification. This is an observation
at failure time, not proof that no request can arrive later. In container runs the
failure also includes bounded `docker inspect` and process-name output **before**
the existing session cleanup. No additional browser command is issued. The normal
page-content, URL, and form assertions remain the acceptance checks.

An
`always()` cleanup step attempts to remove the container and its daemon sessions
after success or failure, and reports removal failures; forced runner termination
can prevent cleanup. The final diagnostics step reports container state and process
names, not full argv/environment or daemon log files. Raw smoke output is from a
trusted blank page only; first-open diagnostics appear in the Mix test failure.
Ordinary tool timeouts still report a generic error to the LLM.

The CLI is built with Cargo `--locked` from the immutable upstream commit in
`priv/browser/agent-browser.revision`; the build verifies its reported version
against `priv/browser/agent-browser.version`. Both production and CI inherit this
same build. The current pin is v0.38.1, commit
`aff6125c023b810ea3f2e5deec5379e9a4270bdc`.

The published crates.io 0.19.0 package processes `Fetch.requestPaused` only at
command boundaries: allowlisted navigation can wait for a paused request that
cannot be resumed while the navigation command is running. The earlier v0.22.0
pin (`ce1f1f5f8123b97f16aa08e9375659fcdf9c47ab`) introduced a background Fetch
handler before interception; v0.38.1 includes that fix, with allowlisted navigation
still covered by the real integration test. v0.22.0 was not available through
crates.io when first pinned, so changing only
the version argument of the old registry install would fail. Do not remove
the allowlist or raise timeouts to work around this dependency defect.

To install the same source locally without replacing a global CLI:

```sh
cargo install agent-browser --git https://github.com/vercel-labs/agent-browser.git \
  --rev "$(cat priv/browser/agent-browser.revision)" --locked --root /your/isolated/install
```

Use that install's `bin/agent-browser` as `AGENT_BROWSER_BIN`. Chromium
and the Debian base currently follow their existing rolling package/image tags;
they are **not** exact-version/digest pinned. Sharing the stage prevents divergent
installation logic, not package drift across builds on different dates. Review
the logged versions when comparing runs; pinning Debian snapshots/digests would
be a separate update/security-maintenance decision.

The browser runs with its container sandbox relaxed, as in production. Tests
restrict allowed domains to `127.0.0.1` and use only trusted local fixtures;
do not repurpose this job for browsing untrusted websites. No repository secrets
or host browser profiles are mounted into the browser container.

## Running Tests

### Playwright browser profiles

`mix e2e` runs all journey specs on Chromium, Firefox, and WebKit. Install them
with `npm exec --prefix test/e2e -- playwright install chromium firefox webkit`.
To run just the browser-sensitive journeys, use `npm --prefix test/e2e run
test:parity`. To check the component previews on another browser, run
`STORYBOOK_BROWSER=firefox mix storybook` or `STORYBOOK_BROWSER=webkit mix
storybook` with the development assets built.

The `@ui-parity` tag selects existing real-page tests: keyboard and touch
interactions, responsive layouts, modals, searchable selectors, file uploads,
and LiveView updates. Keep browser-specific regressions in this profile. The CI
browser workers also run the navigation lifecycle checks for their engine.

| GitHub Actions event | Chromium | Firefox and WebKit |
| --- | --- | --- |
| PR, including impact shadow runs | Full | Parity |
| Merge queue | Full | — |
| Nightly on the default branch (02:37 UTC) | Full | Full |
| Manual **E2E** workflow (default profile) | Full | Full |

Set the repository Actions variable `ZAQ_PR_BROWSER_PROFILE=full` to restore
full Firefox and WebKit PR runs independently of impact selection. Manual runs
can also select the parity profile.
Compare the full inventory with `--list --project=journeys-firefox` and the
parity inventory by adding `--grep '@ui-parity\b'` to `npm exec --prefix
test/e2e -- playwright test --config test/e2e/playwright.config.js`. The job
summary compares actual results with the candidate when they differ; browser
artifacts retain the HTML report, JSON results and failure traces. See
[PR validation and rollout](workflows.md#pr-validation-and-rollout) before
enabling selection on PRs.

### Extension UI and licensing (isolated, no reset)

The extension browser matrix uses the real BO Endpoint and authenticated
Gateway fixtures inside SQL Sandbox. Install the three Playwright engines,
build local assets, and point `GATEWAY_UI_COMBINED_FIXTURE`,
`GATEWAY_UI_LICENSING_FETCH_FIXTURE`, and `GATEWAY_UI_LICENSING_HISTORY_FIXTURE`
at the current executable pins from Gateway's `docs/ui-licensing-checkpoint.md`.

```sh
mix test test/zaq_web/components/extension_ui_test.exs --only real_browser
```

Use `--only browser_engine:chromium` on the same file to run a single engine.
The suite covers Inventory navigation and focus return, protected settings
validation, effective and inactive licensing views, repeat Upload and signed
Fetch, snapshot recovery, and authorization loss. It checks both routes with
no configured Gateway and with a configured peer stopped, then verifies restored
licensing content after reconnect. It also checks that a connected, unenrolled
Gateway displays one notice with a native enrollment link and no license
controls. After the Gateway reads a signed test binding, the open Add-ons page
replaces the notice with Upload, Fetch, and empty history. The suite uses a
loopback Portal for Fetch. It does not reset a shared E2E database or expose
test-only HTTP routes.

### Channel history execution journey (isolated, no reset)

After explicit PR B behavior approval, the consolidated history browser journeys
run through the real Endpoint on an ephemeral loopback port inside SQL Sandbox.
They reuse the production-path Mattermost/email ingress fixtures and configured
native agent/tool execution; only external model/provider/SMTP boundaries are
replaced. Normal BO login uses CSRF forms. Private process checkpoints coordinate
browser observations and ingress; no public test-only endpoint is added.

```sh
mix test test/zaq/channels/history_strategy_full_flow_test.exs --only browser_engine
```

The matrix has 21 browser cases across Chromium, Firefox and WebKit, each checking
390px and 1280px. It covers Shared/Direct/Replicated persisted answer inspection
after fresh reload, exact measured tokens/call counts/latency, expandable real
tool arguments/results, staff denial, concurrent Person-owned answers and
recipient-only isolation. Live cases show pending admitted work, accepted own
steering, revoked access, denial of new unadmitted input, one persisted/delivered
answer and exact runtime retirement. Late-closure cases retain the immutable
rejected receipt, one linked accepted recovery, both public answers and no grants.
Native boundary assertions retain their five-second deadlines; browser login is
prepared before held model execution in the live journey.

To include the existing complementary native histories (busy-lease continuation,
manual-access survival, retained tool pairs, fresh-read denial, delayed provider
confirmation/failure and persistence) without resetting a database:

```sh
mix test test/zaq/channels/history_strategy_full_flow_test.exs \
  test/zaq/channels/mattermost_shared_history_integration_test.exs \
  --include real_browser --max-cases 4 --seed 0
```

Do not combine `--only browser_engine:chromium` with `--include real_browser` to
filter one engine: ExUnit includes are additive, so that selects all browser cases.
Use `--only browser_engine:chromium` alone. Native stream-timeout propagation is
separately deferred; these are bounded-provider journeys, not a timeout fix.
Screenshots are written under `test/e2e/test-results/history-*.png`.
No E2E bootstrap, port-4002 demo restart, database reset or real provider credentials
are needed. Install the same Playwright dependencies/engines as other browser tests.

### Channel delivery visibility (isolated, no reset)

After the completed-UX approval recorded in `zaq-rgo.6`, run:

```sh
mix assets.build
mix test test/zaq_web/channel_delivery_visibility_browser_test.exs --include real_browser --timeout 180000
```

Chromium, Firefox and WebKit exercise the real BO login, Endpoint, committed
answer/evidence persistence, Channels-to-Engine reporting, scoped asynchronous
PubSub invalidation and authorized incremental reads. Answers use deterministic
capture/admission/finalization fixtures, not a model run. Definite rejection and
later acceptance use the real Mattermost adapter against local HTTP; timeout is
injected only at the transport callback. No BO read or persistence is mocked.

The journey checks inline ordering, safe errors, retained DOM/focus/scroll,
desktop/mobile stored information and traces, independent pending pagination,
deferred association, duplicate hints, unrelated transcript isolation, staff
denial and live role revocation. A deliberately dropped UI dispatch leaves the
committed outcome intact; reload displays it without replay or data repair.
Screenshots are written to `test/e2e/test-results/channel-delivery-*.png`.
The existing domain tests separately verify outer-owner commit/rollback timing,
fixed-target scoping and notification-failure isolation. No public test endpoint,
database reset, provider account or retry/cancel transport operation is added.

### Real embedded widget lifecycle (isolated, no reset)

```sh
mix test test/zaq_web/widget_lifecycle_browser_test.exs --include real_browser --timeout 180000
```

Requires the installed widget package's bundled assets and the Playwright engines
described below; no separate widget checkout, E2E server or database reset is used.
The journey serves the real host Endpoint and a local parent application on
ephemeral ports inside SQL Sandbox. The parent backend signs fresh connector-scoped
JWTs; the real embed SDK, iframe, scoped cookie/CSRF bootstrap, LiveView socket,
adapter, WebBridge, NodeRouter, Engine, native configured Agent and arithmetic tool
all run unchanged. Only the LLM HTTP boundary uses the existing OpenAI fixture.
Tool-call requests alone are insufficient: the fixture checks the actual arithmetic
result returned by native execution before permitting the final answer.

Chromium, Firefox and WebKit cover desktop success and mobile reload while native
execution remains pending, followed by authenticated canonical-history restoration
with identical invocation IDs, states and durations. Each engine also covers provider
failure, native cancellation and actual worker death, before and after partial text.
Private process checkpoints hold/release the LLM stream and initiate native fault
injection, never fabricate widget events or final responses. Cancel/crash cases hold
the provider until the real terminal reaches the browser, then release a late answer
and verify it cannot replace the failure. Persisted execution state and absence of
fabricated public answers are checked independently of browser presentation.

Additional Chromium cases exercise simultaneous connector-isolated requests and
foreign-history denial, NONE routing without an assistant, and an inactive sender's
pre-Agent rejection with draft retention. The embedding origins are different ports
on the same loopback site, using explicit unpartitioned Lax development cookies;
this is not proof of cross-site third-party-cookie or external HTTPS acceptance.
Failure screenshots are written to `test/e2e/test-results/widget-lifecycle-*.png`.
Synchronous waiting remains covered by the separate `Web.SyncReply` integration tests.

### Configured-only routing (isolated, no reset)

After the completed-UX approval recorded in `zaq-nnx.9`, run:

```sh
mix test test/zaq_web/configured_routing_browser_test.exs --include real_browser --include paradedb --timeout 180000
mix test test/zaq_web/widget_lifecycle_browser_test.exs --only routing_inheritance --timeout 180000
```

These journeys reuse the ephemeral Endpoint/SQL Sandbox browser harness, regular
BO login, real Engine routing and native configured Agent execution. Only external
LLM HTTP is stubbed. Chromium, Firefox and WebKit check Global save/reload, chat
inheritance, explicit configured selection, actual persisted keyword-search results
before answer generation, deleted selections, exhausted routing without model or
assistant execution, and the removed diagnostics probe. The Chromium widget journey
proves explicit NONE overrides a configured global, captures the unanswered input,
and clearing the scoped rule resumes inherited real tool execution and durable
history. No new production endpoint or database reset is used. There is no separate
stored built-in ID in this schema, so no synthetic conversion fixture is created.

### BO tool activity continuity (isolated, no reset)

After building assets and installing the Playwright engines from `test/e2e`:

```sh
mix assets.build
mix test test/zaq_web/tool_activity_browser_test.exs --include real_browser --timeout 180000
node --test test/e2e/support/tool-step-timer.test.cjs test/e2e/support/layout-state.test.cjs test/e2e/support/storybook-iframes.test.cjs
```

The browser journey reuses the sandboxed ephemeral Endpoint and private process
checkpoints in `Zaq.TestSupport.HistoryBrowser`. Chromium, Firefox and WebKit run
at 1280px and 390px against real BO authentication, configured-agent execution,
native tool events, finalization, delivery and authorized conversation refresh.
Only the external OpenAI endpoint is replaced; a response barrier makes terminal
tool activity observable before the final answer without timing sleeps. Repeated
arithmetic tools include one invalid-input failure. The journey compares live,
final and persisted IDs, ordering, outcomes and durations, then checks partial
unknown evidence, unusable legacy traces, forbidden history and revoked ownership.

Mobile checks exercise the stacked conversation list and header controls, and
catch sidebar collapse loss during LiveView patches. Screenshots are written to
`Path.join(System.tmp_dir!(), "opencode")` as `tool-activity-<engine>-<width>.png`.
Set `TOOL_ACTIVITY_SCREENSHOTS` to retain these in a chosen artifact directory.
The Node commands are clock-controlled hook/layout unit tests, not browser journeys.

### Nested Action traces (isolated, no reset)

After the UX approval recorded in `zaq-1dq.13`, run:

```sh
mix test test/zaq_web/nested_action_traces_browser_test.exs --include real_browser --include paradedb --timeout 180000
```

This reuses `HistoryBrowser`'s ephemeral Endpoint and SQL Sandbox without E2E
endpoints or a database reset. Chromium, Firefox and WebKit execute a real native
configured-agent keyword search, expand nested evidence and reload it as an admin.
Downgrading that user's role proves fresh authorization returns public root-only
history, and a tampered conversation ID cannot expose another owner's history.

A real workflow DAG runs composed test Actions through `StepRunner` and
`ActionContract`. The existing local HTTP fixture gates an external-I/O sibling
while the browser inspects a successful child/grandchild, then checks live
completion or actual UI cancellation and reload. Capability sentinels in child
arguments/results must remain redacted; an unfinished cancelled sibling must be
unknown rather than successful. The active step is selected automatically on
mount; terminal steps are selected explicitly after reload. Provider HTTP and
the gated external dependency are local fixtures, not mocked trace collectors.

After renewed UX approval for `zaq-1dq.18`, the same journey also executes real
configured `RunAgent` workflow nodes: successful nested work, provider rate-limit
failure after nested work, and provider failure before any tool starts. Failed
steps keep their failure reason and expandable agent evidence on reload; known
child outcomes stay successful, and pre-tool failures invent no child spans.
These runs use owned tasks that finish before sandbox teardown. The original
chat/direct-Action assertions, waits, timeouts, and zero retries are unchanged.

### People authentication journey (isolated, no reset)

After `mix assets.build` and installing `test/e2e` Playwright dependencies plus
Chromium, Firefox and WebKit (`npm exec --prefix test/e2e -- playwright install chromium firefox webkit`):

```sh
mix test test/zaq_web/people_browser_test.exs --include real_browser --timeout 180000
```

This test starts an ephemeral Bandit HTTP server against the existing Phoenix
Endpoint inside SQL Sandbox. The real browser uses regular CSRF forms and
LiveView connections. Only the notification transport is mocked; delivered codes
reach the test browser over its private process stdin, with no test-only public
endpoint. No database reset, E2E bootstrap, external delivery, or Agent/LLM call
is used. The fixture rolls back on completion.

### Gateway permissions in the People matrix

Run the Gateway permissions case separately from the native-only People spec.
Use the normal Playwright assets and database bootstrap with an isolated
`MIX_TEST_PARTITION`. Build the managed Rust provider fixture described in
[Extension Action tests](services/extension-actions.md#verification-and-http-scope).

Start the fixture in a fresh private directory with
`GATEWAY_PROVIDER_FIXTURE_ROOT` pointing there and
`GATEWAY_PROVIDER_FIXTURE_PERMISSIONS=1`; run its test executable with
`--ignored --exact managed_provider_fixture --nocapture`. Set
`ZAQ_EXTENSION_SHARED_ROOT` to the same directory for Playwright's Phoenix
server. Export the disposable fixture's PID and output log path as
`E2E_GATEWAY_PERMISSION_FIXTURE_PID` and `E2E_GATEWAY_PERMISSION_FIXTURE_LOG`.
The case signals only that fixture to exercise withdrawal, restoration and
authoritative catalog changes.

On a fresh, isolated permissions database, `E2E_PRESERVE_STATE=1` skips the
unrelated ingestion reset. The browser case creates its own team and restores
the fixture's original permission catalog before it completes.

```sh
cd test/e2e
npx playwright test specs/people.spec.js --grep '@gateway-permissions' \
  --project=journeys-chromium --project=journeys-firefox --project=journeys-webkit
```

Stop the fixture after the run. The scenario covers browser management of
Gateway grants; the paired provider tests cover whether those grants authorize
an Action invocation.

Each of the three engines runs the entire journey at 390px and 1280px. Fixtures
use separate Person identities per engine/viewport and sandbox-scoped send limits.
The journey covers mobile/desktop presentation, email request, incorrect-code
recovery, timestamp countdown/expiry, resend, code formatting, profile entry,
HttpOnly/Lax browser-session cookies, logout and protected-route denial. BO-first
and People-first login, People logout preserving BO, and BO logout preserving
People run in every engine. The supporting browser runner is
`test/e2e/support/people-auth-browser.cjs`, using the shared BO connection/settling
helpers. Countdown testing controls browser wall time without advancing socket
heartbeat timers. A private stdout/stdin checkpoint asks the sandbox owner to age
only the issued challenge's `inserted_at` by 60 seconds before the real resend POST;
its server expiry stays valid. After issuance, browser time aligns to the new
signed deadline. No minute-long sleeps or production clock hooks are used. The
journey also checks row widths, reload persistence and submission/timer races.
This uses Playwright, not the agent-browser CLI from the separate test above.

The same journey checks an access-only profile, enables the fourth **Edit profile**
matrix row through BO and verifies persistence, saves full name and channel priority,
reloads the sorted channels, then revokes edit in a second BO tab while the profile
is mounted. The next save is denied and becomes read-only. Each engine captures
`test/e2e/test-results/people-profile-<engine>-<width>.png`; viewport overflow is
checked at both widths. Name and channel forms save separately. No database reset
or production test hook is used.

The enhanced profile uses inline Edit name / Save name and Change order / Save
order controls. The journey preserves the original save/reload/revocation intent
against those selectors and checks header account-menu logout. Its consolidated
People history segment (`people-history-journey.cjs`) enables history/sharing via
the real BO matrix, navigates from Settings, verifies 25-row pagination and channel
filtering across active/archived ownership, preserves filters through Back,
saves positive/negative feedback, displays attachment metadata, expands full trace
JSON, downloads an owned trace artifact, and previews an authorized citation.
It creates and revokes a public share in a separate anonymous browser context,
proves that recipient cannot access protected People history/artifacts, and
rechecks live permission revocation.
All three browser engines run at 390px and 1280px, asserting viewport containment;
mobile tables scroll within their wrapper. The same no-reset sandbox command
above runs the entire journey. Do not run separate Mix test processes concurrently
against this database: their global-grant transactions can block one another.

### Device credential sign-in (isolated, no reset)

```sh
mix test test/zaq_web/device_credentials_browser_test.exs --include real_browser --timeout 240000
```

This sandboxed Playwright journey exercises both BO AI and People credential
modals in Chromium, Firefox and WebKit at 390px and 1280px. It covers the safe
new-tab verification link, pending code, reload observation, cancellation, expiry,
worker interruption, explicit restart and successful canonical grant persistence.
The provider HTTP collaborator is `test/support/device_browser_http.ex`; the
external provider tab is intercepted locally. No provider network requests,
database reset or production test hook is used. Private stdin/stdout checkpoints
control the sandbox's attempt deadline, worker lifetime and provider approval.
Screenshots are saved under `test/e2e/test-results/device-*.png`.

### Distributed confidentiality and cookie/logging regression tests

```sh
MIX_ENV=test mix deps.compile phoenix_live_view --force
mix test test/zaq/confidential_event_peer_test.exs test/zaq_web/production_session_options_test.exs test/zaq_web/controllers/person_session_controller_test.exs
```

The peer test requires Erlang `epmd`/`:peer` and the normal isolated test database.
It uses two actual BEAM nodes, real NodeRouter RPC verification/revocation and
PubSub subscribers on both peers. Public controls from each side prove observer
delivery; confidential envelopes remain absent. Authentication credentials stay
inside the peers; only boolean summaries return. Remote database writes roll back
when the peer-owned SQL Sandbox exits. No test database reset is performed.

The production-options test evaluates the endpoint's real session options against
`Config.Reader` production settings without changing application environment.
HTTP/LiveView log tests capture actual pipeline debug output, including a visible
control parameter, and reject submitted OTP/bearer leakage. They do not prohibit
the accepted V1 notification-body persistence.

For the broader People/BO authentication, event routing and notification coverage
gate (including all browser engines and the real peer tests):

```sh
MIX_ENV=test mix coveralls.json \
  test/zaq/accounts test/zaq/accounts_test.exs \
  test/zaq/{node_router,event,event_hop,confidential_event,confidential_event_peer}_test.exs \
  test/zaq/events test/zaq/people/auth_rate_limiter{,_peer}_test.exs \
  test/zaq/channels/people_auth{,_rate_limiter}_test.exs \
  test/zaq/engine/{api,people_auth_gateway,people_access_config_api}_test.exs \
  test/zaq/engine/notifications \
  test/zaq_web/controllers/{bo_session,person_session}_controller_test.exs \
  test/zaq_web/plugs test/zaq_web/live/bo/{auth_hook,login_live}_test.exs \
  test/zaq_web/{router,production_session_options,people_browser}_test.exs \
  --include real_browser --timeout 180000
```

### Prerequisites

1. **PostgreSQL** reachable at `localhost:5432` (same as CI and `docker compose` in this repo). With `E2E=1`, the app re-applies DB settings **after** `config/test.secret.exs`, so a worktree-specific repo port in that file does not apply to the E2E server. Override only when intentional: `E2E_DB_HOST`, `E2E_DB_PORT`, `E2E_DB_USER`, `E2E_DB_PASSWORD`.

2. Build assets (first time or after asset changes):
   ```bash
   mix assets.setup && mix assets.build
   ```

3. Install Playwright dependencies (first time):
   ```bash
   cd test/e2e && npm install
   ```

### Run all tests

```bash
cd test/e2e
npx playwright test
```

### Run a single spec (standard)

```bash
cd test/e2e
npx playwright test specs/agents.spec.js
```

### Debug a failing spec

Use `--reporter=line` for compact, readable failure output:

```bash
cd test/e2e
npx playwright test specs/agents.spec.js --reporter=line
```

### Watch with headed browser (slow motion)

```bash
cd test/e2e
SLOW=1 npx playwright test specs/agents.spec.js --reporter=line
```

Set `SLOW=500` (ms) to control the slow-mo delay.

### Run a single test by title

```bash
cd test/e2e
npx playwright test specs/agents.spec.js --reporter=line -g "add tools and MCP endpoint"
```

### CI mode

In CI, the server is always started fresh (`reuseExistingServer: false`). Locally, Playwright reuses an already-running server on port 4002.

---

## How the Server Boots

`playwright.config.js` starts the Phoenix server automatically:

```js
webServer: {
  command: "sh -c 'cd ../.. && PORT=4002 MIX_ENV=test E2E=1 MIX_BUILD_PATH=_build/test-e2e mix phx.server'",
  url: "http://localhost:4002/bo/login",
  reuseExistingServer: !process.env.CI,
}
```

The `E2E=1` flag enables the `/e2e/*` API routes used for DB seeding. Without it, those endpoints return 404 and tests fail.

---

## Test Philosophy: Seed via API, Not via UI

**Each spec tests one page.** It must not navigate to other pages to set up prerequisites.

### Wrong — navigating to System Config to create a credential before testing the Agent page

```js
// DON'T DO THIS
await page.goto("/bo/system-config")
await page.click('[phx-value-tab="ai_credentials"]')
await page.click('[phx-click="new_ai_credential"]')
// ... fill form, save ...
await page.goto("/bo/agents")
// now finally test the agent page
```

This is slow, fragile, and tests the wrong thing. If System Config is broken, the Agent spec fails for unrelated reasons.

### Right — seed the DB directly via the E2E API, then go straight to the page under test

```js
// DO THIS
await loginToBackOffice(page)
const credential = await createE2EAiCredential(page, {
  name: `E2E Cred ${Date.now()}`,
  provider: "OpenRouter",
  endpoint: "https://openrouter.ai/api/v1",
  api_key: `e2e-key-${Date.now()}`,
  description: "Seeded for agents spec",
})
// Now test the Agent page directly
```

The `/e2e/*` endpoints insert records directly into the test DB via Ecto — no page navigation, no form fills, no flakiness from unrelated UI.

### Benefits

- **Speed** — seeding via API takes milliseconds vs. seconds of UI interaction
- **Isolation** — a bug in System Config UI does not break the Agent spec
- **Clarity** — each spec tests exactly one page's behaviour
- **Stability** — fewer moving parts = fewer race conditions

---

## DB Seeding API

These functions are in `test/e2e/support/bo.js` and hit the `/e2e/*` endpoints:

| Function | What it does |
|---|---|
| `resetE2EState(request)` | Truncates test tables and resets to baseline. Call in `beforeAll`. |
| `setE2ESystemConfig(request, key, value)` | Sets a system config key directly in DB. |
| `createE2EAiCredential(page, attrs)` | Inserts an AI provider credential through the authenticated BO session. Returns `{ id, name, provider }`. |
| `createE2EConversation(request, attrs)` | Inserts a conversation for the E2E admin user. Body: required `channel_type`; optional `title`, `channel_user_id`, `status` (`active` / `archived`), `user_id`. Returns `{ ok, id, title, channel_type, status }`. |
| `createE2EMcpEndpoint(request, attrs)` | Inserts an MCP endpoint record. Returns the created record. |

`loginToBackOffice` uses the authenticated browser state created in global setup.
`createE2EAiCredential` must receive a logged-in page; it reads the CSRF token from
that page and posts with `page.request` so the token and BO session cookie stay in
the same browser context. See [Logging In](#logging-in).

### Pattern: reset in `beforeAll`, log in, then seed once

```js
const { createE2EAiCredential, resetE2EState, loginToBackOffice } = require("../support/bo")

test.describe("Agent page", () => {
  let credential

  test.beforeAll(async ({ playwright }) => {
    const request = await playwright.request.newContext()
    await resetE2EState(request)                    // clean slate
    await request.dispose()
  })

  test.beforeEach(async ({ page }) => {
    await loginToBackOffice(page)

    credential ||= await createE2EAiCredential(page, {
      name: "E2E Credential",
      provider: "OpenRouter",
      endpoint: "https://openrouter.ai/api/v1",
      api_key: "e2e-key",
      description: "Seeded",
    })
  })

  test("creates an agent", async ({ page }) => {
    // test the agent page directly
  })
})
```

---

## Logging In

Global setup signs in once through the regular BO login form, saves the resulting
Phoenix session cookie to Playwright storage state at
`test/e2e/.auth/bo-admin.json`. Journey projects load that state for every page,
so `loginToBackOffice(page)` normally just navigates to the target BO route.
Authenticated E2E setup requests should use `page.request` after `loginToBackOffice`
so they reuse that page's current session cookie and CSRF token without repeating
the login flow.

```js
await loginToBackOffice(page)                              // cached regular-login session
await loginToBackOffice(page, { returnTo: "/bo/people" })  // land straight on the page
```

If a destructive flow invalidates the cached session, `loginToBackOffice` falls
back to the regular login form for the default E2E admin and refreshes the saved
storage state.

The real login form is used when you pass a `password` — **passing one means you
want it verified** — or set `realLogin: true` explicitly:

```js
// onboarding.spec.js — the login journey IS the subject here
await loginToBackOffice(page, { username: user.username, password: user.password })
```

Do not remove the explicit form path from those specs: password verification and
the `must_change_password` redirect are part of what they cover.

---

## Shared Helpers: `support/bo.js`

**Any function used across more than one spec must live in `test/e2e/support/bo.js`.**

Do not define helpers inline inside a spec file if they could be reused. Move them to `bo.js` and export them.

### Adding a new helper

1. Write the function in `bo.js`
2. Add it to the `module.exports` block at the bottom of `bo.js`
3. Import it in the spec: `const { myHelper } = require("../support/bo")`

### Current exports

Use `expectFlashDuringAction(page, text, action)` for positive success-notification
assertions. It observes rendered flashes in the browser before the action and
retains their appearance after auto-dismissal, including across navigation. Stale
notifications are excluded by recording their existing DOM identity/text before observation starts. Keep durable reload/state
assertions; use the clock-controlled test for auto-dismissal itself. Negative
validation and security assertions are not replaced by this helper.

```js
module.exports = {
  loginToBackOffice,
  gotoBackOfficeLive,
  waitForLiveViewConnected,
  waitForLiveViewSettled,
  waitForServerRoundTrip,
  dismissFlash,
  expectFlashDuringAction,
  pickSearchableSelect,
  pickFirstSearchableSelectOption,
  createAiCredential,       // UI-based (legacy) — prefer createE2EAiCredential
  resetE2EState,            // POST /e2e/reset
  setE2ESystemConfig,       // POST /e2e/system-config
  createE2EAiCredential,    // POST /e2e/ai-credential
  createE2EConversation,    // POST /e2e/conversations
  createE2EMcpEndpoint,     // POST /e2e/mcp-endpoint
}
```

> `createAiCredential` (no `E2E` prefix) drives the UI form on System Config — it exists for legacy reasons. Prefer `createE2EAiCredential` (API-based) in all new tests.

---

## What Each Spec Tests

| Spec file | Page under test |
|---|---|
| `agents.spec.js` | `/bo/agents` — Agent creation, credential selection, model picker, tools, MCP endpoints |
| `ingestion.spec.js` | `/bo/ingestion` — File ingestion pipeline |
| `multilingual_ingestion.spec.js` | `/bo/ingestion` — details modal, extracted Markdown and partial/recovered language-neutral progress display. The E2E-only `/e2e/ingestion/multilingual_summary` fixture updates the fake processor's persisted summary; real detection, indexing and retry behavior are verified by `test/zaq/ingestion/multilingual_real_ingestion_test.exs`, not by this browser fixture. |
| `people.spec.js` | `/bo/people` — User/team management |
| `system_config.spec.js` | `/bo/system-config` — AI credentials, MCP config, system settings |
| `knowledge_ops_lead.spec.js` | Knowledge operations lead flow |
| `history.spec.js` | `/bo/history` — tabs, filters, bulk selection, conversation table |
| `version_badge.spec.js` | Version badge display |

---

## Flakiness Rules

- **Retries are set to 0.** Do not bump retries to hide a flaky test — fix the race.
- Use `waitForLiveViewSettled(page)` after any Phoenix LiveView event.
- Use `waitForServerRoundTrip(page)` when you need to confirm a phx event was processed.
- Never use hard `page.waitForTimeout(ms)` — use explicit element assertions instead.
- Traces, screenshots, and videos are captured on failure (`retain-on-failure`).

---

## Viewing Failure Artifacts

After a failure, Playwright saves traces in `test/e2e/test-results/`. Open with:

```bash
cd test/e2e
npx playwright show-trace test-results/<test-name>/trace.zip
```
