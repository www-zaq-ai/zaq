# Onboarding (User Portal)

This document describes first-run admin onboarding, connecting an existing
Portal account, and the dashboard portal-activation retry. These paths share the same orchestrator,
`Zaq.UserPortal.Onboarding`, and the same external dependency: the **ZAQ User
Portal** API (provisions a LiteLLM API key for the "ZAQ Router" provider).

## Overview

Onboarding turns a freshly installed ZAQ instance into a usable one by:

1. Forcing the bootstrap admin to set an email + password on first login.
2. Asking for **consent** to provision a ZAQ Portal account (email + machine
   signals are sent to the portal).
3. On acceptance, **provisioning** the "ZAQ Router" credential with the LiteLLM
   API key returned by the portal, creating a configured assistant, and wiring
   first-run embedding / image-to-text configs.

If consent is declined or the portal is unreachable, the instance is still
fully usable — a keyless "ZAQ Router" credential is scaffolded so the provider
is listed, and the user can retry later from the dashboard banner.

## Modules

| Module | Responsibility |
| ------ | -------------- |
| `Zaq.UserPortal.Onboarding` | Boundary orchestrator: registration write, consent persistence, provisioning sequencing. |
| `Zaq.UserPortal.Provisioner` | Owns portal bootstrap defaults: the "ZAQ Router" credential, configured assistant and initial routing, plus embedding/image model configs. Dispatches credential/routing mutations to Engine and configured-agent operations to Agent. |
| `Zaq.UserPortal.Client` | HTTP client for the portal API (`POST /onboarding`, `PATCH /account/email`, `GET /onboarding/:slug`). |
| `Zaq.UserPortal.ClientBehaviour` | Behaviour resolved via `Application.get_env(:zaq, :user_portal_client, …)`; tests substitute a `Mox` mock. |
| `Zaq.UserPortal.AccountSync` | Best-effort sync of email changes to the portal for `accepted` users only. |
| `Zaq.Accounts` | `complete_registration/2` (email + password write) and `bootstrap_admin_pending_onboarding/0` (detects the pending first-run admin). |
| `Zaq.System.MachineSignals` | Collects non-PII machine signals (machine-id, OS, hardware specs) sent to the portal for account de-duplication. |

UI:

| Module | Responsibility |
| ------ | -------------- |
| `ZaqWeb.Live.BO.System.ChangePasswordLive` | First-run bootstrap onboarding: password change → consent modal → provisioning. |
| `ZaqWeb.Live.BO.PortalConsentLive` | Dashboard retry: live_component mounted in the BO header (`bo_layout.ex`) showing the activation banner/modal for users who declined at bootstrap. |
| `ZaqWeb.Components.PortalConsentModal` | Pure presentational consent modal (email capture, accept/decline). Performs no portal calls. |

## Bootstrap Onboarding Flow (first run)

Entry point: an admin whose account is still in the pending state.

1. **Login** (`LoginLive` / `BOSessionController.bootstrap_login`) detects
   `Accounts.bootstrap_admin_pending_onboarding/0` and routes to
   `/bo/change-password`.
2. **`ChangePasswordLive`** collects email + new password. On submit it fetches
   portal metadata (`fetch_onboarding("free")`):
   - **Plan active & reachable** → show the consent modal.
   - **Unavailable** → skip the modal and onboard with consent `:unavailable`.
3. **Accept** (`accept_portal_consent`) → `complete_bootstrap_onboarding(user,
   attrs, :accepted)`. **Registration is committed first** (`ZAQ-first`), then
   the portal is provisioned — a portal failure never blocks account creation:
   - **Provisioning succeeds** → consent `"accepted"`, credential + configured
     assistant + model configs wired, post-accept modal shown.
   - **Provisioning fails** (unreachable or 5xx) → the account stays registered,
     consent is recorded `"declined"`, the keyless "ZAQ Router" credential is
     scaffolded, and the user is routed to `/bo/dashboard` with an info flash so
     they can retry from the dashboard banner.
   - **Email already on the portal (`409`)** → re-provisioning cannot help, so
     consent is recorded **`"portal_registered"`** (a distinct state that keeps
     the activation banner hidden), the keyless "ZAQ Router" credential is
     scaffolded, and the flash tells the user to fetch their existing key and set
     it on the ZAQ Router credential.
4. **Decline** (`decline_portal_consent`) → consent `:declined`.
5. **`complete_bootstrap_onboarding/3`** writes registration via
   `Accounts.complete_registration/2`, then `apply_consent/2` provisions and
   persists the recorded consent. For declined/unavailable — and for an
   `:accepted` provisioning failure — it scaffolds the keyless "ZAQ Router"
   credential so the provider is listed for the dashboard retry.

### Post-accept

On a successful `:accepted` provisioning, a "you're all set" modal is shown;
`close_post_accept_modal` navigates to `/bo/ingestion`. Declined, unavailable,
and `:accepted`-with-failed-provisioning onboarding redirect to `/bo/dashboard`.

## Connect an existing Portal account

On an unregistered instance, `/bo/connect?portal_token=…` opens the administrator
password setup form. ZAQ removes the token from the URL before showing the form.
The form shows the username to use for later sign-ins and updates the password
checklist as the administrator types. ZAQ validates the password and its
confirmation before calling the Portal. An existing administrator cannot be
replaced using this route.

The first `POST /connect` sends `Authorization: Bearer <portal_token>`. Its JSON
body contains `machine_signals` and `network`. If Engine reports a healthy
Gateway, ZAQ also sends `request_bind_token: true`. This pre-registration check
reads only health for the pending bootstrap super admin.
The Portal returns `user.email`, `user.litellm_api_key`, `confirmation_token`,
`installation_url` and `deploy_on_own_cluster`. It returns `bind_token` only
when requested. ZAQ does not send passwords, email, plan or a Gateway fingerprint
in this request. If the exchange fails, the form shows an error without completing
registration.

ZAQ completes the seeded administrator, queues a job with only the installation
URL and cluster flag, and records consent in one transaction. It runs the same
synchronous credential, assistant, routing and model setup using the returned key
before committing registration. If ZAQ cannot queue the job, registration remains
pending and no confirmation is sent. Return to Portal to request a new connection
link and try again.

After the transaction commits, ZAQ sends a second `POST /connect` containing only
`{"confirmation_token":"…"}` in the JSON body and no bearer header. Portal
acknowledges queued setup, not job completion, with `200 {"status":"connected"}`.
Any other response leaves the connection unconfirmed without blocking local setup.
ZAQ does not persist the confirmation token.

After successful confirmation, ZAQ uses the registered admin's permissions to
recheck Gateway health and read its enrollment status. If eligible for a new
attempt, ZAQ prepares the identity as needed and checks that Engine's configured
HTTPS Portal origin matches the issuing Portal. ZAQ then sends the fingerprint
to `POST /bind` with the one-use bind bearer (valid for 15 minutes from exchange).
It hands the returned Gateway setup ID and enrollment token to Gateway and waits
only for acknowledgement that Gateway saved the attempt. Gateway completes binding
independently. Neither token is persisted by ZAQ onboarding or included in the
installation job.

Binding or handoff errors leave Portal connected. If a handoff result is uncertain,
use **Check status** in **System Configuration → Gateway enrollment** before
retrying. A lost `/bind` response requires Portal enrollment recovery. Connect
does not replace existing Gateway attempts.

The job sets Global URL and, for own-cluster installations, enables Disk with
`Documents` as the default volume at relative path `.`. It creates `.web_browser`
and `.SKILLS` under that volume and saves them as the screenshot and skill resource
destinations. This requires a writable Storage base path. Job retries do not
contact the Portal or repeat synchronous provisioning. The authenticated setup
page reports failures and redirects to Ingestion when the job completes.

## Dashboard Retry Flow (`activate_portal/2`)

Mounted via `PortalConsentLive` in the BO header for users who didn't accept at
bootstrap. Metadata + reachability are fetched **once** on component mount.

- `accept_portal_consent` → `Onboarding.activate_portal(user, entered_email)`.
- `activate_portal/2` validates the email up front, provisions, and persists the
  email + `"accepted"` consent **only after provisioning succeeds** — a failed
  attempt does not change email or consent. Successfully provisioned resources
  remain available for an idempotent retry if a later step fails.
- `entered_email` is used when the user has no email on file, or when they supply
  a non-blank override (the 409 email-correction flow).
- Errors are mapped to UI modes: `:allow_override` (email conflict) or
  `:none` (generic).

## Consent States

Persisted on `users.portal_consent`:

| Value | Meaning |
| ----- | ------- |
| `"accepted"` | Provisioned successfully; eligible for `AccountSync` email sync. |
| `"declined"` | User declined, **or** portal was unreachable (`:unavailable`). Dashboard retry banner remains available. Keyless "ZAQ Router" credential scaffolded. |
| `"portal_registered"` | Email already exists on the portal (`409`). Banner **hidden** (re-provisioning can't help); user must paste their existing key into the ZAQ Router credential. Changing email later re-shows the banner (via `refresh_portal_banner_after_email_change/1`) unless the router already has a key. |

## Provisioning Details (`Provisioner`)

- `provision_for_user/1` — resumes a recorded claim for the same validated email,
  otherwise calls `client().onboard_user(email)`. A successful claim persists the
  key and `metadata["user_portal_claim"] = %{"version" => 1, "email" => email}`
  together through the existing confidential Engine credential operation. The key
  remains in canonical Connect-backed authentication, never in the marker.
  Bootstrap then creates the active, conversation-enabled configured
  agent `ZAQ Assistant`, using the router's default chat model and these tool keys:
  `answering.search_knowledge_base`, `answering.get_knowledge_base_chunks`.
  Its job defines its purpose only; search, chunk navigation and citation instructions
  remain in the tools. Retries reuse the named agent without overwriting user edits.
  A global routing rule selects it using Engine's atomic insert-if-absent command;
  existing and concurrently inserted agent assignments or explicit `None` rules
  are preserved. Saving explicit Global **None** persists a terminal rule;
  **Unconfigured** clears that root selection, allowing initial bootstrap.
  Clearing a scoped override still means inheritance. Agent/routing failures are
  returned to onboarding, rather than reporting success for a partial setup.
  First-run model wiring remains best-effort and preserves existing configuration.
  All defaults use the same ZAQ Router credential:
  - Configured assistant: `openai/gpt-oss-120b`.
  - Embedding: `baai/bge-m3`, 1024 dimensions.
  - Image-to-text: `deepseek/deepseek-v4.1-flash`.
  - Knowledge-query translation: `openai/gpt-oss-20b`.
  - Global Small model (conversation titles): `openai/gpt-oss-20b`.
  - Re-ranking: `Qwen/Qwen3-Reranker-0.6B`.
  - Global decision selection: `typesafe/jev-1.14`, used by the shared decision Action.
  Translation, Small model, re-ranking and decision defaults initialize only
  settings that have never been saved. Retries preserve customized, partial and
  explicitly cleared selections; clearing re-ranking disables that optional step.
  Failed model saves are logged and can be retried without undoing credential/agent
  provisioning.
  Sampling-only settings also count as saved selections. Existing installations
  with absent selections receive these defaults on successful provisioning retry,
  not on application startup.
  Existing embeddings and vector dimensions are not migrated or regenerated.
  No legacy `LLMConfig` is read or written.
- Recorded matching claims survive local failures and successful bootstrap, so a
  failed final user/consent write is also retryable without contacting the portal.
  Unavailable canonical authentication returns `:portal_claim_credential_unavailable`
  locally. Missing/malformed provenance or a different email uses the normal remote
  claim/conflict path; a credential name or existing key alone does not prove a claim.
  Unrelated credential metadata and agent customizations remain intact.
- Existing unmarked credentials cannot be safely attributed to an email, and a
  historical absent routing row cannot prove a previous None choice; neither is
  guessed or backfilled. Remote success followed by failure before any local
  persistence still needs portal-side recovery; local retry provenance does not
  provide distributed exactly-once claims.
- `ensure_offline_credential/0` — creates the "ZAQ Router" credential with **no**
  API key using explicit no-auth configuration (does not create an agent/routing,
  wire model configs, or overwrite an existing credential). A later successful claim updates the same
  credential by name, switches its associated Connect credential to API-key auth and
  fills the canonical org grant.

## Portal HTTP API (`Client`)

| Call | Endpoint | Payload / Notes |
| ---- | -------- | --------------- |
| `onboard_user/1` | `POST {base}/onboarding` | `{email, machine_signals, plan: "free", network}`. Returns `{:ok, %{litellm_api_key}}` or `{:error, {status, body}}`. |
| `update_email/2` | `PATCH {base}/account/email` | Bearer = LiteLLM API key. Maps 400/401/403/409/422 to atom error codes. |
| `fetch_onboarding/1` | `GET {base}/onboarding/:slug` | Any failure (refused/timeout/non-200/5xx) returns `:unavailable`. |

- Base URL: `Application.fetch_env!(:zaq, :user_portal_base_url)`.
- Client resolution: `Application.get_env(:zaq, :user_portal_client, Zaq.UserPortal.Client)`.
- In e2e, `ZaqWeb.E2EController` provides a loopback portal stub (`/e2e/portal/*`)
  pointed at by `user_portal_base_url` in `config/test.exs`.

## Account Sync

`AccountSync.sync_email/1` pushes email changes to the portal **only** for
`portal_consent: "accepted"` users. Failures are logged but never block the
local DB write — the portal is best-effort. The ZAQ Router key is resolved from its
associated canonical Connect org grant, not the retained legacy AI key field.

## Tests

- `test/zaq/user_portal/provisioner_test.exs` — provider/agent/tool bootstrap, routing,
  retries, preserved configuration, offline scaffolding and dispatch failures.
- `test/zaq/user_portal/onboarding_test.exs` — orchestrator unit tests.
- `test/zaq_web/live/bo/system/onboarding_scenarios_test.exs` — bootstrap flow scenarios.
- `test/zaq_web/live/bo/system/onboarding_scenarios_integration_test.exs` — integration scenarios.
- Portal calls are mocked via `Zaq.UserPortal.ClientMock` (`Mox`).
