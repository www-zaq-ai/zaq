# System Configuration

This document covers runtime requirements for Back Office system settings,
including AI model configuration and SMTP secret encryption.

## Global gRPC message limit

The Global tab exposes **gRPC maximum message size (MiB)**, defaulting to
**64 MiB (67,108,864 bytes)**. It accepts whole numbers from 1 to 4095 MiB;
the upper bound keeps the byte size within the Extension protocol's unsigned
32-bit field. `Zaq.System.GrpcConfig` owns the units, default and validation.
`Zaq.System` persists bytes as a numeric string under
`system.global.grpc_max_message_bytes`, using the existing `system_configs` table.
Only a missing row means default; malformed, null and non-whole-MiB stored values
return an explicit read error. Invalid saves leave the stored value unchanged.

BO reads and saves through Engine events, never by accessing the database directly.
Saving requires **restarting each Engine node**; it does not mutate running gRPC
limits or interrupt streams. At startup, before Engine services open connections,
`Zaq.Engine.GrpcSettings` applies the saved value to the VM-wide gRPC send/receive
limit. If startup cannot read a valid value, it logs a safe diagnostic and uses
the bounded 64 MiB default, rather than the library's much larger fallback.

Extension negotiation advertises the applied limit and selects the smaller peer
limit. It does not override destination policy or HTTP response limits. The limit
counts encoded protobuf bytes, including any Base64 expansion in future Action
results, and is separate from the transport read-ahead window. See
[Extension transport](engine.md#optional-extension-gateway-health) for stream details.

## Global Runtime Keys

- `system.global.base_url`

`system.global.base_url` is the canonical project base URL configured from
Back Office (`/bo/system-config`, Global tab). Features that need to compose
public callback/redirect URLs (OAuth2, webhooks, and future integrations)
should read this key.

Data-source provider watches use this value through `Zaq.Channels.WebhookUrl`
to build `/channels/webhook/data_source/:provider/:config_id` callback URLs.
Legacy provider-only callback URLs are accepted only for unambiguous active
connectors. When the key
is unset, BO disables external provider watch setup and watch-channel renewal
returns `{:error, :missing_global_base_url}` instead of creating a provider
channel with an invalid callback URL. ZAQ does not enforce HTTPS here; provider
connectors are responsible for returning provider-specific URL validation errors.

## Jido Studio Runtime

Jido Studio's monitoring runtime is off at boot (`auto_start_runtime: false` in
[`config/config.exs`](../../config/config.exs)). Users with the `admin` or
`super_admin` role can enable it from **System config → Telemetry** on the current
BO node. The adjacent **Open Studio** link appears when running and opens
`/bo/studio` in a new tab.

Enablement is not stored in `system_configs`; it lasts until that node restarts.
The switch is checked and disabled once running: restart ZAQ to turn it off.
Runtime shutdown remains deferred until Jido Studio supports complete cleanup.
This does not start or stop ZAQ's agent runtime. In multi-node deployments each
BO node has its own Studio runtime; the control reports the serving node's status.

[`ZaqWeb.StudioRuntime`](../../lib/zaq_web/studio_runtime.ex) delegates startup to
Studio's supervisor. HTTP and connected LiveView guards require administrator
access and a running local Studio runtime before mounting Studio pages, preventing
direct page access from lazily starting persistence while Studio is disabled.

## AI Model Configuration (LLM, Embedding, Image-to-Text)

AI model settings are configured in Back Office at `/bo/system-config` and
persisted in `system_configs`.

The **RAG** tab groups embeddings and chunking, image-to-text, Retrieval, re-ranking,
while Global owns the decision model selection. Retrieval sits below Image to text and
contains the Knowledge-query translation credential/model selection. Retrieval tuning
(maximum cosine distance and hybrid BM25/vector fusion weights) is under its collapsed
**Advanced settings** and saves independently of embedding or translation changes.
Embedding model/dimension locking, unlock acknowledgement and destructive-save
confirmation remain in place. The former embedding and image-to-text tab URLs
continue to open RAG.

Specialized selectors use saved AI provider credentials and filter their models
by catalog metadata: `capabilities.rerank` for re-ranking and `decisions` output
modality for decision models. Changing credentials clears the model selection;
incompatible catalog submissions are rejected by System persistence for both BO and Engine callers.
Custom endpoints without a catalog accept explicitly supplied model IDs; changing
credentials cannot implicitly carry a previous provider's model into a custom endpoint.
All AI model configuration forms share `DesignSystem.AIModelSelector`, including
manual model entry and catalog modalities. Missing modality metadata is displayed
as unknown, not inferred from the model name. These selections
are persisted as `rag.reranking.credential_id`, `rag.reranking.model`,
`global.decision_model.credential_id` and `global.decision_model.model`. The decision
pair is read and saved through `get_decision_model_config/0` and
`save_decision_model_config/1`; legacy RAG decision APIs delegate to that namespace.
Re-ranking is active in
`SearchKnowledgeBase` for every search mode: the selected model ranks the merged
authorized chunks before the global count/token limits. With both reranking
fields unconfigured, results are unchanged. A partial/broken selection,
unsupported model, authentication failure, provider error or timeout fails the
search rather than silently using unre-ranked results. Runtime authentication
uses the existing System/Connect boundary and provider adapters; ReqLLM owns
reranking inference and batching, without text-generation sampling options.
Catalog rerank execution contracts retain the configured provider identity even
when ReqLLM has no dedicated provider module. Endpoint paths come from the catalog;
ZAQ does not rewrite provider-specific paths. Reranking child traces reuse
`Zaq.Agent.ErrorMessage` diagnostic categories, retaining only fixed failure
stages/reasons and typed HTTP status codes, never raw provider errors,
response bodies or credential details. The outer search failure remains
`knowledge_reranking_failed`.
ZAQ Router declares the reranking `/rerank` and decision `/v1/systemone`
execution contracts in its catalog overlay. Both delegate to ReqLLM's shared
catalog gateway, preserving the configured gateway identity, endpoint,
credentials and model ID. ReqLLM owns URL joining and wire encoding/decoding;
ZAQ does not rewrite the model provider or implement endpoint routing.
No denied content is sent to the model.
Referenced AI credentials cannot be deleted until the selection is cleared.

The global decision model is used by `EvaluateDecisions` from workflows and
explicitly enabled agent tools. An unconfigured or unsupported model fails the
operation; it never falls back to a conversational model. The deployed gateway
must serve the declared decision route; catalog compatibility is not evidence of
endpoint availability.

`OperationModelConfig` validates all dedicated credential/model selections.
The global transcription pair uses `global.transcription.credential_id` and
`global.transcription.model`, exposed by `get_transcription_model_config/0` and
`save_transcription_model_config/1`. Catalog selections require explicit
`execution.transcription.supported: true`, even when modalities are absent.
Persistence, runtime and the selector share ProviderSpec's installed-adapter
compatibility check. Catalog-free custom/manual transcription models are rejected;
custom endpoints can still use supported catalog provider/model selections.
Transcription stores no generation sampling parameters, and referenced credentials
cannot be deleted until the pair is cleared.
System Config's **Global → Transcription model** panel reuses the shared AI model
selector. Changing credentials clears the selected model. Saves cross the
confidential Engine boundary with a current admin or super-admin BO actor.
Decision and reranking changesets accept only the pair; sampling parameters are
accepted and persisted only for generation selections. Provider availability in
the credential selector includes executable catalog contracts, not just native
ReqLLM provider registrations, so providers such as Albert remain selectable.

The decision migration copies the legacy `rag.decision.*` pair only when neither
global decision key exists. Empty and partial selections are preserved; any existing
global row takes precedence for the whole pair. Legacy rows remain inactive snapshots,
not live configuration or credential references. Downgrades preserve global edits;
rolling back to a release that reads legacy keys requires explicit reconciliation.

Existing saved reranking selections become active on deployment. Verify the
selected provider/model before rollout; clear the selection to disable reranking.
There is no fallback to the global LLM or another model when this selection fails.

Retrieval settings retain their existing `llm.max_cosine_distance`,
`llm.fusion_bm25_weight` and `llm.fusion_vector_weight` keys for runtime
compatibility. Retrieval-only saves do not require a configured chat credential
and do not overwrite chat settings.

### Dedicated text-generation models

`Zaq.System.get_operation_model_config/1` and `save_operation_model_config/2` own
the `:translation` and `:small` selections. Translation uses `rag.translation.*`;
Global settings' **Small model** uses `global.small_model.*` for conversation titles.
Each stores `credential_id`, `model`, `temperature` and `top_p`. Sampling belongs to
the operation, not the global LLM, and is not exposed as extra controls in this UI.
Text-output catalog models are eligible; catalog-free custom endpoints accept a
model ID. A catalog with no eligible text models displays an empty selector, not
manual entry. Pair saves are atomic; operation and specialized RAG selections are
read in a single database snapshot. Referenced credentials cannot be deleted.

The rollout snapshots configured legacy global pairs and sampling once, without
overwriting existing dedicated settings. Fresh installations remain unconfigured
until explicitly configured or [portal provisioning](onboarding.md#provisioning-details-provisioner)
initializes its router defaults for both operations. Portal retries preserve
customized, partial, sampling-only and explicitly cleared settings.
Subsequent global changes do not affect these operations. Unconfigured translation
reports failed target languages while preserving simple-language searches; title
generation returns its deterministic first-message fallback. Neither falls back to
the global model. Runtime authentication uses the existing confidential System/Engine
credential boundary and ProviderSpec adapters, including no-auth and OAuth handling.
ReqLLM's provider/model parameter profiles own sampling restrictions (such as dropping
unsupported parameters); these consumers do not add provider-specific branches.

The LLM tab is removed; old `?tab=llm` links redirect to RAG. Configured agents
own chat model selection and sampling. Retrieval uses `RetrievalConfig` through
`get_retrieval_config/0` and `save_retrieval_config/1`, without loading chat
credentials. Cosine distance and fusion weights retain their `llm.*` storage keys.
Search results use an explicit caller token budget, currently 20% of the invoking
agent's maximum context size, rather than `llm.max_context_window`.
The legacy LLM schema and read/save APIs are removed. Portal provisioning creates
a configured assistant instead of writing global LLM settings. Existing global
chat-model rows are left untouched but no longer consumed; a stale
`llm.credential_id` does not block provider deletion. Active model references
remain protected. Historical migrations retain legacy-key reads for upgrades;
do not drop the entire `llm.*` namespace because retrieval still uses it.
Engine no longer exposes the legacy global-LLM read/save UI events. The legacy LLM
diagnostics probe is removed, while embedding, image-to-text, Python and token
diagnostics remain. Configured agents persist their own sampling values;
new agents receive temperature `0.0` and top_p `0.9` without requiring user input.
Existing agents snapshot JSON overrides, or legacy global values when an override
key is absent. Each field accepts finite numeric values and numeric strings within
its range (`temperature`: 0–2 inclusive; `top_p`: greater than 0 through 1).
Malformed, null, non-finite and out-of-range values become the fixed defaults
`0.0`/`0.9`, independently; values are never clamped. Invalid explicit overrides
do not inherit global settings. Migrated JSON retains unrelated options. Dedicated
fields take precedence over duplicate Advanced options JSON keys at runtime.

- Retrieval config is read via `Zaq.System.get_retrieval_config/0`
- Embedding config is read via `Zaq.System.get_embedding_config/0`
- Image-to-text config is read via `Zaq.System.get_image_to_text_config/0`

### Retrieval Keys (retained storage namespace)

- `llm.max_cosine_distance`
- `llm.fusion_bm25_weight`
- `llm.fusion_vector_weight`

### Embedding Keys

- `embedding.credential_id`
- `embedding.model`
- `embedding.dimension`
- `embedding.chunk_min_tokens`
- `embedding.chunk_max_tokens`

### Image-to-Text Keys

- `image_to_text.credential_id`
- `image_to_text.model`

These keys are no longer configured through `LLM_*`, `EMBEDDING_*`, or
`IMAGE_TO_TEXT_*` environment variables.

Provider and endpoint fields are sourced from the `ai_provider_credentials` row
referenced by each `*.credential_id`. Runtime authentication is resolved from that
row's associated canonical Connect credential and org grant; the legacy AI `api_key`
column is not a runtime source.

### Connect-backed AI credentials

Portal provisioning records non-secret claim provenance in the AI credential's
`metadata["user_portal_claim"]` (version and validated email), atomically with the
credential/authentication write. `UserPortal.Provisioner` owns its interpretation
for local bootstrap retries; it is not an authentication mode or a secret store.
See [onboarding](onboarding.md#provisioning-details-provisioner).

Every AI provider credential has one unique `connect_credential_id`. System owns the
AI-specific provider/endpoint record and maps administrator authentication writes to
`Connect.save_credential_configuration/4`; Connect owns authentication configuration,
encryption, the canonical org grant and mutation notifications. Creation, update and
deletion compose in one database transaction. BO OAuth starts reuse the associated
credential through `OAuthAttempts.start_global_configuration/3`, so callback completion
also writes the canonical org slot rather than a legacy resource-bound grant.
New optional/disabled OAuth rows are marked as setup-pending and excluded from Person
self-service discovery until their canonical org grant is active. Failed, expired or
abandoned setup therefore cannot expose the temporary required-policy staging state.

OAuth credentials select an administrator-controlled behavior by stable
`metadata["auth_profile"]` ID. The Auth Credentials and AI Credentials forms list the
secret-free entries returned by the static Engine registry; Standard OAuth2 is the
default, while existing OpenAI Codex credentials retain `openai_chatgpt_codex`. The
selection belongs to the Connect credential, so global and Person grants use the same
redirect, PKCE, authorization-parameter and token-normalization behavior. Submitted
module names are never accepted or converted to atoms.

Administrators choose API key, OAuth2 or No authentication explicitly in either
credential form. The associated Connect credential's `auth_kind` is the sole
authentication-mode authority; AI metadata does not select or override it. Editing
the AI mode updates that same Connect credential. A no-auth credential has disabled
personal policy, configuration binding, no authentication secrets or org grant, and
resolves to empty authentication. New API-key credentials require a usable key;
leaving the key blank on edit retains the current key rather than selecting no-auth.
Outbound execution also requires a provider backend that accepts keyless requests;
the local OpenAI-compatible Ollama backend is covered by the executor integration
test, while the native OpenAI backend rejects requests with no API key.
Direct Auth Credential edits to linked AI entries must also respect provider/mode
compatibility (OpenAI Codex remains OAuth-only). Changes that conflict with active
personal grants fail without deleting those grants.

The rollout first adds the nullable association and no-auth constraints, then runs the
secret-free bounded preflight. Backfill proceeds only when every legacy row is an
already-associated row, readable/nonblank API key, exactly one legacy OAuth org grant,
or a legacy API-key-mode row with an absent/decrypted-blank key. This *migration-only*
compatibility rule does not apply to future credential writes. Explicit OAuth intent
without a usable grant, unreadable ciphertext and ambiguous grants remain blockers.
It creates disabled Connect definitions, copies API-key or OAuth material into canonical
org slots, associates each AI row, and finally makes the association non-null. Migrated
legacy OAuth source grants are deleted after their canonical slots are populated; down
restores resource-bound OAuth grants from canonical slots. The encrypted legacy AI key
is not a runtime source. A later forward
migration removes the obsolete AI `metadata["auth_kind"]` from previously associated
rows; its rollback reconstructs the marker from the canonical credential without
changing canonical authentication. The backfill down path refuses after personal
policy/grants exist and clears the legacy AI key while restoring the supported OAuth
resource-bound state.

## People Access

People access settings are managed at `/bo/system-config?tab=people_access` and
stored as numeric strings under `people_access.*`. `Zaq.System.PeopleAccessConfig`
owns typed defaults (including a seven-day session lifetime) and strict positive
integer validation. System exposes one grouped read and an atomic group save via
Engine events. Missing keys use defaults without writes; corrupt values return an
explicit error. Engine PeopleAuth and issuance reservations consume this group on
each operation. Channels failed-identification protection uses a local typed cache
refreshed through the existing Engine config action at startup and 30 seconds after
each completed fetch; requests never read DB or fetch config. Snapshots expire after
120 seconds from fetch start; any refresh error invalidates them immediately.
Save becomes visible on the next completed refresh, without resetting counters.
OTP/session expiry is fixed at issuance; current attempt and rate limits apply on
subsequent calls. The legacy independent cooldown key is ignored and preserved:
V1 uses Hammer's remaining fixed-window time instead.
explicit error. Engine PeopleAuth and issuance reservations consume this group on
each operation. Channels failed-identification protection uses a local typed cache
refreshed through the existing Engine config action at startup and 30 seconds after
each completed fetch; requests never read DB or fetch config. Snapshots expire after
120 seconds from fetch start; any refresh error invalidates them immediately.
Save becomes visible on the next completed refresh, without resetting counters.
OTP/session expiry is fixed at issuance; current attempt and rate limits apply on
subsequent calls. The legacy independent cooldown key is ignored and preserved:
V1 uses Hammer's remaining fixed-window time instead.
See [People access configuration](people-access.md#people-access-configuration-current)
for all eight fields, units, and read/write contracts, including the versioned OTP
HMAC key derived from the existing endpoint `secret_key_base`. Authentication tables
store only digests, never plaintext codes or bearer tokens.

Public PR4 authentication uses confidential Engine events and the existing
notification delivery path. V1 intentionally retains the OTP notification body
in the ordinary notification log; this is separate from digest-only auth rows.
Phoenix filters `password`, `secret`, `token` and `code` HTTP/event parameters.
The installed LiveView mount logger does **not** filter its session dump. Logger's
compile-time purge targets only `Phoenix.LiveView.Logger.lv_mount_start/4` to
exclude that dump on every page sharing the cookie, including BO. Other HTTP and
LiveView event diagnostics remain enabled. When reusing cached dependencies after
changing this configuration, rebuild LiveView before building the app:

```sh
MIX_ENV=prod mix deps.compile phoenix_live_view --force
```

Use the corresponding `MIX_ENV=test` rebuild before the log regression test.
The shared signed session cookie is HttpOnly/Lax and Secure in production. Its
browser-session lifetime is unchanged: no explicit Max-Age/Expires is set.
People session expiry remains database-authoritative.

## Outbound HTTP

Outbound HTTP for agents/workflows is controlled from `/bo/system-config?tab=outbound_http`.

- Global policy is persisted under `outbound_http.*` system config keys and read through `Zaq.System.get_outbound_http_policy/0`.
- The default posture is fail-closed: disabled, redirects off, safe methods only, and private/special-use networks blocked.
- Dynamic HTTP credential providers live in `http_credential_providers` and define auth kind, placement, parameter name, enabled state, and destination host patterns.
- In the Outbound HTTP tab, administrators can enter up to 32 custom
  Authorization scheme names, one per line. Names are HTTP tokens of at most
  64 ASCII characters. Case-insensitive duplicates and the built-in `Basic`
  and `Bearer` names are rejected. The default empty list disables custom schemes.
- A provider with `custom` authentication and `Authorization` placement selects
  one approved scheme. ZAQ matches the name case-insensitively and uses the
  spelling from the global list in the header. Each request checks current policy,
  provider status, and allowed hosts, so removing a name stops later dispatches.
- Auth Credentials store encrypted secret material in `connect_credentials`; HTTP credentials reference providers with `provider: "http:<provider_id>"`.
- Agents pass only `credential_id` to `http_request`; plaintext secrets are resolved and rendered by Engine, then consumed only by Channels for the immediate transport call.
- [Gateway HTTP management Actions](extension-actions.md#outbound-http-management)
  use this same storage and policy. Gateway-managed credential references require
  an authenticated Extension HTTP Action.

## MCP Endpoint Runtime Configuration

MCP endpoint changes from Back Office (`/bo/system-config`) are applied through
an event-first boundary:

- BO emits `NodeRouter.dispatch/1` action `:mcp_endpoint_updated` (destination `:agent`)
- `Zaq.Agent.Api` receives the action and delegates to `Zaq.Agent.RuntimeSync`
- `RuntimeSync` applies the required runtime updates for impacted configured agents

This prevents BO LiveViews from calling runtime modules directly and keeps
single-node/multi-node behavior consistent.

## Agent Skills Resource Storage

Agent Skill resource defaults are configured from Back Office at `/bo/system-config`, Skills tab,
and persisted in `system_configs`.

- `system.agent_skills.resources.provider`
- `system.agent_skills.resources.config_id`
- `system.agent_skills.resources.scope_id`
- `system.agent_skills.resources.folder_id`
- `system.agent_skills.resources.folder_path`

These keys define where new skill resource uploads are written. The first successful upload pins
the effective provider/config/scope/folder and `resource_root` onto the skill row. Changing global
defaults later does not move existing resources or change already-pinned skills.

Uploads land in a flat `{skill-name}/` folder under the configured folder path. The UI-selected
resource classification (`reference`, `asset`, or `script`) is stored in `agent_skill_resources`
with the canonical data-source document id; it is not encoded as a path suffix.

Reads and writes go through `NodeRouter.dispatch/1` data-source actions. Runtime resource listing
uses the DB rows only. Content reads first call `get_document` to mint a fresh
`materialization_handle`, then immediately call `download_document`; handles are never persisted.

## Web Browsing Configuration

System owns the grouped `system.web_browsing.*` settings: `allowed_domains` and
`screenshots.{provider,config_id,scope_id,folder_id,folder_path}` for the screenshot
destination. `Zaq.System.get_web_browsing_config/0` reads these settings together;
`save_web_browsing_config/1` validates them and persists them atomically through
Engine events. Missing settings default to an empty allowlist and no destination;
an empty allowlist means all domains are permitted. Entries are comma-separated,
exact ASCII DNS hostnames (including any required redirect hostnames). Invalid
stored settings return an error instead of being silently treated as unrestricted.
The optional destination must identify an enabled data-source configuration and
a folder. The BO Web browsing tab reuses the datasource folder picker under
`/bo/system-config?tab=web_browsing`, saving through Engine events. It displays
the configured allowlist and folder separately from Skills settings.

The `web_browsing` action reads this policy before running browser commands;
closing a registered session does not require the policy to be available.
The model cannot provide `allowed_domains`. Deployments using the previous
`AGENT_BROWSER_ALLOWED_DOMAINS` environment restriction must save the same
hostnames in global settings **before deployment**; the environment variable is
no longer a policy source for the action. After changing allowed domains, restart every Agent container so existing
`agent-browser` daemons cannot retain a previous policy. Browser sessions are
scoped to the request that opens them. Engine schedules cleanup when that
request ends, including failure or cancellation. Use the same session within
a request; bare workflow actions require a trusted native request context.
Cleanup covers reachable sessions, with no recovery for Engine state loss or
an unreachable daemon.
ZAQ puts each session in a private socket directory under
`AGENT_BROWSER_SOCKET_DIR` (`/tmp` by default on Unix). Use a short local path
that leaves room for the session name within the socket path limit.
Screenshot destination changes apply to the next capture without moving
previously stored files.

The `screenshot` command captures the current viewport of the current HTTP(S)
page in the existing browser session. It reads the final URL (after redirects),
then finds or creates a subfolder named after its hostname beneath the configured
destination. The stored PNG is named
`<sanitized-page-path>--<UTC-timestamp>--<random-id>.png` (root path: `home`),
with no query, userinfo or fragment. An application-owned temporary capture file
is bounded to 10 MiB, uploaded internally using `create_document`, and removed
after success or failure. No image bytes or local file path are returned to the
agent. A missing destination, invalid page, unreadable PNG or rejected upload
returns an error; the command reports success only after a canonical signed
`Record` is returned. Destination permissions still apply; an existing capture is not
moved when settings change.

### Signal Adapter Pattern

The `:mcp_endpoint_updated` action acts as an adapter signal from configuration
changes to runtime operations:

- create/update/enable endpoint -> sync MCP assignment runtime state
- disable/delete endpoint -> unsync runtime state for impacted agents

### Hot Runtime Patch Strategy

For MCP assignment-only changes, runtime sync prefers hot patching existing
running agent servers (no full restart required).

For structural configured-agent runtime changes (model/credential/job/strategy/
tool/options/flags), normal fingerprint-based restart behavior still applies.

### Atom and Capacity Guards

MCP runtime endpoint ids are deterministic (`:"mcp_<id>"`) and managed by
`Zaq.Agent.MCP.Runtime` with safety guardrails:

- atom memory usage threshold: block new endpoint atom creation at `>= 85%`
- endpoint hard cap: maximum `2000` MCP endpoints

These checks exist to prevent atom-table exhaustion and uncontrolled runtime
growth in long-lived nodes.

## Secret Persistence Standard (Strict, Global)

### Gateway settings custody

The [gateway settings Actions](extension-actions.md#gateway-configuration-and-settings)
store state in ordinary `system_configs` rows under a prefix selected by
Extension. Trusted server code can read or write these rows using the same
configuration functions as other settings. Keep the values out of logs, traces,
settings displays and ordinary configuration exports. Use encrypted writes for
sensitive data, including installation private keys and outstanding enrollment
proofs. ZAQ rejects encrypted writes without a valid encryption key. When the
caller requests decryption, invalid or undecryptable ciphertext fails the read.

Encryption protects storage at rest. ZAQ can return the original value over the
authenticated local stream, and administrators with the database and encryption
key can recover it. The gateway generates and uses its installation signing key;
ZAQ persists it as opaque state.

To restore encrypted gateway state, restore the ZAQ PostgreSQL backup and retain
the matching `SYSTEM_CONFIG_ENCRYPTION_KEY` and `SYSTEM_CONFIG_ENCRYPTION_KEY_ID`
from secret storage. A normal configuration export is not a state backup. Losing
the matching key can make the saved gateway identity unrecoverable. Do not treat
decryption failure as a missing identity.

### Connect configuration versus grant secrets

Connect credentials retain legacy configuration-owned API keys and JWT keys.
The explicit `secret_binding` enum defaults to `:configuration`; in that mode
JWT configuration still requires issuer, private key, key ID and a valid auth
profile. Opt-in `:grant` mode relaxes only the configuration private-key requirement,
allowing a JWT key to live on a credential-bound grant. Issuer, key ID, profile and
delegation-subject validation remain unchanged. This mode is independent of
`personal_credential_policy` and `user_level`; it does not enable runtime resolution.

Canonical grants require their own API key, OAuth access token or JWT private-key
material. Their changeset never copies secrets from configuration. OAuth client
settings remain configuration-owned. `Connect.change_credential_grant/3` encrypts
grant secrets using the existing strict `EncryptedString` path and reports encryption
failures as changeset errors. Atomic configuration management now uses
`Connect.save_credential_configuration/2..4` and the canonical mutation delegates.
Its global instruction keeps, completely replaces, or removes the org slot in the same
transaction. Removal is idempotent and succeeds only when the resulting policy is
`required`; optional/disabled saves without usable global material roll back completely.
Person self-management authenticates through the existing confidential People gateway,
then delegates to `Connect.PersonCredentials`.

The new mutation boundary never returns changesets or decrypted schemas. Results are
allowlisted IDs/status/policy and errors are fixed atoms; encryption failure is
`:encryption_failed`. Config omission retains secrets, explicit blank/nil/masked
values reject, and complete grant replacement clears omitted optional material.
Replacement and revocation force every cleared secret column to SQL NULL through
changesets, even when corrupt or unavailable-key ciphertext already loads as nil.
All supplied secrets are freshly encrypted, even client strings beginning `enc:`.
That prefix is not proof of trusted ciphertext. Schema inspection redacts secret
fields and metadata; legacy APIs still return their original schema/changeset shapes.

Grant mutations accept only auth-kind-specific secret fields plus expiry and the
selected OAuth behavior's allowlisted non-secret account metadata, with no client
metadata or ownership/auth-field overrides. Non-OAuth configuration metadata is
restricted to `auth_profile_id` and `subject`; canonical OAuth metadata admits the
existing authorize/token URLs, auth profile, PKCE flag and allowlisted authorize params
documented in `engine.md`. Arbitrary token payloads/nested metadata reject. OAuth client
settings remain credential-owned and are not Person-editable. Canonical OAuth setup
stages an encrypted immutable candidate in a transient attempt (`zaq-jrg.6`), then
atomically saves completed configuration plus global grant. No incomplete credential
row or setup-state framework weakens disabled/optional global completeness.

`PeopleCredentials` authenticates a bearer with `PeopleAuth`, requires `access_profile`
for reads and additionally `manage_credentials` for writes/OAuth, then delegates to
`Connect.PersonCredentials`. Neither a struct nor `ActorNormalizer` authenticates a
caller. Current literal active identity is reloaded for every call and rechecked after
locking configuration for writes. OAuth attempts store only the initiating session ID;
callback completion revalidates that session and current permissions.

Person read DTOs contain only credential ID/name/provider/auth kind/policy and own
lifecycle status/expiration. They omit **all metadata**, configuration secrets, OAuth
client settings, grant IDs and global availability. Write DTOs contain only credential
ID/status; validation and encryption errors are fixed atoms without submitted params.
Only grant-owned optional/required definitions can be configured. Disabled retained
own grants may still be revoked (erase secrets, retain revoked row) or removed (delete
slot, restore absence), idempotently and only for the authenticated active Person.
Legacy org/user grant and BO User semantics remain distinct from Person ownership.
Trusted administrative status reads use the same secret-free projection with an
explicit canonical owner. They are not Person APIs and must be authorized by any BO
transport that adopts them.

### Device sign-in (`zaq-p8t`)

Device-capable OAuth profiles offer **Sign in with device code** in the BO AI
credential modal (new or existing credentials) and the People Credentials adding/
editing modal. Both use the shared `DesignSystem.DeviceSignIn` instructions: a
verification URL with an adjacent **Open in new tab** button (`noopener noreferrer`),
user code, deadline, pending status and explicit cancellation/restart guidance.
Browser popup authorization remains available. Closing the modal does not cancel
sign-in; reopening observes the existing worker rather than starting another.
During initialization the modals show “Starting sign-in” without provider
instructions and allow cancellation. Reopening keeps a single observation timer.
If expiry cleanup removes the attempt before the next status read, instructions
are cleared and “This sign-in is no longer available. Start again.” enables a new
flow; transient connection failures continue observation instead.

New BO AI device setup reuses the existing setup-pending required-policy definition
path. The desired policy is encrypted in Connect's immutable admin candidate and
applies with the completed global grant; setup-pending definitions remain excluded
from Person availability until usable. Existing Connect grants are unchanged on
failed reauthorization. Device/candidate material and user codes are encrypted at
rest and erased on terminal transitions; only the verification code and URL are
shown while pending. An app/worker restart requires a fresh user-initiated flow.
See [Engine device sign-in](engine.md#device-sign-in-protocol-zaq-p8t) for ownership,
transport and polling contracts.

### Runtime resolution secret lifetime (`zaq-jrg.4`)

`Connect.resolve_credential/3` is a privileged runtime-only API, not a public/general
Engine action. Cross-role Agent startup can reach it only through the synchronous
confidential `:resolve_ai_runtime_credential` domain action. That action requires a
validated trusted actor, loads the AI-provider association inside Engine, and returns a
secret-free provider projection beside the Inspect-redacted ephemeral result. It checks
every claimed literal active Person before policy, including
disabled policy; malformed/stale/alias identities never become global authorization.
Nil/BO/system actors intentionally select org only within this trusted capability.
Person management still requires its authenticated adapter precondition.

The resolver selects one canonical owner slot before checking status, config, expiry
and decrypted material. Selected failures never fall back, including expired/revoked
or unreadable personal rows. Configuration API/private keys are not fallback sources;
its local config projection excludes all secret columns. Selected OAuth preparation
reuses the shared refresh path with an expected raw snapshot, never another token flow.

`ResolvedCredential` is ephemeral, Inspect-redacted and has no JSON encoder or Ecto
schema. It returns only grant API key, OAuth access token, or JWT private signing PEM
plus required signing identity/profile. OAuth client and refresh secrets never enter
the result. Only selected-grant account ID/name string metadata is allowed; no global
metadata leaks into personal results. Its expiry is the earliest local configuration
or selected-grant deadline, and resolution samples the clock only after acquiring its
selection locks. Errors contain a normalized credential ID and fixed reason. Failures
tied to an already-selected grant also carry its trusted `owner_type` (`"person"` or
`"org"`) so the Agent presentation boundary can choose recovery guidance without
guessing from an HTTP status. This internal provenance must not expose owner IDs or
global-grant availability and is removed from public metadata. Do not serialize,
persist, log extracted authentication, or return the resolved credential through public
or observable events. The confidential runtime action is the sole cross-role exception;
it is never broadcast. See `engine.md` for exact auth shapes, expiry/error semantics and the final-read
linearization/later server invalidation limitation.

Global AI consumers call the System association boundary, which sends a synchronous
confidential `:resolve_ai_runtime_credential` event to Engine with an explicit system
actor. Engine delegates to `Connect.resolve_credential/3`; callers on Agent, Ingestion,
BO or portal nodes never run Connect selection, locking or refresh locally.
`ProviderSpec`, model discovery, LLM, embedding, image-to-text, ZAQ Router activation
checks and portal account sync therefore consume the same canonical result. Unrelated
legacy resource grants and the AI row's retained migration key are ignored.

User Portal provisioning keeps portal-specific defaults local but dispatches
secret-bearing AI-provider create/update requests through the existing Engine System
configuration actions. The existing System transaction remains the sole owner of the AI
row plus Connect credential/grant mutation; no parallel provisioning operation exists.

### OAuth refresh secret lifetime (`zaq-jrg.7`)

Refresh reuses existing provider HTTP and the canonical mutation/event transaction.
Two secret-free grant columns hold a UUID claim and 120-second lease; failures retain
only that bounded cooldown. Raw stored ciphertext participates in the pre-HTTP and
pre-save configuration/grant fingerprint, so unreadable/replaced material cannot be
mistaken for unchanged nil values. Current literal active Person identity is checked
before external token use and persistence. Revoked grants never reactivate through
refresh; recoverable expired OAuth grants may return to active.

Successful refresh retains an omitted refresh token only from the checked current row,
rotates a supplied token and strictly encrypts provider strings, including `enc:`-prefixed
values. Loaded token strings are consumed literally, without a second decryption pass.
Canonical direct token-cache writes reject; they require the claimed refresh boundary.
Canonical token HTTP reuses Connect's generic transport. Missing token URLs are
resolved through secret-free Channels provider-profile metadata, not dependency token
helpers that may substitute environment credentials or drop PKCE. Catalog fallback
requires an explicit nonempty client secret; absence fails closed before exchange or
refresh even with ambient provider secrets set. Configured generic token URLs retain
public-client behavior and omit nil secrets. Refresh requires no callback redirect.
Legacy org/user provider token helpers retain their existing fallback contract.
Provider errors are fixed safe atoms and never trigger global fallback. Network calls
run outside transaction locks, and late results lose to replacement, revocation,
deletion, config changes or a recovered claim. See `engine.md` for resolver integration,
bounded retries and the accepted post-check Person deletion/remote rotation limitations.

### OAuth attempt secret lifetime (`zaq-jrg.6`)

`connect_oauth_attempts.pkce_verifier` and `candidate_config` use strict
`EncryptedString`/`SecretConfig` encryption before insertion and redact inspection.
The latter holds only trusted admin setup configuration as encrypted JSON; Person
attempts have none. OAuth client secrets remain configuration-owned. Signed browser
state contains only a random opaque attempt ID, never PKCE, identity, config or tokens.
The internal deterministic SHA-256 fingerprint covers stored administrative configuration
including secret ciphertext, not a timestamp revision, and is never a public result.

Attempts expire exclusively after 600 seconds. Atomic claim commits before network IO
and clears both encrypted columns even when unreadable ciphertext loads as nil. Claims
cannot be retried; cancellation, failure and replay require a fresh start. Unclaimed
expired secrets remain until bounded `.8` maintenance processes them; this is not immediate
TTL erasure. No authorization code is persisted. Final grant replacement and secret-free
`.3` jobs commit together, retaining previous material if exchange/finalization fails.

The existing callback and provider OAuth dispatches mark their NodeRouter hops
`confidential: true` to skip workflow-stream broadcasting. Callback HTML/messages contain
status only (numeric grant ID allowed for legacy success), target the callback's own
origin and use no-store/no-referrer headers. Phoenix filters code/state/token/secret
parameters from logs. Person OAuth starts only through authenticated, permission-checked
self-service operations; the bearer itself is never persisted in the attempt.

`SecretConfig.encrypt/2` accepts the established `config:` override via `Zaq.Config`
for per-call encryption configuration; existing `encrypt/1` behavior is retained.
Ciphertext decoding validates AES-GCM nonce/tag lengths before invoking crypto, so
malformed payloads load as unavailable rather than raising. Usability performs only
local checks, never provider network authentication.

Canonical ownership uses the existing `owner_type/owner_id`; its resource pair is
server-derived as `connect_credential` and the credential ID string. The trusted
Engine changeset checks a literal current active Person but does not authenticate
callers. There is no Person FK or trigger: concurrent deletion can leave orphan
encrypted secrets, and synchronous erasure is not guaranteed. IDs must not be reused.
`Connect.PersonLifecycle` (`zaq-jrg.8`) removes orphan secrets in bounded,
deterministic, idempotent batches, retaining inactive literal owners. Accounts deletion
and merge invoke transactional cleanup/owner-only transfer plus attempt cancellation;
no secret ciphertext is decrypted or rewritten. `.4` resolution and `.5` management
already reject stale/ineligible identities without global fallback or alias-based
reidentification. OAuth finalization also rechecks persisted attempt existence so
cancelled in-memory claims cannot write late. Scheduled maintenance erases expired
attempts (including encrypted global candidates with no credential), but retains
nonexpired claims so healthy in-flight callbacks can finish. Claiming already clears
encrypted verifier/candidate columns; identity cancellation still removes claims
immediately. See `engine.md` for bounds, keyset continuation,
the separate consumed `connect_maintenance` queue and counts-only domain telemetry.

All sensitive values (API keys, tokens, passwords) must follow one strict write path:

1. Validate form changeset
2. Encrypt sensitive values with `Zaq.Types.EncryptedString.encrypt/1`
3. Persist encrypted payload only
4. If encryption fails, return `{:error, %Ecto.Changeset{}}` with a field-level error

There is no fallback to plaintext persistence.

### Current sensitive fields

- `ai_provider_credentials.api_key` (legacy migration/rollback field; not runtime authority)
- SMTP connector `channel_configs.settings.password`
- `channel_configs.token`

### Error contract

- Missing key: field error contains `missing SYSTEM_CONFIG_ENCRYPTION_KEY`
- Invalid key: field error contains `invalid SYSTEM_CONFIG_ENCRYPTION_KEY`
- Other encryption errors: field error contains `could not be encrypted`

All BO forms must surface these errors to the user in the related input form.

## SMTP Password Encryption

ZAQ encrypts SMTP passwords before persisting them in the selected SMTP connector's
`channel_configs.settings` map. SMTP settings are no longer stored in `system_configs`.

- Encrypted at rest: `channel_configs.settings.password`
- Owner: `Zaq.Engine.EmailConnectorSettings`, using `Zaq.Types.EncryptedString`
- Cipher: AES-256-GCM
- Strict mode: saving a non-empty SMTP password fails if encryption config is missing or invalid

BO settings reads/writes/default selection use confidential Engine events.
Engine retains encrypted persistence and sends resolved credentials only in the
confidential runtime-configuration event to Channels. The supplied-config runtime
path never reloads a connector from Repo on Channels; legacy delivery/bootstrap
configuration access remains outside this incremental migration.

## Required Configuration

Configure this in runtime config (production) or local secret config (development).
For local Docker runs started with `./zaq-local.sh`, ZAQ writes `SYSTEM_CONFIG_ENCRYPTION_KEY` to `.env` automatically.

```elixir
config :zaq, Zaq.System.SecretConfig,
  encryption_key: System.get_env("SYSTEM_CONFIG_ENCRYPTION_KEY"),
  key_id: System.get_env("SYSTEM_CONFIG_ENCRYPTION_KEY_ID", "v1")
```

## Key Format

`SYSTEM_CONFIG_ENCRYPTION_KEY` must represent exactly 32 bytes. Accepted formats:

1. Raw 32-byte string
2. Base64 value decoding to 32 bytes (recommended)
3. 64-character hex string (32 bytes)

Generate a recommended key:

```bash
openssl rand -base64 32
```

## Key ID

`SYSTEM_CONFIG_ENCRYPTION_KEY_ID` defaults to `v1`.

- Included in encrypted payload metadata
- Intended for key rotation workflows
- Changing key id without providing matching key makes old ciphertext undecryptable

## Failure Modes

- Missing key on save: BO save fails for any sensitive field and shows a form-level encryption error
- Invalid key format: BO save fails for any sensitive field and shows a form-level encryption error
- Invalid ciphertext/decryption failure: SMTP test/delivery fails until password is re-saved with valid key config

## New Secret Field Checklist

When adding a new key/token/password field:

1. Use strict encryption (`EncryptedString.encrypt/1`) in the write path.
2. Return `{:error, %Ecto.Changeset{}}` on encryption failures (no `raise`, no plaintext fallback).
3. Ensure the LiveView/form displays field errors.
4. Add unit tests for success + missing key + invalid key.
5. Add LiveView regression test proving clear UI error rendering.

## Operational Notes

- Keep encryption key in secret storage (Kubernetes Secret, Vault, cloud secret manager, etc.)
- Do not commit raw key values in repository files
- For local development, prefer env vars loaded via untracked local secret files

## Connector session state

Connector credential documents use canonical encrypted org `api_key` grants as
opaque runtime state. WhatsApp stores individual encrypted record rows using
a protected index key in the grant. Connector settings hold references;
protocol secrets remain in encrypted storage. Retain the database
and its encryption key across application/container restarts. Authorization,
binding checks and record operations follow the
[Engine document contract](engine.md#connector-credential-documents).

Adapter packages own the division between durable and volatile state, storage
backends and recovery semantics. The host passes private storage requests through
a trusted sink; Engine owns authorized encrypted persistence. Transport-specific
namespaces, retention, cleanup and deployment requirements follow the adapter's
contract. Ordinary runtime shutdown and explicit credential cleanup are
separate operations; follow the [connector lifecycle](engine.md#connector-configuration-persistence).
