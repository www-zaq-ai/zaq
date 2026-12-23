# Engine Service

## Channel delivery observations and BO invalidation

`Conversations.AnswerOwnership` owns the persisted input/answer/root-execution
relationship queries shared by tool history, delivery eligibility and privileged
inspection. Raw root lookup stays separate from validated ownership so invalid
evidence cannot become a missing-evidence fallback. Canonical conversation-less
evidence requires both transcript placements and does not grant private inspection.
Reader authorization and completion/delivery policy remain with the callers.

`Conversations.MessageDelivery` records bounded delivery observations against an
exact persisted input/answer and connector scope. Confirmation is authoritative;
an observation never creates transcript membership or schedules a send. Unknown
transport outcomes remain unconfirmed, including timeouts that may have occurred
after provider acceptance. Private metadata stores reason codes, not raw provider
responses or credentials.

`ChannelHistoryUpdates` publishes identifier-only UI invalidations through the
existing confidential Channels broadcast event. Verified outer transaction owners
publish after commit; nested context capture delegates publication to
`Conversations.prepare_channel_input/3`. Confirmation and association owners reuse
their loaded messages and recorded targets for invalidation instead of reloading
message metadata. Origin placements remain included when destinations differ.
Notifications do not maintain data
consistency, perform writes, or schedule association recovery. Failed publication
can leave a stale display but cannot undo committed records or change the domain
result. Fresh authorized reads reconstruct the display independently of PubSub.

The confidential super-admin `:channel_history_admin` read adds outstanding
answers separately from canonical `messages`, with independent keyset pagination.
Each pending row carries an opaque continuation token so a bounded BO merge can
retain access to rows displaced by an older newly eligible answer. UI hints do not
advance fetched-page cursors or implicitly load outstanding pages.
`ChannelHistoryPending` requires exact input placement and answer ownership;
historical missing outcomes are unconfirmed, not inferred failures. Durable
confirmation permits a history-updating row only in its recorded target
transcripts. Confirmed delivery elsewhere removes the origin's provisional row.
Bounded `:message_changes` reads return current scoped rows or removal IDs without
revealing private traces or authorizing a global message lookup. The explicit
super-admin message-information read also accepts an exactly scoped provisional
answer, retaining private execution-owner validation so failed sends can be
inspected with their traces. Ratings still require canonical placement. Short transcript
read locks keep canonical and provisional membership consistent while composing
the response; no read repairs or creates business data.

Foundation hardening evidence, acceptance map and measured coverage exceptions:
[`connect-foundation-validation.md`](connect-foundation-validation.md) (`zaq-jrg.9`).

## Overview

For incoming routing, participant persistence and delivery recovery call chains,
see the [message lifecycle sequences](message-lifecycle.md).

The Engine service is the operational backbone of ZAQ. Its responsibilities include:

1. **Conversations** — persisting and querying the full conversation/message/rating lifecycle.
2. **Notifications** — routing outbound notifications (email, etc.) through a centralized
   dispatch pipeline with audit logging.
3. **Channel Adapters** — supervising ingestion channel adapters (document sources) and
   retrieval channel adapters (messaging platforms).
4. **Routing and orchestration** — incoming message policy, workflows, event registration
   and durable data-source watch coordination.

The Engine runs under the `:engine` role. The top-level `Zaq.Engine.Supervisor` starts
`Zaq.Engine.Telemetry.Supervisor`, `Zaq.Engine.IngestionSupervisor`, and
`Zaq.Engine.RetrievalSupervisor`, workflow run registry/startup recovery and
`Zaq.Engine.EventRegistry` under a `:one_for_one` strategy.

Telemetry is a separate concern — see `docs/services/telemetry.md`.

### Resource lifecycle

`Zaq.Engine.ResourceLifecycle.Supervisor` runs under `Zaq.Engine.Supervisor`.
Callers use `Zaq.ResourceLifecycle.Events` and `NodeRouter.dispatch/1` to register
resource incarnations and to finish or release holders. Holders may live on
different nodes. A shared resource is cleaned up when its last holder releases
it, finishes, or loses its monitored owner. Registration can admit an
invocation atomically; holder completion prevents new invocations, and
cleanup waits for admitted invocations to settle.

Use the same `ZAQ_RESOURCE_LIFECYCLE_ENGINE_NODE` node name on all nodes in a
multi-Engine deployment. A deployment with one Engine can omit it. Routing
rejects an unavailable authority rather than falling back to another Engine.
The service dispatches the registered cleanup event to its exact destination
with bounded retries. The callback owns the external shutdown operation.

Registrations are in memory. Loss of the coordinator or Engine node can lose
them; the lifecycle service does not recover unreachable browser daemons.

**Important**: BO LiveViews must never call `Zaq.Engine.Conversations` directly.
New cross-service calls use `NodeRouter.dispatch/1` with `%Zaq.Event{}` and a
supported domain action. See the [dispatch contract](../architecture.md#noderouter--critical)
for request/actor preservation and the distinction from legacy generic invoke calls.

---

## Startup

### Optional Extension gateway Health

`Zaq.Engine.Extension` owns the active bidirectional `Gateway.Connect` stream
to the local gateway. During credential renewal it opens one replacement
connection and drains the old stream after cutover. Health probes use the
existing streams.
Health is connectivity only: it does not enable features, validate a license, or
change `Zaq.Addons.FeatureStore`. Gateway failures do not block ZAQ startup or
ordinary open-source operation.

Set `ZAQ_EXTENSION_SHARED_ROOT` to the absolute path to the Gateway publication
directory on each participating Engine node. ZAQ reads `current/manifest`
before each connection attempt. The manifest supplies the relative socket and
certificate paths, credential generation and expected server DNS name. Gateway
creates and renews the credentials; no certificate files need to be provisioned
by the operator. Mount the shared directory read-only in ZAQ. Mount points may
differ between containers.

#### Back Office Gateway enrollment

In **System Configuration → Gateway enrollment**, a super admin can prepare the
installation fingerprint, submit the installation ID and token from authenticated
Portal setup, and check or resume a saved attempt. The page reads status on
opening; use **Check status** for subsequent results and **Resume enrollment**
to retry the original request. After a definitive rejection and credential
cleanup, enter a fresh token and correct the installation ID if needed. The
prepared fingerprint is retained. Engine checks the current operator on each
confidential request and sends it on the existing authenticated Extension
stream. A transport timeout does not determine the Portal result; read status
again before retrying. The Gateway persists signed binding state through
ZAQ's encrypted settings Actions. See the [Gateway enrollment runbook](https://gl.eweev.com/eweev/zaq/commercial_gateway/-/blob/commercial-gw-022/portal-enrollment/docs/portal-enrollment.md#operator-runbook)
for trust, deployment, recovery and backup instructions.

With a Gateway selecting `enrollment.manual.v1`, the same page supports a
two-file transfer. Choose the method selected in
Portal, submit the existing installation ID and token, download the encrypted
request, and choose one signed `.zaq` response file to import. The Back Office
accepts uploads up to 16 KiB; the compact JWS inside must not exceed 12 KiB.
The Gateway verifies and stores the binding or permanent closure. ZAQ does
not contact Portal for these operations. **Check status** recovers the
durable result after a lost reply. Retries and replacements use the method
reported for the previous attempt. If the Gateway cannot guard an Automatic
replacement, reconnect with a Gateway that supports guarded retries and
check status before continuing.
Both enrollment methods use the existing encrypted
[settings Actions](extension-actions.md#gateway-configuration-and-settings).
Gateway owns the state format and transitions; ZAQ stores the value opaquely.
Manual transfer requires negotiated Action reply and Extension envelope limits
of at least 65,536 bytes. Guarded automatic restart additionally requires
`enrollment.closure.auto.v1`.

To prepare a local three-peer run:

1. Use an isolated ZAQ database and apply its migrations.
2. Configure the same HTTPS Portal origin at both peers. Start Gateway with
   `GATEWAY_CONFIG=/absolute/gateway.toml cargo run --locked --bin commercial-gateway`.
   Set `[portal_enrollment].binding_keys` and `[portal_enrollment.closure]`
   `origin` and `keys` to the authorized Portal origin and public
   verification keys. Start ZAQ with `ZAQ_EXTENSION_SHARED_ROOT`, the matching
   Portal URL.
3. Start Portal with `GATEWAY_BINDING_PORTAL_ID`, `GATEWAY_BINDING_SIGNING_KID`,
   `GATEWAY_BINDING_MLDSA65_SIGNING_KEY`, `GATEWAY_ENROLLMENT_ENCRYPTION_ACTIVE_KEY_ID`,
   and `GATEWAY_ENROLLMENT_ENCRYPTION_KEYS`. Enable automatic closure only if
   both Gateway and Portal are configured for that opt-in.
4. Block ZAQ and Gateway access to Portal while leaving it available to the
   operator. Complete the BO file transfer, restart Gateway before
   re-downloading or importing, and check that the cached request remains
   byte-identical. Exercise closure and a guarded new attempt separately.

No setting means **unconfigured**, with no probes. An invalid setting reports
**error** without aborting startup. A configured root without a live publication
is **unreachable** and retried automatically. Gateway restart publishes a new
CA; ZAQ rereads the manifest on reconnect.

The client requires TLS 1.3, mutual TLS, server-name verification and negotiated
`h2` ALPN over the Unix socket, with no TCP/plaintext fallback. Keep the socket
parent private (`0700`) and socket and credential files owner-only (`0600`).
Both Gateway and ZAQ images use UID `1000`; configure the volume so that UID is
the effective owner in each container. A shared GID alone cannot grant access.
Mount the shared directory rather than a single socket inode so restarts remain
visible.
For multiple routable Engine nodes, each needs equivalent local gateway access;
this status is not an aggregate cluster-health report.

One probe per stream runs at a time, with a five-second deadline and a 30-second delay after
each response. The first deadline covers connection, TLS, version negotiation and
the first Health response. Subsequent probes measure the in-stream round trip.
An open socket alone is not healthy: the gateway must echo the probe's unique
request identifier with status `ok`. Disconnects invalidate health immediately;
unanswered probes close the connection. Reconnection uses exponential backoff
from one second to 30 seconds. Cached results older than 45 seconds are
unreachable, with no response time. The authenticated, confidential `:extension_health`
Engine Event returns `%Zaq.Engine.Extension.Health{}` only, without configuration
or raw transport errors. Dashboard reads run asynchronously, have a two-second
UI deadline, and refresh after completion. The existing add-on card distinguishes
unconfigured, checking, healthy, unreachable and error independently of entitlement.
The dashboard shows the gateway status and response time when available.
The Add-ons page also shows the RPC status and last check time.
Both displays show microseconds below 1 ms and milliseconds otherwise.
The first value includes connection and negotiation; later values are round trips
over the existing stream, without connection teardown.
Checks without a successful response have no response time.

A supervised reader handles the gRPC client's blocking reply enumerable, handing
off one decoded envelope at a time. A supervised writer handles connection setup
and blocking sends, keeping transport stalls out of snapshot calls. Gun owns the
TLS connection under its own supervisor; the writer monitors the Extension runtime
and releases the named connection even if that runtime is killed without a
termination callback. The runtime closes the connection on timeout, shutdown or
rejected negotiation.
The client limits read-ahead with a 64 KiB response window. Encoded messages use
the Global tab's **gRPC maximum message size**, defaulting to 64 MiB. Before Engine
services start, `Zaq.Engine.GrpcSettings` applies the persisted value to the
node-wide `:grpc, :max_message_length` setting. This bounds send size and rejects
oversized incoming frame prefixes before buffering their complete bodies.
Extension advertises that same value. After negotiation, the reader checks the
original message bytes against the smaller ceiling before protobuf decoding.
This check runs after body buffering; the node-wide limit still bounds buffering.
Saving does not alter running streams: restart each Engine node to apply a change.
The read-ahead window remains independent of this per-message limit. One Health
probe is outstanding at a time. The optional [Action exchange](extension-actions.md)
uses separate bounded worker and reply-credit accounting; receipts and Health
remain independent of Action admission.

#### Wire contract and generated bindings

`priv/proto/gateway.proto` owns the wire contract. Generated Protobuf messages,
service and client stub live under `lib/zaq/engine/extension/rpc/`, one module per
file. Public module names retain the `Zaq.Engine.Extension.Rpc` prefix.

ZAQ opens `Connect(stream ZaqEnvelope) returns (stream GatewayEnvelope)` and keeps
both directions open. Its correlated `ZaqHello` offers protocol versions,
capabilities and an encoded-envelope limit. `GatewayHello` selects a supported
version and advertises its capabilities and limit; version 1 requires `health.v1`.
Every envelope carries a protocol version. Each request has a globally unique
identifier, which its response echoes.
ZAQ sends Health requests; the gateway replies on the response direction of the
same RPC. Gateway operations use typed envelope variants, not bespoke RPCs per
Action. Selecting `actions.v1` enables metadata listing, schema description and
Registry/Jido execution with negotiated limits and reply receipts. See the
[Action wire and execution contract](extension-actions.md) for its authority,
deadline and credit semantics.
Unknown variants receive `UNSUPPORTED_OPERATION`, never an execution acknowledgment.
Invalid negotiation and envelopes receive bounded protocol errors before closing.

The unary Health RPC and `Client.health/1` remain for legacy interoperability tests,
but the Engine runtime never calls them and has no unary fallback. A unary-only
gateway cannot satisfy stream health. A streaming peer selecting only `health.v1`
can satisfy Health without enabling Actions. The matching Rust gateway uses the
same protobuf and permits long-lived Connect streams.

Correlation and stream state are transient. Reconnection negotiates afresh and
does not replay operations or deliver late frames to a replacement stream.
[Action deadlines](extension-actions.md#deadlines-and-disconnection) can opt into
best-effort interruption; side effects may remain unknown. Commercial authorization
and result interpretation remain gateway responsibilities.

After editing a schema, install the compiler version in `priv/proto/protoc.version`
and regenerate using the locked Elixir protobuf dependency; no global generator
escript is needed:

```bash
mix run --no-start scripts/generate_extension_proto.exs
mix run --no-start scripts/generate_extension_proto.exs --check
```

The check detects edited, missing and obsolete bindings without writing files.
The dedicated protobuf CI job verifies the pinned compiler archive checksum,
tests the generator and checks for schema drift. Ordinary tests use the checked-in
bindings and do not need `protoc`.

Compiler-dependent generator tests live under `test/tooling/` and are excluded
from ordinary tests. With the pinned compiler installed, run them explicitly:

```bash
mix test test/tooling/extension_proto_test.exs --include protobuf
```

#### Self-contained gateway tests

The commercial gateway is external to this repository and is deployed only on
installations with at least one enabled add-on. It is not a developer or normal
CI prerequisite. Default tests use `Zaq.ExtensionGateway`, an Elixir gRPC server
derived from the generated service. They call the production client over private
temporary Unix sockets with ephemeral certificates, TLS 1.3, mandatory mTLS and
`h2` ALPN. OpenSSL generates the test identities; no production credentials,
Rust tooling, external checkout or running gateway are required.

```bash
mix test test/zaq/engine/extension test/zaq/engine/extension_test.exs
```

The test server supports Connect negotiation, unsolicited gateway envelopes,
controlled Health status/error responses and a bounded reply barrier for timing
and deadline scenarios. Tests cover transport rejection, same-stream reuse,
negotiation and operation rejection, malformed/oversized frames, probe duration
and failure clearing, stale cache detection and outage/recovery.
Raw peers exercise stalled handshakes and missing ALPN before protobuf dispatch.

Regeneration updates wire types and RPC routing, not simulated business behavior.
For each newly exercised RPC, add an explicit handler to
`test/support/extension_gateway/server.ex` and corresponding response/error tests.
Unimplemented RPCs return gRPC `UNIMPLEMENTED`; do not silently default them to
success. Never edit the generated bindings to implement fixture behavior.

An optional Rust interoperability smoke test is excluded even when ordinary
integration tests are included. Run it explicitly with a built gateway binary:

```bash
GATEWAY_BINARY=/absolute/path/to/commercial-gateway mix test test/zaq/engine/extension/rust_interoperability_test.exs --include commercial_gateway
```

Selecting that test without a binary fails with setup instructions. The test-only
launcher removes unrelated inherited `GATEWAY_*` overrides from its child process;
it does not alter the developer's environment files.

### Role configuration

The `:engine` role must be included in `:roles` config or the `ROLES` env var:

```elixir
# config/dev.exs
config :zaq, roles: [:bo, :agent, :ingestion, :storage, :channels, :engine]
```

```bash
ROLES=engine iex --sname engine@localhost --cookie zaq_dev -S mix
```

---

## Data Flow

### Email connector settings

`Zaq.Engine.EmailConnectorSettings` owns IMAP/SMTP BO snapshots, exact connector
selection, validation, encrypted persistence, SMTP binding and notification-default
selection. BO calls Engine's confidential `:email_connector_settings` event with
`op: :snapshot`, `:save`, or `:set_default`; authorization rechecks the current BO
user in Engine. Saves execute `Zaq.Engine.Actions.SaveEmailConnector` through
`Jido.Exec`, retaining its Zoi input/output contracts and existing result shapes.

After persistence Engine resolves credentials and sends only runtime fields for
the saved connector to Channels via confidential `:sync_provider_runtime` and
`%{config: runtime_config}`. Channels applies the supplied configuration without
Repo access in this path. Remote/runtime failure returns saved with pending sync,
never a false rollback. `Zaq.Engine.ChannelConfig` now owns persistence; legacy
Channels database callers remain during this incremental move. This does not
establish Repo-free Channels bootstrap or delivery.

### Connector configuration persistence

`Zaq.Engine.ChannelConfig` owns the existing `channel_configs` Ecto schema, queries,
mutations, SMTP defaults, validation and token encryption/runtime resolution.
Its canonical changeset also supplies and validates Jido connector reply policy;
see [connector reply policy](channels.md#connector-reply-policy) for settings,
compatibility, and rollout details.
Provider startup defaults are defined in `Zaq.ConnectorConfig.Settings.defaults/1`.
`ChannelConfig.create/2` applies them before insertion. The canonical changeset
also selects an initial reply policy for direct form validation/insertion, without
inserting transport history options. It retains saved choices for configured default
keys during edits. Shared projections read stored settings without reconstructing
provider defaults; adapters validate transport options and handle their own omissions.
Linked-device confirmation and upsert creation share this API; see
[listener settings](channels.md#connector-listener-settings).
Multiple named connectors may share a provider; explicit ID resolution checks
scope and enablement, and ambiguous provider-only calls fail closed. No table,
ID, foreign-key or credential encoding migration accompanies this namespace move.

Fields: `name`, `provider`, `kind` (`data_source` or `retrieval`), `url`, encrypted
`token`, `enabled`, `archived_at`, `notification_default`, and provider `settings`.
`get_by_provider/1`, `get_any_by_provider/1`, `upsert_by_provider/2`,
`list_enabled_by_kind/2` and `get_by_channel_id/2` retain their selection contracts.
Shared `jido_chat` and IMAP projections delegate to `Zaq.ConnectorConfig.Settings`;
runtime transport consumers can use that shared module without Ecto dependency.
Stored `jido_chat` fields include bot name/user ID, message patterns and ingress
overrides. SMTP and IMAP lookup helpers live in `Zaq.ConnectorConfig`; bridge/listener
normalization remains provider-local in Channels.

`Zaq.Engine.LiveUpdateSettings` owns the `settings["live_updates"]` subtree for
retrieval connectors. The confidential `:manage_live_update_settings` Engine event
runs `ManageLiveUpdateSettings` through validated Action execution and authenticates
the current BO actor. Its `:snapshot` and `:save` operations address an exact connector
ID; policy saves lock the current row and replace only this subtree. Results contain
the ID, normalized policy and opaque lifecycle revisions, never connection settings
or credentials. The `:save_configuration` operation saves ordinary fields and policy
for a persisted native connector in one transaction, requiring the snapshot revision.
Widgets instead compose the existing policy save inside `WidgetConnectorSettings`'s
configuration transaction, retaining widget-specific validation, routing and lifecycle
checks. Invalid fields or policy roll back the whole edit; changed revisions reject
with `:stale_connector`. An unchanged absent policy is not materialized merely by
saving other fields. The BO holds all drafts until the modal's overall Save/Update;
Cancel writes nothing.
Widget settings snapshots include the normalized capability result beside adapter
availability, both derived from one provider lookup. Capability lookup failures
remain distinct from successful results and do not prevent settings from loading.
Ordinary `ChannelConfig.changeset/2` updates preserve the current policy under a
row lock in write preparation, even if a form submits an old settings snapshot.
Only the dedicated policy operation replaces that subtree on existing connectors;
it validates the policy before changing the locked row's settings. Widget lifecycle
revision checks still reject stale widget forms instead of silently replaying them.
The confidential `:resolve_live_update_policy` event requires an identified trusted
execution actor and projects only the policy from the admitted Incoming routing
context. It does not require BO privileges or grant conversation access. Explicit
connector IDs must match the provider and an unarchived retrieval configuration;
configless BO `:web` execution uses defaults. Missing policy fields use defaults,
while malformed stored policies return validation errors. The pure
`Zaq.ConnectorConfig.LiveUpdates` contract includes only answer, reasoning and tool
triggers; status notifications are outside this policy.

Toggle and Archive reuse confidential `:connector_sync_runtime` with exact before/desired
configuration, revision, `phase: :before_persist | :after_persist` and generic command
intent (`:set_enabled | :archive`). Channels alone decides provider transition semantics.
It returns matching target scope with `transition: :confirmed`, runtime complete/pending
and continuation none/after-persist, or `{:error, bounded_reason}`. Engine
validates the envelope and target, not logout/cleanup stages or protocol reasons.

Delete retains Engine's existing archive flow and `:connector_sync_runtime` call.
Engine persists only confirmed transitions with a fresh revision check. Confirmed
runtime-pending leaves disabled/unarchived state available for another caller invocation;
pre-persistence errors preserve enablement so Archive cannot skip cleanup.
After confirmed persistence, an unavailable/malformed continuation reply leaves the
saved configuration with runtime pending, not a fictitious rollback. No database
row lock spans callbacks or RPC.
A successful provider logout cannot be undone if subsequent persistence fails.

Saved-binding startup resolves a fresh enabled, nonarchived snapshot through
confidential `:connector_runtime_context` with the explicit runtime capability.
Bridge startup/restart and Jido's private ensure path share this resolver directly;
they do not self-dispatch another Channels startup command.
Disable confirmation reads scoped revision context through confidential
`:connector_lifecycle` with the explicit trusted capability. Archive executes
its existing Engine entry point directly. Database row locks remain confined to
persistence transactions; NodeRouter does not coordinate these operations.

BO enable/disable uses the existing confidential `:connector_lifecycle` handler
with its explicit trusted capability and `operation: :set_enabled`. The request
contains connector ID, provider, kind, an explicit enabled boolean and the expected
revision. `ConnectorLifecycle.execute/3` requires actor identity, validates scope, archive
state and revision, and owns persistence and runtime synchronization. WhatsApp enablement
requires super-admin authorization established from the authenticated BO session;
the decision travels in trusted execution context (`skip_permissions`), never request
fields. Neither polling nor completion reloads the BO user. Adapter disable preparation
retains this authorization. Existing archive and OAuth entry-point checks are unchanged.
Disable confirmation passes the original confirmed revision to Engine.

For enable, Channels requests an after-persistence continuation before runtime
credential access. The same interpreter handles both directions and Archive.
Channels retains the existing provider disable behavior; Engine does not choose
between stopping, logout or credential clearing. Legacy direct runtime-sync callers
still use the same provider operations without the lifecycle outcome envelope.
No row lock spans runtime calls, and this command does not serialize concurrent
startup against cleanup. BO retains toggle presentation and opens pairing only
after successful enable synchronization.

Action reuse: extend the existing internal lifecycle command and its persistence
helpers, reusing Channels runtime synchronization and adapter preparation. This
adds no separate Action, agent-tool exposure or workflow step.

### Connector credential documents

`Actions.ConfirmLinkedDevice` owns its private atomic completion transaction: trusted
session authorization and actor-derived ownership, attempt UUID validation/idempotence,
connector defaults and encrypted batch provisioning. Repeated attempts verify saved provider/owner/account
and retain later settings. No provider activation occurs inside the transaction.
There is no separate public confirmation-save facade; runtime callers use the
existing trusted completion Action. Credential document contracts remain unchanged.

[`Connect.CredentialDocuments`](../../lib/zaq/engine/connect/credential_documents.ex)
provides atomic namespaced record operations for an encrypted canonical org
`api_key` grant. Engine's synchronous `:credential_document` event requires both
`confidential: true` and explicit trusted `credential_document_runtime: true`.
It executes the runtime-only `CredentialDocument` Action through `Jido.Exec`.
These flags are an internal caller contract. BO, agent tools and workflows must
not expose this primitive.

The request carries `binding: %{channel_config_id: id, credential_id: id}` and
`op: :get | :put | :put_many | :delete | :delete_namespace | :clear | :list_keys`,
with `namespace`, `key` and binary `value` where applicable. The connector's
`settings["credential_document_id"]` must match a grant-bound API-key credential
of the same provider, with disabled personal policy and metadata
`subject: "channel_config:<id>"`. The expected `auth_profile_id` is
`credential_document_v2` for WhatsApp and `credential_document_v1` for other
providers. Runtime sinks supply `expected_provider` to reject provider mismatches.

WhatsApp's canonical encrypted grant contains an independent random index key.
Each durable entry uses one encrypted row in `connect_credential_records` with
credential ID, namespace and keyed digest of the record key. Authenticated
encryption protects the original key and value. A keyed value digest supports
silent identical writes. Connector, credential and grant share locks allow
concurrent reads and writes to distinct records while fencing disablement,
revocation and grant removal. Individual upserts are atomic; batches use a stable
record order and one transaction. Explicit namespace deletion, account clear and
binding provisioning take an exclusive connector lock to order all outstanding
operations. Version 1 WhatsApp development accounts require explicit re-pairing
with a fresh binding. Startup never deletes or converts legacy records.
The record-table rollback refuses while durable rows remain. Stop listeners
before rolling back ZAQ; retain the database and encryption key.

Other providers retain version 1 aggregate encrypted JSON documents and exclusive
connector, credential and grant locks. Their 16 MiB aggregate limit remains.
All records have 1 MiB binary value and 512-byte UTF-8 address limits.
Both paths reject disabled/archived connectors and revoked, expired, absent or
unusable grants. Each changed operation or batch enqueues the existing secret-free
mutation notification in the same transaction; identical writes and absent deletes
are silent. Routed success follows commit. In-process callers composing an outer
transaction own its commit. `put_many` accepts
`records: %{{namespace, key} => binary_value}` and applies the complete batch
atomically. Namespace selection belongs to the adapter.

Missing records return `:error`; unusable credentials, malformed documents and
storage failures return sanitized `{:error, reason}`. The host retains record
encryption and authorization, and the adapter owns protocol serialization. Treat
all document state as private runtime data.

`op: :bind` with `channel_config_id` provisions the association under the connector
lock through canonical Connect configuration/grant persistence. Existing bindings
are revalidated without replacing state or reactivating revoked grants. Linked-device
pairing uses these existing Connect tables directly; see
[Channels](channels.md#linked-device-integration).

Linked-device confirmation accepts the adapter's normalized `account` with
`external_id` and optional `display_name`, plus encoded `credentials`. Engine
persists these fields without interpreting provider identity formats. The connector
name uses `display_name` when available and otherwise the account ID. Provider-specific
`identity`/`records` snapshots are rejected.

Paired retrieval connectors use the trusted `adapter_authentication: true`
option on `ChannelConfig` creation, changesets and provider upsert to supply blank
URL/token placeholders. Provider names and submitted attributes do not grant this
exemption. Confirmation supplies the option directly; BO edits resolve it from the
saved connector's Channels authentication-flow capability, retaining its provider
and kind. Engine validation does not query adapter implementations. Ordinary
retrieval connectors continue to require URL/token fields.

On saved connectors, `ChannelConfig.changeset/3` preserves Engine-owned
`credential_document_id`, `owner_id`, `pairing_attempt` and `account` when settings
are replaced or cleared. Ordinary edits may supply identical values but cannot
introduce or change these reserved fields. Confirmation initializes identity;
credential provisioning writes the binding through its existing trusted operation.
User-owned settings retain replacement semantics. Regression tests cover metadata
omission and tampering, and reads through the original binding after BO settings edits.
WhatsApp creation and ordinary edits persist the RAM-only `storage_mode` setting.
Missing legacy preferences resolve to RAM. Grouped configuration and confirmation
reject unsupported modes before persistence. Runtime context and enablement
revalidate that preference before startup.

Communication Edit forms reject enabled-state changes at validation and persistence.
Operators use the existing Enable/Disable controls, which retain authorization,
confirmation and cleanup ordering. New-config creation and data-source forms retain
their existing behavior. Authentication fields follow the saved connector's capability,
independently of the operator's permission to pair a device.

### Conversations

Channel history grant foundation: `Zaq.Permissions.ChannelHistoryResource` identifies
the channel by provider, connector configuration and external channel ID; threads
use the same permission resource. `ResourcePermission.source_key` distinguishes
manual grants from provider-derived grants so provider removal can preserve an
administrator's manual grant. Generic manual grant replacement/mutation cannot
alter provider rows. History reads use `Permissions.can?/4` on that resource,
including ordinary Person, team and Everyone grants. Reads require an existing Person.
The strategy-managed transcript/read migration is tracked in `zaq-emb`; existing
conversation readers have not all migrated to this grant check yet.

On channel ingress, `IncomingMessageRouter` resolves the author through the
connector-scoped `IdentityResolver`; a valid prefilled channel Person in either
`Incoming` or the event actor cannot substitute for that result. A malformed or
conflicting identity still fails execution validation. BO web chat may supply
its internally trusted session-derived Person. See the ingress trust scope in
[Channels](channels.md); the Event envelope itself is not caller attestation.

Engine `History.CommunicationPolicy` selects history from normalized communication
facts, independently of provider: `:one_to_one` uses Direct, `:room` uses Shared,
and `:recipient_addressed` uses Replicated. Unknown facts remain unsupported;
transport `history_kind` or title hints cannot select policy. Engine also derives
title presentation and capture eligibility. `IncomingMessageRouter` captures supported
facts before admission without a Channels `capture_history` flag. Receive-only
`:receive_incoming_message` events capture supported facts without triggering an
agent response. `:record_delivery_confirmation` takes `%{receipt: receipt,
outgoing: outgoing}` and delegates interpretation to `History.Delivery`; transport
success remains success if history association fails.

Canonical-history storage is being introduced without rewriting existing rows:
`messages.id` stays stable for ratings and private trace artifacts, while new
canonical messages can exist without a legacy `conversation_id`. A provider
message's optional external identity is unique within its provider and trusted
account key (including mailbox/collection when the provider's ID is only unique
there). Source namespaces are opaque, preserved exactly, and limited to 255 bytes;
the encoded provider/connector/namespace account key is stored as text so that the
envelope and JSON escaping cannot truncate a valid namespace. Existing encoded key
bytes and uniqueness semantics remain stable. The absence of a provider ID does not
imply deduplication. A
`Transcript` stores strategy, provider/connector scope, optional parent and the
permission-resource coordinate. Direct and Shared transcripts use explicit
participant history grants; only Replicated transcripts require a Person owner.
`TranscriptMessage` associates one message with one or more transcripts at a
transcript-local position. The Engine-only capture path resolves or creates
strategy targets atomically: Direct and Shared threads use a child transcript
with the same grant resource as their parent. Replicated copies
belong only to this message's
resolved People. Their scope uses Channels' normalized conversation identity,
independently of the latest sender or outbound destination, and remains
connector-specific. Canonical `Message.history_context` stores bounded Person
participant references/roles, identity namespace and presentation hints separately
from execution-private metadata. BO participant summaries include visible recipients;
email titles use the first visible sender Person and trimmed subject, and Telegram
Direct titles use the peer Person. These references are presentation evidence, not
authorization grants. Direct participant grants are seeded once when the parent is
created, not on redelivery or after revocation; manual grants have their own
source and survive a provider-grant removal. Email capture requires a scoped
mailbox/account key, and replays with a changed recipient set or normalized
conversation placement fail rather than backfilling earlier audience or adopting
the persisted placement. The canonical append path serializes placements
by locking the transcript, deduplicates only by verified
provider/connector/source-scope/external-ID identity, and rejects conflicting
replays; absent provider IDs create distinct messages. New capture is rejected
when its connector is disabled or archived, while existing authorized history
remains readable. Capture and append
context must come from trusted internal ingress, not browser input or agent
arguments. When Engine already admitted a user message, capture can attach that
verified, locked message UUID rather than inserting a duplicate; it preserves
legacy conversation, rating and private metadata references, and rejects a
mismatched source. New IMAP admissions record a private source coordinate only
when the enabled connector, mailbox and adapter-stamped sender agree; an
unscoped email conversation cannot itself prove connector or mailbox identity.

Engine admission also records the resolved message author's Person reference in
`Message.history_context["author_person_id"]` and the trusted provider timestamp
in `Message.provider_sent_at`. Ordinary message attributes cannot stamp either
field. Canonical association retains an admitted message's existing author
reference and provider time; a different resolved author is rejected unless the
original reference redirects to that Person through the directory's merge aliases.
Missing historical references are not inferred from conversation ownership.
Message presentation must use persisted provider time (sent time), falling back
to `Message.inserted_at` explicitly as recorded time, never processing time.
`Conversations.MessageAuthor` owns author presentation for scoped message batches.
It resolves names through `People.get_people_by_ids/1`, which batches literal and
retained historical IDs in one query (no query for an empty batch). Existing BO
history projections reuse that directory lookup while retaining their own display
fallbacks. Agent-facing attribution uses the current directory name or
`Unknown author`, never an unverified channel label or conversation owner. Recorded
author references remain stable across merges; presentation does not grant rights.
`Message` exposes virtual `author` and `timestamp` fields on `list_messages/2`;
canonical projections carry the same metadata. `timestamp` is a value plus
`:provider` or `:recorded` provenance. Authorized execution admission and queue
responses include the exact persisted input's presentation without private traces
or execution metadata. `Conversations.list_agent_history/1` is the internal legacy
runtime read, not a new authorization surface. No historical author backfill or
runtime rename-invalidation mechanism is introduced.

This reuse path is wired to supported ingress; older unstamped rows and rows
without an attested audience instead enter restricted legacy snapshots and are
never automatically granted as fresh channel history. An agent admission can
also adopt an earlier passive canonical
message only when its source identity, content, author and transcript scope
match, retaining that message UUID; replaying admission does not mint another
finalization token. For scoped provider IDs, capture and admission share a
transaction-scoped source-key lock, so simultaneous first writes reuse one UUID.
Canonical replay after adoption keeps the persisted user role; a conflicting
author, body, room, strategy or thread fails closed rather than placing a reused
source in a different audience. Neither this writer nor its source lock proves
that arbitrary `Incoming` metadata originated from a channel adapter. Adapter-
stamped nonmentions are captured without agent admission; direct Engine Event
envelopes are not an externally authenticated provider transport.
Reads require an existing Person with a read grant on the transcript's permission
resource for every strategy, and return only bounded
content and primitive attachment descriptors — not private execution metadata or
trace artifacts. Existing owner-scoped conversation reads still follow their
legacy path; a canonical message UUID is not an authorization token. A restricted
legacy transcript keeps original message, rating and trace references and is
readable only by current BO super-admin inspection; no fresh Person grant can
turn it into a channel-history read. Shared membership refresh consumes complete
Channels snapshots under a room-scoped transaction lock; capability and transport
ID validation live in Channels. Refresh never withdraws a separate manual row.
The existing `RefreshChannelHistoryMembership` Action accepts either a transcript
or a Person plus connector, checks a current super-admin again, and is not an
agent tool. Person refresh changes only that Person's grants in existing Shared
rooms of the selected connector; it does not discover new rooms.

The confidential `:channel_history_admin` message-info operation also validates
the exact transcript placement before projecting a completed private answer root.
Its input, answer conversation and Person ownership must agree; inconsistent
links fail closed. Only this explicit super-admin inspection receives private
traces, usage and measurements in the existing presentation shape. Public history
rows stay sanitized and unchanged, and messages without a private answer root
retain the legacy message-based inspection fallback. Lost historical measurements
are not reconstructed.

Normalized add/remove events use provider-supplied room revisions. Durable
per-member fences let unrelated reordered events apply while preventing stale
events or snapshots from restoring removed access. Targeted snapshots fence only
their selected identities. Unversioned snapshots cannot overwrite versioned
evidence; an unversioned baseline needs a versioned snapshot before ordered events
can take over. Mattermost currently declares complete snapshot support, not push
event synchronization; provider event wiring remains separate. Both refresh and
events use the same resource lock and preserve manual grants.

Membership reconciliation changes provider grants and ordered membership evidence,
not runtime lifecycle. Manual grants remain effective after provider removal; no
removal job or Agent broadcast is produced. Previously stored removal-generation
JSON remains inert. `HistoryRuntimeRemovalWorker` only acknowledges valid old queued
jobs without Agent effects; invalid jobs are cancelled. Remove that adapter after
persisted jobs drain. Runtime retirement is local and lazy, driven by Engine's
verified effective-access denial at admission or a protected fresh history read.

Replicated capture seeds an ordinary recipient read grant atomically with each new
copy. Its resource is scoped by provider, connector, conversation and recipient;
ownership determines message associations, not an alternative authorization path.
Redelivery never restores revoked grants. A new conversation has a distinct resource.

Provider reactions use the existing scoped `:rate_message` operation and shared
rating upsert. Trusted Channels ingress supplies the connector, native channel,
source namespace, message ID and actor. Engine validates the active connector and
resolved Person, canonical source identity and exact channel placement. Recording
feedback neither requires nor creates a transcript-read grant. Invalid source,
connector, actor, placement and missing-message failures remain distinguishable.

Confirmed chat sends place persisted assistant
UUIDs into Direct/Shared history only after provider success. Confirmation atomically
binds the provider/account/source-scope/external-ID identity to that same assistant
row using the canonical immutable-source changeset. Duplicate source identities
fail without leaving a partial confirmation; retries retain the original UUID.
Chat receipts inherit the Channels-normalized outgoing source scope when they omit
an explicit namespace and always carry a Channels-normalized string message ID,
preserving chat-local message identities for confirmation and later feedback.
Confirmed IMAP-
bound SMTP replies use actual envelope recipients to place message-local copies;
an execution record alone never proves delivery. Capture failure after provider
success remains reported as `history_capture: :unavailable`, not a failed send.
`HistoryIngress` owns confirmation and association recovery. It commits the canonical
message reference, bounded provider receipt and fixed transcript IDs in private message
metadata together with an Oban job carrying only `message_id`. Replicated deliveries
without an existing answer UUID first prepare canonical content once, without placing
it in a transcript. Confirmed assistant deliveries resolve only actual recipients
as replica owners; the transport sender stays message provenance even if it matches
an existing Person. Immediate association and retries use `associate_confirmation/1`;
they never resolve a new audience or invoke transport delivery. `HistoryDeliveryWorker`
is only its scheduling adapter, not a second delivery lifecycle. PR B's completion
lifecycle must reuse this owner and recovery path.

Confirmation survives association failure, retry exhaustion and Oban pruning.
Conflicting delivery evidence cannot overwrite it. Missing messages cancel retries;
unavailable targets or disabled connectors remain retryable with fixed error categories.
Recovery accepts only canonical message references. Payload-bearing jobs from earlier
iterations of this unlanded stack are unsupported and are not promoted at runtime.
Historical assistant rows without confirmation evidence are not repaired by inference.

`ExecutionRecord` stores Person ownership, a **hash** of the finalization
capability, private trace/tool-result entries, usage and outcome apart from
canonical content. It references the input message and at most one public
answer UUID; only a completed execution may link a public answer, and an answer
cannot be claimed by two executions. No transcript projection joins this table.
The legacy execution metadata and raw trace artifacts remain attached to legacy
messages until the guarded `zaq-emb.15` migration/cutover; this storage slice
does not copy them or change the existing finalization path.

The pure `Zaq.Engine.History.Strategy` contract selects a code-defined Direct,
Shared or Replicated policy from `Zaq.Engine.History.Facts`. The facts require a
trusted connector ID, external conversation ID, resolved actor and an explicit
conversation kind. Strategy selection is provider-independent: `:direct`,
`:channel`, and `:replicated` select Direct, Shared, and Replicated respectively.
Channels owns the verified transport-to-kind mapping. BO/API histories remain on their legacy route until an
explicit policy is defined. Direct and Shared threads require a matching persisted
parent and resolve a separate child; Direct retains participant grants without
provider membership synchronization. Replicated mail targets only
this message's sender and independently evidenced recipients. The strategy
returns target coordinates, required grant/owner hints and context-source
priority, **not** permission or proof of recipient identity. An arbitrary
Event/metadata envelope does not attest these internally normalized facts.
Mention gating remains separate from history selection.

```
Channel adapter or BO chat
  → IncomingMessageRouter resolves routing + execution actor
      → Conversations.admit_incoming/1
          → resolve canonical conversation
          → add_message/2 (role: "user", execution_status: "pending")
      → Agent executes with explicit conversation/user-message references
      → Conversations.finalize_incoming/3
          → success: mark input complete + add assistant message
          → handled failure: mark input failed + retain trace on input
           → Telemetry.record("qa.message.count" / "qa.answer.count")
          → TokenUsageAggregator Oban job (enqueued if model present)
          → TitleGenerator.generate/1 (async Task on first user message)
              → broadcasts {:title_updated, id, title} on "conversation:<id>"
```

### Notifications

```
Caller builds %Notification{} via Notification.build/1
  → Notifications.notify/1
      → filters recipient_channels against enabled ChannelConfig rows
      → NotificationLog.create_log/1         ← creates audit record
      → builds %Outgoing{} for each channel in order
      → Channels.Api handle_event(:deliver_outgoing) via NodeRouter.dispatch/1
          → on success: NotificationLog.transition_status("sent") and return final channel
          → on failure: tries next channel; "failed" if all exhausted
```

### Channel adapter lifecycle

```
IngestionSupervisor.init/1
  → ChannelAdapterLoader.children_for(:ingestion, @adapters, start_fun: :start_link)
      → ChannelConfig.list_enabled_by_kind(:ingestion, providers)
      → starts one child per enabled config

RetrievalSupervisor.init/1
  → ChannelAdapterLoader.children_for(:retrieval, @adapters, start_fun: :connect)
      → starts one child per enabled config

Adapter inbound path:
  External platform → adapter.handle_event/1
    → adapter maps to %Messages.Incoming{}
    → adapter.forward_to_engine/1
    → Agent Pipeline
    → %Messages.Outgoing{} via Outgoing.from_pipeline_result/2
    → Channels.Api handle_event(:deliver_outgoing) via NodeRouter.dispatch/1
```

---

## Background job status

`workflow.schedule_action` creates a standalone tracked Oban job. The requesting
Back Office user owns it and can use the returned `job_id` as `root_job_id`.
Only the owner can replace a pending schedule. The target must be granted to the
originating agent both when the job is scheduled and when it runs. A permanent
authorization denial cancels the job. Schedules created before authorization
was required must be created afresh.

`GetJobStatus` monitors a tracked Oban tree by `root_job_id`. The original
Back Office requester or a current super admin can read the entire tree.
Root metadata, counts and details come from one database snapshot. Counts cover
the root and all descendants. Details show executing jobs first, then ready,
retrying or scheduled jobs, and terminal failures.
Completed successes are omitted unless `include_completed` is set.
Use `next_offset` to see additional details as the live tree changes.

Set `wait_ms` to at most 3,000, within the calling step's timeout. The
Action returns as soon as the tree is terminal or returns the latest snapshot
when the wait expires. `terminal` means every job has finished and no more
children can be added; `successful` also requires every job to have completed.
Terminal trees become eligible for pruning 30 days after the last job finishes.
Ingestion retains execution rows until the durable summary has been reconciled.
Pruning processes whole trees in bounded batches; historical ingestion results
remain available after Oban status expires.

## Modules

### Connect storage (`Zaq.Engine.Connect`)

#### Canonical credential-bound storage (`zaq-jrg.1`)

- `Credential.personal_credential_policy` is `:disabled` (default), `:optional`,
  or `:required`, with database NOT NULL and CHECK constraints. It is independent
  of legacy `user_level`; this storage slice does not enforce runtime policy.
- Canonical grants reuse `resource_type = "connect_credential"` and
  `resource_id = credential_id::text`, derived server-side with explicit non-null
  and equality CHECKs plus the existing credential FK. Native CHECKs validate
  resource types and owner shape. Legacy resource-bound org/user IDs are preserved.
- Person ownership uses only `owner_type = "person"` and non-null `owner_id`;
  canonical org ownership requires NULL `owner_id`. No duplicate identity columns,
  Person FK, conditional-reference triggers or guard rows exist. Credential deletion
  retains its existing cascade.
- Partial unique indexes reserve one canonical slot per credential/Person and
  one per credential/org (org has NULL owner ID), across active, expired and revoked
  statuses. Reconnection updates the retained row. Uniqueness is not provider-wide.
- `Grant.credential_changeset/3` derives credential ID, provider, auth kind, request
  format, scopes, JWT issuer/key ID/subject and resource pair from trusted configuration.
  The Engine entry point
  `Connect.change_credential_grant/3` also strictly encrypts changed secrets before
  persistence and checks the literal Person ID currently exists with active status
  on creation/update. It never follows merged aliases. These are internal storage
  changesets, not authenticated Person APIs. Atomic management uses the separate
  mutation boundary below. Authenticated self-service composes `PeopleAuth`,
  `PeoplePermissions` and the Connect management context at `PeopleAuthGateway`.
- Legacy issue/list/filter-based resolve stays resource-bound. Scheduled refresh includes
  canonical OAuth grants through the shared safe refresh boundary (`zaq-jrg.7`). AI
  provider credentials now associate to and resolve canonical rows through the System
  boundary; Data Source and MCP consumers remain legacy until their own integrations.
  No fallback from configuration secrets or legacy AI resource grants occurs at runtime.
  See [System configuration](system-config.md#connect-backed-ai-credentials) for the
  migration, explicit no-auth and rollback contract.
- Migration rollback locks the tables and refuses while canonical grants (including
  revoked/expired rows) or nondefault policy/secret-binding configuration exist.
  Operators must explicitly reconcile that data before rollback; it never silently
  drops Person identity or grant-owned secrets.

**Accepted lifetime limitation:** the current-record check does not coordinate
concurrent Person deletion/merge. Orphan grants and encrypted secrets can remain;
synchronous erasure is not guaranteed. Person IDs must not be reused operationally.
The authoritative approved storage decision is recorded in Beadwork epic `zaq-jrg`
and prerequisite `zaq-jrg.1` (2026-09-14).

#### Person lifetime and secret reconciliation (`zaq-jrg.8`)

`People.delete_person/1`, bulk deletion and the existing `PersonMerger` transaction
orchestrate `Connect.PersonLifecycle` before removing People. Accounts never queries
secret payloads. Single deletion still returns the deleted Person; bulk deletion
retains the deleted-count/failed-ID summary, including repeated historical aliases.
The whole bulk group acquires Connect locks once rather than per-Person lock passes.
The merger uses a protected People deletion operation after group-wide cleanup.

For each canonical credential, a survivor slot wins **in every status**, including
revoked and expired; losing rows and their encrypted material are deleted. With no
survivor slot, the lowest persisted loser ID's row transfers by changing only ownership
(and Ecto's update timestamp). Remaining losers are removed. Survivor-only rows are
untouched. No secret columns are loaded, decrypted, overwritten or re-encrypted.
Inactive survivors may retain transferred material; the resolver still rejects their use.
Existing canonical ownership CHECKs/unique indexes apply; legacy Person resource grants
remain prohibited. No new migration, Person FK, duplicate ownership column, trigger or
coordination row is introduced.

Lock order is Accounts' existing identity advisory lock, its Person/relationship locks,
then all discovered credential IDs ascending, grant IDs ascending, and OAuth attempt
IDs ascending. Canonical mutations/refresh/callbacks acquire credential locks first
and never acquire the Accounts advisory or Person locks. Merge and bulk deletion take
one group-wide Connect pass. Newly appearing credentials/rows outside that snapshot can
still leave the explicitly accepted concurrent orphan; no all-isolation erasure claim
is made. Person IDs **must never be reused** operationally.

All attempts for original participants, including the survivor, are deleted rather
than rebound to aliases. This includes claimed attempts currently exchanging with the
provider. Callback validation now requires the persisted attempt still exists under
the credential lock, both before HTTP and final save. A late callback or refresh cannot
overwrite transferred/deleted state. Remote provider operations already in flight
cannot be undone; a cancelled OAuth flow requires a fresh authorization attempt.

Grant identity is captured before mutation. Deletion emits `.3` `grant_deleted` jobs;
transfer emits old-owner `grant_deleted` and new-owner `grant_created` dependencies.
Collision also emits `grant_replaced` for the unchanged survivor slot to invalidate
that dependency later. Thus the survivor is notified even when it previously used
global fallback. Event kinds are dependency signals: consumers must re-read current
state. Every event has its own UUID and the existing eight-key secret-free allowlist.
Identity writes, grant changes, cancellation and jobs roll back together on failure.

`PersonLifecycle.reconcile/1` performs one deterministic ID-keyset page, default **100
grants plus 100 attempts**, with a hard per-kind limit of 500. Trusted callers may pass
`limit:`, `now:` and `after: %{grant_id: integer, attempt_id: string}`; the result contains
`grants_deleted`, `attempts_deleted` and an internal continuation cursor. Restarting
without a cursor is idempotent. It selects canonical Person grants whose **literal**
People row is missing, rechecks after locking, and deletes whole encrypted rows. It
does not follow aliases, remove inactive owners' retained grants, or touch legacy
org/user rows. Attempts are eligible when expired (`expires_at <= cutoff`) or
Person-owned with a missing literal owner. New global candidates with NULL
credential ID are included only when expired. Nonexpired claims stay until expiry;
claiming already clears encrypted material. Healthy in-flight exchanges survive
maintenance, while identity cancellation still removes claims immediately.

`SecretReconciliationWorker` runs every five minutes via the existing database-leader
`DynamicCron` plugin, with one outstanding unique worker job across pending/executing/
retry states, three attempts, and the dedicated **`connect_maintenance: 1`** consumed
queue on every dev/production role. It processes exactly one page, never recursively
enqueues continuation jobs, and the next scheduled run starts at the earliest remaining
eligible rows. Large backlogs drain over successive runs; this is not an immediate TTL
or bounded wall-clock erasure guarantee. Maintenance does not depend on `channels`
consumption or the deliberately unconsumed `connect_credential_notifications` queue.

Domain telemetry `[:zaq, :connect, :secret_reconciliation]` includes only deletion
counts, monotonic duration and a fixed outcome. Cursor/owner/config/grant IDs, raw
structs, metadata and secret values are excluded. Worker errors are fixed safe atoms.
Actual Agent invalidation/fanout, notification activation/replay policy and trusted
Person transport/session integration remain later delivery gates; `.9` validates the
combined foundation. Current `.4` resolver and `.5` management already reject stale
literal identities without alias normalization or global fallback.

#### Canonical mutations (`zaq-jrg.2`)

`Zaq.Engine.Connect.Mutations` owns the transaction boundary. `Connect` delegates:

- `save_credential_configuration(credential_or_id_or_nil, attrs, global \\ :keep, opts \\ [])`
  creates (`nil`) or reloads/updates configuration atomically with its global slot.
  `global` is `:keep`, `:remove`, or `{:replace, material}`. Removal is idempotent and
  valid only when the resulting policy is required. Disabled/optional policies require
  a locally usable canonical global grant; required permits absence or an unusable
  retained slot. Failure rolls back configuration, grant writes and notification jobs
  together.
- `replace_credential_grant(credential_or_id, owner, material, opts \\ [])` replaces
  the complete material, retains an existing slot ID and reactivates it. Optional
  material omitted from replacement is cleared, not inherited. Config fields omitted
  from save retain their values; explicit blank/nil/masked secret submissions reject.
  Non-null configuration fields `user_level` and `scopes` reject explicit nil before
  persistence; `false` and an empty scope list remain valid.
- `revoke_credential_grant(credential_or_id, owner)` clears secrets, cached expiry
  and metadata while retaining the revoked row. It does not require usable auth.
- `remove_credential_grant(credential_or_id, owner)` deletes the row, restoring
  absence semantics. Repeated cleanup of an absent slot succeeds.

Owners are explicit `:org` or `{:person, positive_integer_id}`. These are **trusted
internal APIs**, not browser-authenticated operations. Replacement checks the literal
current active Person without aliases. Cleanup permits missing/inactive People.
The accepted concurrent Person deletion/orphan risk above remains.

Every mutation reloads and locks the credential before locking the canonical owner
slot; the credential lock serializes absent slots too. Existing partial uniqueness
constraints remain the final defense. Policy-only changes preserve Person rows.
Changes to provider/auth kind/request format/scopes/JWT settings/OAuth client settings
or metadata reject while active canonical grants remain, except a global slot being
atomically replaced or removed. Revoke/remove incompatible Person grants first. Inactive rows
retain their original auth fields and are never reinterpreted under the new kind.
Legacy APIs retain their contracts and do not participate in this locking protocol.

Usability checks active status, derived configuration compatibility, required decrypted
material and local grant expiry (strictly later than `opts[:now]`, default UTC now).
API keys/access tokens must be nonblank; JWT material must decode as an RSA or EC
private PEM key with issuer/key ID. This does not verify provider acceptance. Corrupt
required ciphertext is unusable. OAuth accepts pre-obtained access material only;
  OAuth setup/finalization uses transient encrypted attempts (`zaq-jrg.6`, below),
  without incomplete credential rows or setup-state columns. Required-to-optional
  still fails until global material is supplied.

Replies are `{:ok, map}` with only credential ID, policy and optional global grant
summary for saves; grant summaries contain credential ID, grant ID and status.
Cleanup uses `"absent"` and a nil grant ID if already absent. Errors are fixed atoms
(`:invalid_configuration`, `:invalid_material`, `:invalid_instruction`, `:invalid_owner`,
`:person_unavailable`, `:not_found`, `:global_grant_unusable`,
`:incompatible_live_grants`, `:encryption_failed`, `:cleanup_failed`). No decrypted
schema, changeset or submitted params leave this boundary. Nested Repo transactions
compose: outer rollback undoes successful mutations; an inner failure aborts the outer
transaction. Secret-free notification jobs now commit with the writes (`zaq-jrg.3`).

#### Durable mutation notifications (`zaq-jrg.3`)

`Zaq.Engine.Connect.MutationEvents.persist/2` owns changeset persistence plus Oban
enqueue in the same `Zaq.Repo` transaction. `delete/1` reloads and locks the record
before capturing its identity and deleting it. Canonical and legacy credential
create/update/delete, grant issue/replace/revoke/remove, and shared token-cache/refresh
persistence use this boundary. Raw changeset construction alone is not a mutation API;
future OAuth and lifecycle writers must use this boundary rather than write directly.
Outer/nested rollback removes jobs too; enqueue failure aborts the mutation. Legacy
mutation errors retain their existing shapes, with an additional fixed
`:mutation_event_enqueue_failed` error. Canonical replies remain sanitized.

Version 1 jobs carry exactly these JSON keys:

| Key | Value |
| --- | --- |
| `version` | `1` |
| `event_id` | UUID, retained across delivery retries |
| `credential_id` | integer credential ID |
| `grant_id` | integer grant ID, or null for a configuration event |
| `owner_type` | `org`, `user`, `person`, or null for configuration |
| `owner_id` | integer owner ID or null (legacy nullable user/explicit org IDs retained) |
| `kind` | `credential_created`, `credential_updated`, `credential_deleted`, `grant_created`, `grant_replaced`, `grant_revoked`, `grant_deleted`, `grant_tokens_updated` |
| `occurred_at` | UTC ISO-8601 timestamp |

There is no artificial monotonic revision. No secret, provider payload, metadata,
raw schema, resource label or client-supplied event attribute is copied. Configuration
events cover every scope for that credential, including grants removed by cascading
credential deletion; those do not need individual grant events. Grant deletions retain
the persisted owner/grant IDs in the event. Empty changeset updates and absent-slot
cleanup enqueue nothing; replacements and forced secret erasure remain observable.
Delegated configuration saves emit one credential event and, when replaced, one grant
event, rather than duplicate credential notifications.

`MutationEventWorker` consumes queue **`connect_credential_notifications`** at concurrency
one, with three attempts and Oban's default jittered exponential backoff. Test
configuration remains manual because inline execution would dispatch before commit.

`MutationEvents.deliver/2` validates the complete payload, builds the existing synchronous
`:connect_credential_mutated` Agent event, and calls `NodeRouter.dispatch_all/1`. NodeRouter
discovers every currently connected Agent-role owner, applies a 30-second bound to each
remote RPC, and returns one acknowledgment per target. Zero targets, failed discovery,
lost acknowledgments, partial application failures, unexpected responses, exceptions,
exits, and throws all become fixed delivery errors so Oban retries the original job.
The Agent receiver validates again and synchronously calls its local `ServerManager`;
only acknowledgment after local admission fencing and stop/drain application is success.

Delivery remains at-least-once: duplicate and reordered notifications safely reapply
state-independent invalidation. The synchronous ServerManager mailbox orders delivered
invalidation against startup and dependency registration. Mutation-commit-to-processing
latency is accepted, and already-issued provider calls cannot be recalled.

Discarded jobs remain visible in `oban_jobs` with their safe fixed errors. Operators inspect
and replay them in a remote console using existing Oban APIs:

```elixir
import Ecto.Query

jobs =
  Zaq.Repo.all(
    from j in Oban.Job,
      where: j.queue == "connect_credential_notifications" and j.state == "discarded"
  )

Enum.each(jobs, &Oban.retry_job/1)
```

Confirm Agent-node discovery/connectivity before replay. Fanout covers discovered nodes
only; it does not guarantee delivery to an undiscovered or partitioned owner. There is no
bounded stale-authentication guarantee during those gaps or after exhausted retries.
Infrastructure issue #775 owns authoritative membership, partition admission policy, and
recovery before a node resumes service; it must use replay or service-specific state reset,
not heartbeat presence alone.

#### Privileged runtime credential resolution (`zaq-jrg.4`)

`Connect.resolve_credential(credential_or_id, trusted_actor, opts \\ [])` delegates
to `Connect.CredentialResolver`. IDs may be positive integers or numeric strings;
schema inputs supply only their ID and are always reloaded. This is a **trusted
runtime capability**, not a Person read API, general public Engine action or
authentication adapter. Agent cold starts use the explicit synchronous
`:resolve_ai_runtime_credential` action with a persisted AI-provider configuration ID,
a validated trusted actor and `confidential: true`. Engine loads and projects the
provider configuration before canonical resolution. Generic internal invocation remains
trusted infrastructure and must not be exposed to browser input.

`ActorNormalizer.person_id/1` supplies canonical nested and legacy flat ID compatibility,
not authentication. Every supplied non-null nested/flat claim must be valid and agree.
Malformed actor values, conflicting claims, direct Person structs, and IDs with no
literal current active Person return `:person_unavailable` **before policy selection**,
even when disabled. Merge aliases never reidentify the owner. Nil, absent/null Person
fields and genuine BO/system actors select org intentionally in this privileged API;
they still do not authorize `PersonCredentials` management.

| Actor / policy | Selected slot |
| --- | --- |
| Active Person / disabled | Org; ignore all personal state |
| Active Person / optional | Personal row if present in any status; otherwise org |
| Active Person / required | Personal row; absence is `:personal_credential_required` regardless of org |
| Non-Person / any policy | Org; absence is `:global_credential_missing` |

Only exact canonical `connect_credential` resource/credential coordinates and exact
org/null or person/ID ownership participate. Selection happens before usability.
Revoked, expired, corrupt or incompatible selected rows are never treated as absent,
and **no selected failure triggers fallback**. Legacy resource grants and configuration
API/private keys are never material sources. Configuration-secret columns are excluded
from the resolver's configuration projection.

Success is `{:ok, %Connect.ResolvedCredential{}}`: credential/grant/owner IDs, string
auth kind/request format, the earliest local configuration/selected-grant expiry,
ephemeral `authentication`, and optional
selected-grant `account_id`/`account_name` metadata (strings, at most 255 bytes). No
configuration or other owner's metadata is copied. Inspection exposes only dependency
IDs/auth kind; no JSON encoder or Ecto schema is provided. Never log extracted auth,
persist this result, or put it into public/observable events or DTOs. The confidential
runtime action is the sole cross-role transport and is excluded from broadcasts.

| Auth kind | Exact generic `authentication` shape and semantics |
| --- | --- |
| `api_key` | `%{api_key: literal_string}`; nonblank, nonmasked decrypted grant key |
| `oauth2` | `%{access_token: literal_string}` only; no refresh token/client secret |
| `jwt_bearer` | `%{private_key: pem, issuer: string, key_id: string, subject: string_or_nil, scopes: list, auth_profile_id: string}`; RSA/EC private PEM; service-account profile, with subject required for delegated profile |

`request_format` is `"bearer"` (consumer applies Bearer formatting) or `"raw"`
(literal value). JWT returns signing material, not a minted assertion. There are no
ReqLLM options, Agent dependencies, provider authentication probes, or HTTP header
construction here. Loaded `enc:`-prefixed strings are consumed literally, never
decrypted twice. Provider acceptance and JWT signing belong to later consumers.

Errors are exactly `{:error, %{credential_id: normalized_id_or_nil, reason: atom}}`.
Reasons are `:person_unavailable`, `:personal_credential_required`,
`:global_credential_missing`, `:credential_revoked`, `:credential_expired`,
`:credential_unavailable`, `:credential_refresh_busy`, or `:credential_refresh_failed`.
They contain no submitted values, provider bodies, secrets or global availability in
personal failures. Revocation is terminal. Configuration/grant datetime expiry uses
strictly greater than `opts[:now]`; nil means no local deadline. Configuration expiry
is terminal; OAuth grant expiry/expired status may recover through shared refresh.
Wrong auth/config fields, invalid JWT material and unreadable required ciphertext are
unavailable. Missing refresh material on expired OAuth returns expired. Busy/provider
failure is safe and distinct; there are no in-call retries.

**Concurrency/linearization:** local work locks credential before selected grant and
checks literal identity again. OAuth uses `Connect.prepare_grant_for_use/2` once,
outside locks, with the existing raw ciphertext-inclusive refresh fingerprint as an
expected selection guard. Refresh checks it before cached use and again before claim.
After preparation the resolver reacquires locks, checks raw configuration, pinned slot,
current selection/identity and prepared material; unchanged cached material also checks
the raw grant/config fingerprint so unreadable nil values cannot hide replacement.
Configuration/grant expiry checks evaluate the clock after acquiring selection locks;
OAuth final validation evaluates it again after reacquiring locks. `now:` accepts a
fixed DateTime or a zero-argument clock; fixed timestamps stay
constant, whereas the default production clock and function overrides advance. Token
`expires_in` conversion uses the same clock seam after the provider responds.
Refresh's own claim fingerprint guards external work through persistence. Known stale
results reject rather than fallback. The final locked read/identity check is the
linearization point, not future consumer/server creation. Person deletion after that
check, later mutation and the server-create-versus-invalidation race remain outside
this resolver slice. `.8` supplies lifecycle cleanup above; `.9` is the remaining
comprehensive foundation review/validation gate.

#### Claimed OAuth refresh (`zaq-jrg.7`)

`Connect.refresh_grant(grant, opts \\ [])` reloads the persisted grant and configuration,
then coordinates canonical org/Person and legacy org/user resource grants through
`Connect.Refresh`. It reuses `OAuth.refresh_token_payload/3` and the existing Channels
provider fallback. Secret-bearing dispatch sets `confidential: true`. Generic provider
HTTP disables automatic retries, with 15-second receive and 5-second connect timeouts.
Provider errors, exceptions and malformed replies are sanitized before returning.
HTTP refresh failures retain the status and an allowlisted OAuth error code (for
example `refresh_token_reused`) for worker diagnostics. Raw provider bodies, messages,
parameters and unknown codes are discarded.
Canonical refresh always uses that existing generic token transport. When no
`token_url` is configured, Connect asks Channels for the existing provider profile's
token endpoint through `:data_source_oauth_token_endpoint`; only the URL crosses back.
It never delegates canonical token HTTP to a dependency helper with environment
credential defaults. Catalog fallback requires a nonempty bound client secret and
fails closed otherwise. An explicitly configured `token_url` retains generic
public-client support, omitting an absent secret. Refresh never needs a callback
redirect. Legacy org/user refresh retains its channel and ambient fallback behavior.

Migration `20260914120057_add_connect_grant_refresh_claim.exs` adds only
`refresh_claim` (UUID) and `refresh_claim_until` (UTC timestamp) to existing grants.
A short transaction locks configuration before grant and claims a **120-second lease**.
The claim commits before external IO; calling refresh inside an enclosing transaction
returns `:refresh_requires_committed_state`. A contender returns `:refresh_busy` without
HTTP or in-call retries. Failure retains the lease as bounded cooldown; process death
needs no cleanup worker to recover. The next caller can reclaim at the TTL boundary.
An old holder can remain in external IO after expiry, but cannot persist over a new
claim. Remote token rotation followed by process death can require reconnect if the
provider has invalidated the only stored refresh token; local leases cannot undo that.

Before HTTP and again before save, local transactions reload both records and compare
a deterministic fingerprint of **raw stored grant and configuration**, including
ciphertext, status, ownership, auth fields, policy and claim. No timestamp revision or
provider-wide locking is used. Revoke, removal, replacement, OAuth reauthorization and
configuration changes defeat the in-flight response. Person ownership checks the literal
current `status == "active"` record at both boundaries, without aliases. Missing or
inactive People never cause global fallback. Deletion after the final identity check
remains the accepted no-Person-FK/no-trigger race; lifecycle reconciliation is `.8`.

Canonical persistence uses the internal `Mutations.persist_refreshed_grant/4` writer
only after the claimed-refresh checks, with `MutationEvents` enqueue in that same
transaction. Tokens are freshly encrypted, omitted refresh tokens are retained from
the checked current row, and supplied tokens rotate. Provider scopes/metadata cannot
rewrite canonical configuration. The OAuth provider function consumes loaded plaintext
literally; an `enc:` prefix is never permission to decrypt a token a second time.
Legacy direct `update_grant_token_cache/2` reloads/checks status and grant material;
canonical use rejects with `:canonical_refresh_required`, preventing an unclaimed
cache writer from bypassing the refresh protocol. Enqueue failure rolls back tokens.

**Resolver `.4` integration:** after independently validating Person identity and
selecting policy/grant, call `Connect.prepare_grant_for_use(selected_oauth_grant, opts)`.
This internal API returns `{:ok, loaded_grant}` with runtime secrets, not a transport
DTO. It reloads identity/configuration and refreshes at or within the default 60-second
skew (`:refresh_window_seconds`). Future/no-expiry usable access tokens avoid HTTP.
Expired status or access-token expiry may recover with valid refresh material; revoked
is terminal. Missing refresh material returns `:authentication_required`. Other fixed
errors include `:not_found`, `:person_unavailable`, `:stale_grant`, `:refresh_failed`,
sanitized `{:oauth_refresh_failed, status}` tuples, `:invalid_refresh_response`,
`:encryption_failed`, and `:mutation_event_enqueue_failed`.
Busy/provider failures are retryable with bounded caller backoff, never a fallback
signal. `refresh_grant/2` is explicit refresh even for a future/no-expiry token.

The existing scheduler includes active/expired OAuth rows with stored refresh material
and expiry within its window. `GrantRefreshWorker.perform/2` carries runtime opts;
`perform/1` is the Oban entry point. Jobs retain a maximum of three attempts, with
120 seconds added to Oban's normal backoff so retries outlast the claim cooldown.
Both direct and scheduled refresh use the same lease. `:now` and `config:` are per-call
clock/runtime seams; no process-global config mutation is required. This slice does
not itself select policy, run `.8` cleanup, or activate consumers; the `.4` resolver
above now supplies canonical runtime selection.

#### Authenticated Person credential management

See [personal grant sequences](personal-grant-sequences.md) for module-by-module
creation, OAuth refresh, Person merge and Person removal flows, including transaction
and provider-network boundaries.

`Zaq.Engine.PeopleCredentials` composes the existing `PeopleAuth` bearer/session
boundary, `PeoplePermissions`, and the Connect-domain `PersonCredentials` operations.
Reads require `access_profile`; mutations and OAuth start/reconnect additionally
require `manage_credentials`. The latter is an explicit Everyone/team capability and
is not granted automatically. Submitted Person/owner IDs never select authority.

Credential requests use the fixed confidential `PeopleAuthGateway` operations. A
loaded Person struct remains a domain argument, **not authentication or an unforgeable
capability**. `ActorNormalizer` only normalizes runtime identity; actor maps, BO Users,
nil and machine flags cannot authorize management. The authenticated Person is
reloaded by literal ID and must currently exist and be active;
merge aliases are never followed. Every write rechecks after acquiring the credential
lock. The accepted post-check concurrent deletion/orphan limitation still applies.

| Function | Contract |
| --- | --- |
| `list_available(authenticated_person)` | Eligible grant-owned `:optional`/`:required` configurations, ordered by name/ID, with only the caller's own status. Legacy `user_level` does not affect eligibility. |
| `get_own_status(authenticated_person, credential_id)` | Eligible definition with own slot status, or a known retained own grant after disabling/changing binding. Unknown/ineligible-without-own-grant IDs return `:not_found`. |
| `put_own_authentication(authenticated_person, credential_id, material, opts \\ [])` | Complete API-key/JWT replacement through canonical mutations. Requires current grant binding and optional/required policy. OAuth material is not accepted here; use the one-use start/callback lifecycle below. |
| `revoke_own_grant(authenticated_person, credential_id)` | Clears own material, expiration and metadata; retains a revoked row. Absent slots stay absent. |
| `remove_own_grant(authenticated_person, credential_id)` | Deletes own slot and restores absence semantics. Repeated removal succeeds. |

Credential IDs are positive integers, not schema/grant references or ownership input.
Cleanup permits retained disabled configurations and is idempotent when the own slot
is already absent, even after policy/binding changes. It returns no configuration
details and never touches another Person, canonical org, or legacy org/user slot.
Missing configurations return `:not_found`; cleanup still requires an active Person.
Revocation retains an explicit denial slot for later optional-policy resolution;
removal permits later absence/fallback semantics. No resolver is implemented here.

Read success is `{:ok, summary}` or `{:ok, [summary]}`. Each summary has exactly
`credential_id`, `name`, `provider`, `auth_kind`, `personal_credential_policy`, `status`,
`expires_at`. Status is `"absent"`, `"active"`, `"expired"`, or `"revoked"`; an active
row whose expiration is not in the future reports expired. This is lifecycle status,
not provider verification, secret usability, or runtime resolution. Read queries select
only these fields and the caller's own slot; they do not load global grants or secrets.
No account metadata is approved in this slice, so **all metadata is omitted**.
`Connect.get_credential_grant_status(credential_or_id, owner, opts \\ [])` reuses the
same projection for a trusted explicit `:org` or `{:person, id}` administrative read.
It is not exposed through People dispatch and performs no caller authorization; future
BO integration must retain its NodeRouter and BO authorization boundaries.

Write success is exactly `{:ok, %{credential_id: id, status: status}}`; no grant IDs,
submitted values or secrets are returned. API-key material permits `api_key` and
`expires_at`; JWT permits `private_key` and `expires_at`. Canonical mutation validation
rejects unknown/duplicate keys and malformed values with `:invalid_material`.
Provider, scopes, issuer, key ID, subject, OAuth client settings, resource coordinates,
credential/grant/owner IDs and metadata cannot be supplied in material. Encryption
failure is `:encryption_failed`; canonical cleanup failures remain `:cleanup_failed`.
Errors are fixed atoms, never secret-bearing changesets or params. Trusted `opts`
carry the existing encryption-config/time seam, not client attributes. Nested rollback
undoes both slot writes and `.3` notification jobs.

Legacy `Connect.issue_grant/1` and `OAuth.build_authorize_url/2` explicitly reject
Person ownership (atom/string keys, including ambiguous maps) with
`:person_management_required`. The legacy callback rejects old signed Person-owned
state before exchanging any code. Existing generic Engine actions inherit these
checks through real context calls. Org/user behavior is preserved. Other generic
admin/runtime Connect CRUD, token-cache and resolver functions remain privileged
internal operations; none is exposed as a Person action. Person OAuth uses the
one-use trusted attempts below, never the legacy context path.

#### Device sign-in protocol (`zaq-p8t`)

Device-capable OAuth profiles use the separate pure
`Zaq.Engine.Connect.OAuth.Device.Behaviour` contract and static Device registry.
Implementations construct initiation/poll/exchange requests and interpret provider
responses, including timing. They do not execute HTTP or own state or grants.
Codex's device poll returns an authorization code and verifier for a final exchange
against its device callback; it is not the standard RFC 8628 token polling grant.
Codex HTTP 403/404 mean pending. Its initial interval comes from the response
(including string intervals), with a five-second default and 15-minute deadline.

`OAuth.Binding` only coordinates owner-domain APIs for identity/configuration binding
and canonical grant completion. `PeopleCredentials.Authorization` shares the
credential-management permission requirement between the authenticated gateway and
deferred completion, reusing Accounts' session revalidation. Accounts also owns the
active literal-identity lookup (`People.get_active_literal_person/1`); no merge aliases
are followed. `Mutations.prepare_person_oauth_configuration/1` and
`validate_oauth_configuration/1` require a caller transaction and retain credential
locks; their secret-bearing configuration results never cross transport boundaries.
`Credential` owns personal eligibility and explicit allowlisted candidate projection/
restoration. `OAuth` owns token-material projection. Each attempt module owns its
row locking, existence, deadline and lifecycle checks after identity/configuration
validation, maintaining Person/session → credential → attempt lock order. Binding
never queries these schemas or reconstructs their records. Authorization-code attempts
retain their irreversible pre-exchange claim and PKCE checks; device polling must not
use that claim protocol.

`DeviceAttempts` stores a separate encrypted `DeviceAttempt`, bound to its initiating
Person session (or trusted org setup), credential fingerprint, provider and deadline.
It implements the higher-level `Zaq.SignIn` begin/observe/cancel contract, projecting
verification challenges and credential completion without changing the OAuth HTTP
behaviour. Existing global and authenticated Person events retain their authorization
and actor/session-derived ownership. BO consumers share `DeviceSignInPolling` for
private async admission/timers and `DesignSystem.DeviceSignIn` for presentation with
Channels sign-in; protocol workers, storage and durable completion remain separate.
OAuth modal dismissal detaches presentation, not the provider worker.
One temporary `DeviceWorker` under the Engine's `DeviceSupervisor` drives HTTP and
timers. Provider-normalized intervals/slowdown feed the worker; no provider names,
endpoints or error codes enter its scheduling logic. There is one in-flight poll per
worker. HTTP has bounded timeouts, redirects and automatic retries disabled, and runs
outside database transactions. Approval uses shared binding validation and canonical
mutations; grant persistence and terminal success commit atomically. Cancellation or
configuration/session invalidation prevents late completion. Terminal writes force
all device/candidate/user-code ciphertext columns to SQL NULL.

Initiation has a separate `initializing` state with a 30-second deadline. Status
reads during provider IO preserve that state and expose no code or verification
URL. Worker attachment atomically changes it to `pending`; cancellation and
initialization expiry reject late instructions or attachment. Existing pending
rows retain their original worker semantics. Expired initialization is included
in the same bounded cleanup even after provider instructions have been stored.

Workers are `restart: :temporary`: no Oban polling, recovery job or replacement worker
resumes an interrupted attempt. The stored PID identifies the original process/node
incarnation. Status checks report `interrupted` after confirmed worker death, but a
remote-node timeout reports `:unavailable` rather than declaring it dead or replacing
it. Browser disconnects do not cancel the worker. Reopening the modal observes the
same owner/session's latest attempt; success remains visible after worker shutdown.
Connect's existing maintenance worker performs bounded expired-device-row cleanup.
Person merge/deletion cancels both kinds of attempts under the existing lock order.

BO and People LiveViews share one generation-checked observation timer. Reopening
the same attempt retains the timer; switching, cancellation and terminal status
cancel it, and already queued stale ticks cannot reschedule. A missing attempt
ends observation, clears displayed instructions and enables explicit restart.
Transient transport unavailability remains retryable. The UI's `unavailable`
presentation is not a persisted attempt state.

Person operations through confidential `:people_auth` are
`:start_self_credential_device`, `:self_credential_device_status`,
`:self_credential_device_current` and `:cancel_self_credential_device`.
All require authenticated profile/credential-management permissions. Current/status/
cancel derive ownership and initiating session from the bearer; another Person or
session cannot observe the code. Start also checks the AI association allowlist.
Trusted BO admin operations use confidential `:connect_device` with `op: :start`
(`credential_id`, `attrs`), `:status`/`:cancel` (`attempt_id`), or `:current`
(`credential_id`). These are domain operations, not agent tools or generic invoke APIs.
Start/status DTOs allow only attempt ID/status/expiry, pending verification URL/user
code, and the completed credential ID. Protocol material, tokens, candidates and
worker identity never cross these transports. OAuth summaries additionally expose a
boolean `device_code_supported`, not profile metadata or implementation modules.

#### One-use OAuth and canonical admin setup (`zaq-jrg.6`)

The trusted backend API is:

- `PeopleAuthGateway.dispatch/2` operations `:start_self_credential_oauth` and
  `:reconnect_self_credential_oauth`, carrying the existing bearer and credential ID;
  these authenticate and authorize before preparing a session-bound attempt.
- `OAuthAttempts.start_global_configuration(credential_or_id_or_nil, attrs, opts \\ [])`
  is **explicit trusted admin setup**, not Person authority or browser attributes.
- `OAuthAttempts.finalize_callback(provider, params, opts \\ [])` accepts signed opaque
  state and an authorization code; callback identity comes entirely from the attempt.

Starts return only `{:ok, %{authorize_url: url}}`; finalization returns only
`{:ok, %{credential_id: id, status: "active"}}`. Fixed errors include `:unauthorized`,
`:not_found`, `:invalid_configuration`, `:incompatible_live_grants`, `:encryption_failed`,
`:oauth_failed`, `:invalid_attempt` and `:transaction_not_allowed`. Provider errors,
exception messages, token payloads and changesets never appear in these responses.
Self-service start/reconnect authenticate the bearer and persist the initiating
session ID, never its bearer or digest. Callback completion revalidates the session,
literal active Person and both required permissions before replacing authentication.
There is no sessionless Person start API. OAuth requires `auth_kind: "oauth2"`,
grant-owned secrets and optional/required policy. There is still no Person start route,
or UI in this foundation slice; the existing Engine gateway is the supported backend boundary.

**Admin setup decision:** the immutable candidate is encrypted only in the transient
attempt; no incomplete credential is created or modified. This is the smallest setup
path compatible with `.2`: after exchange, `Mutations.save_credential_configuration/4`
atomically creates/updates the complete candidate and replaces its canonical org grant.
Disabled/optional configurations always require a usable global grant at persistence;
required still permits ordinary configuration save without one. Admin setup validation
uses `Mutations.prepare_oauth_configuration/2`, an internal secret-bearing return used
only for encrypted staging, not a transport DTO. Config changes incompatible with live
Person grants reject before start and are checked again by canonical save at completion.
Failed setup leaves the existing credential/global grant unchanged, or creates neither.

Canonical OAuth configuration retains the existing credential fields and metadata
(`authorize_url`, `token_url`, `auth_profile`, `pkce`, and allowlisted `authorize_params`:
`prompt`, `access_type`, `include_granted_scopes`, `login_hint`, `audience`). Client ID,
client secret and scopes belong in their existing credential fields. `auth_profile`
selects a stable ID from `Zaq.Engine.Connect.OAuth.Registry`; missing selection resolves
to Standard OAuth2 and an unknown explicit ID is invalid. Registry entries are a static
allowlist with title/description metadata and implementation modules—never dynamic
module names from a request. This OAuth customization registry does not replace the
Channels provider catalog or introduce another OAuth application configuration.
Unknown/secret-bearing metadata rejects at the canonical admin boundary; Person inputs
cannot modify it.

Implementations of `Zaq.Engine.Connect.OAuth.Behaviour` may customize only redirect URI,
PKCE requirement, fixed authorization parameters and token-response normalization.
Connect still owns state, trusted owner/session checks, attempt binding, HTTP exchange
and refresh, encryption, grant writes and invalidation. Protected state, bound redirect
and generated PKCE parameters override provider additions. The Codex implementation
contains its loopback redirect, fixed ChatGPT authorization parameters, mandatory PKCE
and account-claim extraction; no Codex branch remains in the central OAuth module.
Normalized grant metadata is validated again against the selected implementation before
canonical replacement or refresh. Standard accepts none; Codex currently admits only a
nonblank `chatgpt_account_id`. Raw ID tokens and arbitrary provider payload fields are
never persisted as grant metadata.
Without explicit endpoint metadata, canonical authorization still uses the existing
provider catalog. Its `oauth_credentials: :explicit` event option passes through
Channels API into bridge context, making the bound client ID, redirect and scopes
(including empty) authoritative. Code exchange resolves the token endpoint through
the secret-free Channels profile lookup and reuses Connect's existing generic exchange
function. That function includes the exact server-bound PKCE verifier in the actual
HTTP form. Dependency exchange helpers are not trusted to retain it.

Catalog-based canonical exchange/refresh requires a nonempty bound client secret;
absence fails closed before token HTTP, even when provider environment secrets exist.
Configured generic `token_url` clients may omit a secret without consulting the
environment. Jido rejects direct explicit exchange/refresh delegation with
`:explicit_oauth_transport_required`. Public callback/refresh errors remain sanitized.
Legacy channel and ambient credential fallback is unchanged. No dependency patches,
provider-name lists, environment mutation or parallel token client were introduced.

Legacy `Connect.revoke_grant/1` rejects canonical schemas with
`:canonical_grant_requires_owner`. Trusted canonical callers use
`Connect.revoke_credential_grant/2` with explicit current ownership; Person callers use
`PersonCredentials.revoke_own_grant/2`. A stale pre-merge schema cannot revoke the
survivor's canonical grant or enqueue an event identifying the old owner.

`connect_oauth_attempts` binds a cryptographically random 256-bit ID to the credential
(nullable only for new admin setup), owner type/ID, provider, configuration fingerprint,
server redirect, expiry and claim time. Person ownership has no added Person FK or alias
resolution. The credential FK cascades deletion. The signed-but-readable browser state
has exactly one key, `attempt_id`. Every new attempt uses S256 PKCE; its verifier and
optional admin candidate JSON are strictly encrypted and redacted at rest. Codes are
never persisted. The SHA-256 fingerprint deterministically hashes the actual stored
configuration, including encrypted secret columns, excluding insertion/update timestamps.
It detects same-second edits and corrupt ciphertext changes; re-encryption conservatively
invalidates attempts. Fingerprints are internal and never exposed to the browser.

**Claim protocol:** expiry is exclusive at start + **600 seconds**. A short transaction
locks and irreversibly claims the unused attempt, clearing stored verifier/candidate
material, and **commits before network IO**. A second callback loses immediately. There
is no lease or claim retry: cancellation, provider mismatch, expiration, malformed
response, exchange failure, crash after claim or finalization failure require a new start.
After claim and again in the final transaction, the context verifies current configuration
fingerprint/provider, literal active Person, eligible policy/binding, server redirect and
deadline. Successful replacement uses the canonical credential-first lock and `.3` event
transaction, preserving slot uniqueness. Failed reconnect preserves the previous grant.
Browser/provider-returned owner, resource, config, scopes and metadata cannot override
binding; only access/refresh token and expiration are extracted from the provider result.
The accepted post-check concurrent Person deletion/orphan limitation remains.

`OAuth` reuses its existing authorize/exchange infrastructure. Generic authorization-code
exchange has automatic HTTP retries disabled: an ambiguous failure must restart. Public
attempt operations reject caller-owned Repo transactions to prevent network work under
an enclosing lock. Trusted `opts[:now]` accepts a DateTime or zero-argument clock and is
re-evaluated at finalization; `config:` uses the established `Zaq.Config` HTTP/encryption
seam. These options never come from callback parameters.

**Callback integration:** the existing `OAuth.finalize_callback/2` dispatches verified
attempt-shaped state to this context and preserves legacy org/user grant behavior.
`ChannelsController` uses its existing Engine invoke path, now marked `confidential: true`;
provider OAuth dispatches carry the same flag. NodeRouter routes these synchronously
without publishing code/state/client secrets to its workflow event stream. Callback HTML
contains only status (plus a numeric grant ID for legacy success), never raw errors or
reflected provider/params. Messages target `window.location.origin`, never `"*"`, with
`no-store` and `no-referrer` headers. Phoenix parameter logging filters code/state/secrets.
The new redirect is always `system.global.base_url` plus the existing provider callback
path (existing localhost default when unset); it cannot be supplied by the browser.
Legacy provider-specific redirects retain their existing behavior.

**Retention and lifecycle integration:** consumed attempts retain bindings/claim time
until `.8`'s bounded ID-keyset maintenance removes them. Expired attempts are deleted,
never reclaimed. Pending expired verifier/candidate material can remain until that
scheduled pass; no synchronous TTL erasure is promised. Callback validation rechecks
persisted existence, so lifecycle/maintenance cancellation also stops in-flight claims.
The exclusive deadline prevents late persistence. `.7` refresh compares current raw
grant/configuration after HTTP; `.4` validates literal Person eligibility before policy,
including disabled policy. `.8` cleanup/transfer and reconciliation are described above.
Distributed server invalidation remains a later consumer integration.

### Supervisor (`Zaq.Engine.Supervisor`)

- Top-level supervisor for the `:engine` role.
- `:one_for_one` children are defined in `lib/zaq/engine/supervisor.ex`; these include telemetry/adapters plus event registration and workflow recovery.

### Conversations Context (`Zaq.Engine.Conversations`)

BO chat refresh uses `Conversations.display_history/2` via the existing
`:conversation` event's `:display_history` action. It reloads the trusted BO user
and applies the existing owner, unexpired read-share or current super-admin
policy before selecting messages. It derives an internal trace projection from the
fresh persisted role: `admin` and `super_admin` retain full traces for conversations
they may read; other readers receive only `ToolStep.project/1` public values in the
existing `trace` field. Admin trace access does not widen conversation access.
Client projection flags and actor-supplied role claims cannot enable private data.
`ToolHistory` batches exact persisted `public_answer_message_id` root lookups with
input/answer owner checks once for either projection. Private evidence is not copied
to Message and does not require a second fetch. Obsolete metadata `tool_calls` is
omitted from all BO display responses, without changing stored rows; metadata-only
tool history is no longer rendered. Runtime invocation data remains supported.
Initialization uses `Conversations.resolve_display_conversation/2` through the
same event's `:resolve_display_conversation` action. Both reads share a fresh-user
authorization helper; resolution returns only the conversation and never loads
messages, ratings or execution evidence. Both routed operations require a
confidential event. Existing
privileged channel-history information reads keep their separate access gates.
Canonical `TranscriptHistory` defaults and agent-context response shapes remain
unchanged. The internal `presentation: :display` read mode adds public `tool_steps`
only after transcript authorization and page selection. It batches exact persisted
answer/input associations within that transcript, including canonical messages
without a legacy conversation ID. Private traces never enter its response.
Widget restoration selects this display mode server-side, not through browser
projection flags; BO display history retains its separately authorized trace mode.

New trace entries preserve explicit invocation identity, first-observed sequence
and settled outcome, including unfinished `unknown` calls. Older entries are
projected through the shared pure `ToolStep.from_trace/1` normalizer in both
Engine history and BO presentation, so privileged raw traces and public display
steps produce the same activity. Private traces remain unchanged. Raw calls qualify
only with explicit invocation identity and positive sequence; missing
outcomes remain `unknown`, never inferred from legacy completion status or payload.
Unusable evidence produces an empty activity list. There is no backfill or second
stored snapshot.

List-time resolution of a missing `person_id` matches stored channel/author
identifiers only within the conversation's `channel_config_id`. Equal identifiers
on another connector cannot supply ownership; conversations without connector
scope remain unresolved. This association does not grant history access.

#### Message lifecycle gates

These gates authorize different operations; a stored message is not permission to
execute or read history. Existing public names remain compatible.

| Gate | Entry point / owner | Checks and effects |
| --- | --- | --- |
| Capture | `HistoryIngress` → `TranscriptHistory` | Verify trusted source, connector, People, audience and placement; store factual content idempotently where source identity exists. No execution authorization. |
| Prepare execution | `Conversations.admit_incoming/1` | Bind the exact input to its conversation, mint its capability and prepare a provisional execution. `admitted?` means newly prepared, not authorized to execute. |
| Authorize execution (admission) | `Conversations.admit_execution/3` | Under the input lock, verify binding, exact content, active principal, ownership and current transcript access; record write-once admission evidence. |
| Read context | `Conversations.execution_history/2,3` | Verify binding and active ownership afresh, then read each source through current transcript permissions. No admission writes. |
| Acquire runtime lease | Agent `HistorySync` / `ServerManager` | Reserve the exact runtime incarnation and incorporated cursors; this is concurrency control, not an Engine permission grant. |
| Finalize execution | `Conversations.finalize_incoming/4` | Verify capability, active execution owner and public-root state; persist one terminal outcome idempotently. Does not authorize new history reads. |

Execution admission is the only gate that records `admitted_at`. Accepted input
receipts and session-local projections retain their existing lifecycle semantics;
they are not reusable grants for later public invocations.

`admit_execution/3` validates the exact input, content, capability and active Person
under the admitted-input lock, reuses the effective transcript-read policy, and
records write-once `ExecutionRecord.admitted_at`. Factual capture and provisional
pending records do not authorize execution. Never-admitted denied roots fail while
their factual input remains; denied replays cannot revoke earlier admissions.
Ordinary changesets cannot set admission evidence and historical rows are not
backfilled. Confidential `:admit_execution` is the execution gate; later public
invocations must gate again. Queue/follow-up operations verify ownership, admission
evidence and exact linkage without rereading grants for the accepted input. A
recovery root inherits admission without changing its rejected receipt.

`execution_history/2` verifies the admission token, conversation-backed input and
literal active Person owner, then composes a sanitized canonical projection through
`TranscriptHistory.list/3`. Engine API exposes it only as confidential
`:execution_history` dispatch. Direct and Shared threads combine the retained
root, up to 50 parent messages and up to 100 local messages; main transcripts read
their own messages without child replies. Replicated
selects the admitted Person's exact placement. Canonical UUIDs deduplicate the root
and current input is excluded. Every source uses fresh history grants. A missing
root is not synthesized or fetched from a provider. Reads never record admission.
Trusted internal reads can request a bounded effective-access denial coordinate
only after binding/identity validation; ordinary reads retain sanitized errors.
Private legacy admissions
return a legacy marker only when no canonical placement exists; ambiguous replicas
fail closed rather than selecting one arbitrarily.

Attachment persistence uses `Record.attachment_metadata/1`: bounded display
metadata plus an opaque Channels-owned source payload, without runtime handles.
Trusted duplicate capture can enrich a legacy display-only descriptor when its
display identity, message source and author match; UUIDs and positions remain
unchanged, and conflicting complete source payloads still fail closed.
Engine API hydrates successful canonical `:admit_execution` and
`:execution_history` responses via confidential Channels dispatch after the
Conversations transaction returns. Plain transcript reads remain metadata-only;
hydration does not change admission, grants, cursors or stored rows. See
[communication attachments](channels.md#communication-media-attachments) for
hydration and unavailable-attachment semantics.

The existing `:conversation` event also supports the confidential
`%{action: :canonical_message, transcript_id: uuid, message_id: uuid}` read. It
derives an active literal Person from the trusted event actor, reuses the same
transcript-read gate as `TranscriptHistory.list/3`, and verifies the exact canonical
placement independently of history paging or execution ownership. It returns
`{:ok, message}` with the verified transcript/message IDs and the existing sanitized
message projection, including bounded stored attachment descriptors but no runtime
handles, media bytes or private execution metadata. It does not hydrate or call
Channels. Communication attachment redemption uses this generic read; source
interpretation and matching remain in Channels, not Engine.

`execution_history/3` accepts `after_cursors:` for cumulative association deltas
from that same authorized admission. Confidential `:execution_history` dispatch
forwards a supplied `after_cursors` map. Keys must exactly match the admitted
transcript and its parent, with nonnegative positions no later than their captured
upper bounds. Each source retains its existing read limit; returned `cursors`
stop at the last association read, while `upper_cursors` report the captured ends.
Paging therefore never skips capped-out associations. The current input is still
excluded from content but counts as a read association. Reads neither modify
runtime context nor advance runtime cursors. Agent uses the fixed request-start
cursor for per-turn projections; request-boundary synchronization remains
follow-on work.

New canonical Person admissions also create a pending `ExecutionRecord` in the
existing source-locked transaction. Finalization validates its literal active
Person actor (Engine dispatch forwards `event.actor`) and atomically stores the
terminal private trace/tool results, usage and outcome alongside the stable public
answer UUID. New public Message rows do not duplicate private traces or token
counters. Legacy admissions keep their existing Message storage and artifact
references; no historical repair is performed. The existing token aggregator
uses completed execution counters in preference to Message counters, with a
per-counter legacy fallback; retries still recompute totals once per answer.

Trace artifact preparation owns configured byte limits and storage validation.
Artifacts explicitly marked `optional: true` carry diagnostic evidence: invalid
or oversized payloads are omitted individually, with a safe `artifact_omissions`
reason on the matching trace row. Accepted siblings still use the ordinary
transactional artifact storage and authorized reads. Unmarked/required artifacts
retain strict failure behavior; authorization and database write failures are not
converted into omissions or successful finalizations.

`Conversations.reserve_answer_identity/3` is the Engine reservation boundary for a
selected answer root. Under the existing admitted-input lock it verifies the
finalization capability, active private execution owner and root admission evidence,
then assigns immutable `ExecutionRecord.reserved_answer_message_id`. This nullable
UUID is not a Message foreign key: `public_answer_message_id` remains separate proof
that an answer was actually stored. Receipts cannot reserve identities, and a reserved
root cannot be converted into a receipt. Legacy Message-only admissions retain their
existing capability gate and store the reservation in private input metadata instead
of manufacturing a Person-bound execution. Reservation creates no assistant content
or transcript placement. The additive `20261016000000_add_reserved_answer_identity`
migration copies existing completed answer UUIDs, leaves pending roots unreserved,
and refuses rollback while any reservation lacks a persisted answer. Accepted Agent
streams request this identity through confidential `:reserve_answer_identity` dispatch
before reducing assistant-bearing events; native rejection does not reserve the
provisional input. Queued-input receipts carry their root's assistant UUID separately
from input/execution references. Successful finalization uses an existing reservation
as the inserted Message UUID, including for Message-only legacy admissions.
Delivery confirmation forwards the existing persisted-answer evidence separately
from reservation. Engine history policy preserves transport success but skips
association when `persisted_assistant_message_id` is explicitly nil; an absent
legacy evidence field still follows the existing canonical validation path.
`finalize_incoming` returns the conversation, user and optional saved assistant
IDs alongside a terminal `outcome` and its `origin` (`:committed` or `:replayed`).
A completed outcome contains the saved body and sources for both execution-backed
and Message-only admissions. A failed outcome has no saved assistant ID. The
first failure can carry transient text and recovery information; a repeated
failure returns a generic error. A retry cannot replace a finalized outcome.

Available runtime timings and turn/model/tool-call measurements are retained in
the root's private `outcome["measurements"]`, for success and handled failure.
Token aliases are excluded there: authoritative counters remain in private
`usage`. Missing measurements are not manufactured; measured zero is preserved.
Child receipts do not inherit root measurements or own accounting.

Recipient-owned canonical inputs resolve an execution container by their exact
transcript, connector and Person, not by the provider's public thread key alone.
The existing communication-scope unique index and a container-scope transaction
lock prevent duplicate active containers. Canonical message UUIDs, recipient
placements and email reply threading remain unchanged. Replays retain their
already-bound container and owner, including pre-cutover records; historical
containers are never reassigned to a replying participant.

`ExecutionRecord.root_execution_id` distinguishes private per-input receipts from
public-answer roots. Only roots use `pending`/`completed`/`failed`; children use
`queued`/`consumed`/`unconsumed` and cannot link a public answer. The additive
`20261008000000_add_execution_input_receipts` migration preserves populated roots
and refuses rollback when receipt evidence would be lost.
Confidential `:queue_execution_input` dispatch validates both canonical admissions,
the literal Person, current grants, same transcript and exact submitted content.
Root/input Message locks fence this transition against finalization. Only actual
Jido `input_injected` evidence through `:consume_execution_input` marks a queued
receipt consumed. Root finalization seals every remaining queued receipt as
`unconsumed`, without manufacturing a second public answer.
Inputs that lose the finalization race also commit a private `unconsumed` child
with `reason: "terminal_request"` before returning the rejection; this evidence
is not rolled back with an unsuccessful queue result. Capability, actor, content
and same-transcript checks still run before recording that disposition.
Confidential `:reject_execution_input` seals a queued receipt when the actual
runtime refuses its control. Proven `consumed` receipts cannot regress; existing
`unconsumed` evidence is idempotent. Stored rejection reasons are bounded safe
categories, not arbitrary Jido diagnostics or payloads.
Loaded execution identity (Person, input UUID and capability hash), assigned
receipt root and public-answer linkage cannot be rebound through ordinary
execution changesets. Terminal statuses cannot reopen or regress. Authorized
People merges use the existing owner-change boundary, which changes only Person
ownership while preserving receipt/root/message identities and private payloads.
Finalization checks root ownership before writing a public answer or failure:
a valid child capability still returns `:input_not_root` and leaves both root
and receipt unchanged.
Receipt operations open a normal transaction and isolate writes with an inner
savepoint; this works on both independent connections and caller-owned outer
transactions. Database constraint and
connection failures return `:execution_persistence_failed`, without exposing
changesets or diagnostics, rolling back earlier admissions, or authorizing Jido
injection after failed queue persistence.
Agent automatic
same-Person busy-input routing reuses this receipt path. Rejection/finalizing
race coverage remains tracked in B3 (`zaq-emb.30.4`).

Canonical admission bindings carry `execution_id` in addition to the stable input
UUID. History, control, receipt operations and finalization select that exact
input-bound execution. Input-only compatibility rejects ambiguous selection;
private-storage detection uses an existence query. Legacy Message-only capabilities
retain their existing finalization path.

Confidential `:prepare_execution_followup` supports the live Agent handoff protocol,
not a durable retry scheduler. It revalidates the original admission token, literal
Person, exact content/transcript, current grants, rejected receipt linkage and
completed prior root under the existing Message locks. One new root references the
unchanged receipt through immutable `recovered_from_execution_id`; its independently
minted token is hashed only on that root and returned only to the creating caller.
Duplicate preparation returns `:already_prepared` without authority to execute.
Receipt tokens cannot finalize a recovered root. Selected root status, not Message
metadata, governs finalization replay and its unique public answer/accounting.
The consolidated `20261008000000_add_execution_input_receipts` migration adds
receipt/recovery links and nullable admission timestamps without backfilling admission. It enforces
one recovery per receipt and one answer root per input, fails conflicting-root
preflight without repairing data, and refuses rollback of populated recovery evidence.
This preparation foundation does not itself dispatch or resume execution; Agent's
live completion session owns dispatch and reservation adoption. For live admission,
`:queue_execution_input` can return a committed `:closed_before_accept` receipt
disposition when root finalization precedes queueing. Ordinary/low-level callers
retain `:terminal_request`. This is proof from that call, not inference from a
historical receipt's rejection reason.

- Public API for the full conversation/message/rating/share lifecycle.
- Access from BO crosses `NodeRouter.dispatch/1` and the Engine role API. Some existing callers still use generic invoke helpers; new calls follow the domain-action dispatch contract above.
- Dispatches `Zaq.Hooks` `:feedback_provided` event after a rating is saved.
- People self-service calls use the separate fixed confidential
  `PeopleConversations` facade, deriving literal ownership from fresh bearer
  authentication. It composes ordinary scoped context queries/persistence;
  authorization does not move into the persistence context. See
  [self-service conversation history](people-access.md#self-service-conversation-history).

**Key functions:**

- `create_conversation/1` — insert a new conversation.
- `get_conversation/1`, `get_conversation!/1` — fetch by UUID.
- `get_or_create_conversation_for_channel/3` — idempotent; returns the most recent
  active conversation for `{channel_user_id, channel_type, channel_config_id}` or creates one.
- `list_conversations/1` — filtered list; opts: `user_id`, `channel_user_id`, `channel_type`,
  `status`, `person_id`, `team_id`, `limit`, `offset`, plus `query` (case-insensitive search
  across titles and message content, SQL wildcards matched literally) and `from`/`to`
  (`DateTime` bounds on `updated_at`).
- `update_conversation/2`, `archive_conversation/1`, `delete_conversation/1` — lifecycle.
- `admit_incoming/1` — resolves the canonical conversation and commits the user message
  before Agent execution. A newly admitted input returns trusted conversation/message IDs
  plus a per-admission execution capability; provider redeliveries reuse the same input and are
  suppressed before Agent dispatch.
- `finalize_incoming/3` — locks the admitted input and idempotently persists a returned
  outcome only when the admission capability matches. Success creates one linked assistant
  message; handled failure stores safe
  execution metadata, trace and artifacts on the input without adding a model-history turn.
  This is one final database write after execution, not per LLM/tool turn.
  Accessed media bytes are stored in `message_trace_artifacts` in the finalization
  transaction; JSON traces receive only artifact IDs and safe descriptors. A failed
  transaction preserves the already-admitted prompt and creates no assistant turn.
  Channel exchanges use admission followed by finalization exclusively.
- `get_authorized_trace_artifact/2` — returns artifact bytes only to the owning or
  shared BO user, with super-admin access across conversations. BO serves these
  through authenticated `GET /bo/trace-artifacts/:id`; unauthorized and missing
  artifacts are indistinguishable.
- `persist_message_history/2` — upserts/resolves a conversation from an Incoming routing
  envelope and stores one message, defaulting to assistant messages for initiated follow-ups.
  For room-based communication identities, active conversations are unique to provider,
  connector configuration, external channel, optional external thread, and participant.
  `external_channel_id` and `external_thread_id` remain queryable columns. Legacy rows
  without these fields remain readable but are not reused for newly scoped messages.
  Explicit conversation IDs on scoped envelopes must match every scope dimension.
  Email delivery providers such as `email:smtp` normalize to the existing `email:imap`
  conversation type; email grouping is resolved centrally from `metadata.email.thread_key`,
  `metadata.thread_key`, `metadata.topic`, `metadata.subject`, then thread/message ids.
- `add_message/2` — inserts a message, records telemetry, enqueues token aggregation,
  triggers async title generation on first user message.
- `list_messages/1` — all messages for a conversation in insertion order, preloads ratings.
- `rate_message/2`, `get_rating/2`, `update_rating/2`, `delete_rating/1` — per-message
  rating CRUD.
- `rate_message_by_id/2` — upserts a rating by message UUID; dispatches `:feedback_provided`
  hook after success.
- `rate_message_by_source/2` — resolves a canonical message within provider/connector/source
  identity and verifies an active resolved Person's access to a matching transcript placement.
  Serializes updates on the message before calling the existing `upsert_rating/2` owner.
  Canonical-only messages are supported without weakening the legacy UUID-only endpoint.
  Unscoped metadata lookup is removed; missing targets never fall back to legacy matches.

#### Rating a message from any origin

Ratings reach the engine through a single action, `:rate_message`, whose request is:

```elixir
%{
  message_ref: {:id, uuid} | {:source, %{
    provider: provider, channel_config_id: connector_id, channel_id: native_room_id,
    source_scope: scope, message_id: provider_message_id
  }},
  rater_attrs: %{optional(:user_id) => integer(), optional(:channel_user_id) => String.t(),
                 :rating => 1..5, optional(:comment) => String.t()}
}
```

The BO supplies its `user_id`; a channel supplies `channel_user_id`, which the scoped
operation resolves through existing canonical Person/channel identity. The saved rating uses
only `person_id`, never a mixture of Person and channel/BO actor fields. Missing/inactive
identities, unavailable connectors and inaccessible placements cannot grant permission.

Engine receives normalized feedback and source coordinates, never emoji. Channels map their
provider's emoji vocabulary to a ZAQ rating _before_ dispatch (see
`Zaq.Channels.JidoChatBridge.ReactionMapper`) and dispatch through the shared
`CommunicationBridge.dispatch_message_rating/3` seam. A `:message_id` key inside `rater_attrs` is
rejected rather than ignored, since it would silently override the message resolved from
`message_ref`.

Channel History projects positive/negative rating totals for every message role separately
from the current BO user's own vote. Counts are message-owned, not multiplied by transcript
placements. Replica owner names are resolved in the admin projection; list rows show them
beneath Strategy and detail subtitles link to the resolved Person in the People Directory.
`ChannelHistoryProjection` batches participant counts/recent People, first-message titles,
thread counts, stored roots, connector-scoped identities, and rating summaries for the
finite list page. List requests never call a provider; only detail may use the verified
Channels root fallback when a thread root is absent locally. The list query budget remains
constant as the page grows to its 50-row bound.

`ConnectorLifecycle.context/3` produces an exactly scoped, revisioned descriptor in
Engine. `archive/2,3` validates scope/revision, stops data-source watches, requests
confidential supplied-config provider teardown, and runs the optional adapter
disable hook. Channels attempts runtime shutdown before Engine locks/rechecks the
row to persist disablement. Successful shutdown is required before Engine
locks/rechecks again to archive. Hook failures
leave enablement unchanged; shutdown failures leave the connector disabled and
unarchived. Retrying a disabled connector skips the hook and retries shutdown.
Late watch cleanup is reconciled afterward and can return an explicit pending
stage. No database row lock is held during adapter logout or runtime shutdown. BO callers and the
`ArchiveChannelConnector` Action send only connector ID, provider, and kind with a current
trusted actor.

- `share_conversation/2`, `list_shares/1`, `revoke_share/1` — share link management.
- `get_conversation_by_token/1` — resolves a conversation from an unexpired share token.

### Private channel conversations

The internal `:channel_conversations` role action supports closed `:initialize`,
`:history` and `:prepare` operations for verified channel integrations. The adapter
authenticates the external sender; Engine resolves an active connector-scoped Person
from `channel_config_id` and `sender_id`. A fabricated Event or sender field does not
authenticate an external caller. No People bearer is manufactured for this boundary.

Engine API composes these operations directly; there is no separate private-chat
coordinator. `IdentityResolver.resolve_channel_sender/1` checks readiness without
creating a conversation or fetching a provider profile. Its read-only
`authorize_channel_sender/2` protects domain calls against a stale or forged Person.

`Conversations.restore_channel_conversation/4` requires a privately owned active conversation, matching provider/configuration
and an existing Direct transcript, then reuses `Conversations.list_canonical_messages/3`
for grants, ordering, bounds and safe projection. Missing/inaccessible/unbound chats have
the same `:conversation_not_found` result; generic conversation listing is not a fallback.

`Conversations.prepare_channel_input/3` receives the resolved Person and a normalized,
scoped Incoming for an actual question. It shares the scoped conversation resolver
with ordinary admission and message persistence, rather than creating a parallel
conversation lifecycle. A scope-keyed transaction lock serializes creation and the
fresh-context decision. It creates the private conversation only at that point, or revalidates resume and restores
its native channel coordinate. Optional initial content is a normal user message inserted
through `Conversations.add_message/2` and attached through canonical capture, in the same
preparation transaction. `Facts.for_capture/3,4` supplies the same capture coordinates
to initial-context persistence and ordinary `HistoryIngress`; Conversations does not
call back into its ingress caller. Ordinary title behavior is unchanged. Preparation then returns
the bound Incoming for normal routing/admission; it does not execute the Agent or replace
the admission/finalization lifecycle. No transcript or placeholder message is created for
an idle widget opening. Workflow-only inputs still receive a conversation binding
and factual capture without manufacturing an execution record. Repeated preparation
for the same scope cannot reseed; a fresh native coordinate remains a separate chat.

The adapter-facing field, response and runtime contract is owned by the
[WebBridge protocol](web-bridge.md); this section owns Engine's authorization and
conversation/history composition boundary.

### People Command Gateway (`Zaq.Engine.PeopleGateway`)

- The separate PeopleAuth lifecycle and Hammer ETS/PubSub limiter are documented in
  [People authentication backend](people-access.md#people-authentication-backend).
  Engine supervises OTP Person/IP issuance budgets and retains persisted verification
  attempts. Channels separately owns only unsuccessful-identification IP protection.
  Public callers use the fixed confidential `:people_auth` action and
  `PeopleAuthGateway`. Its single challenge request resolves a read-only match,
  issues and executes `NotifyPerson` through `Jido.Exec.run/3`, reusing the existing
  Notifications preferred/fallback delivery path through a confidential Engine event.
  Only `:sent` returns a safe challenge descriptor; failed sends invalidate only
  their own challenge. Verify/authenticate/revoke use bearer proof, never a
  client-supplied Person id. No LLM or workflow participates in delivery.
- Capability matrix/grant/revoke commands and their separate permission domain are
  documented in [People permissions](people-access.md).
- BO People operations dispatch to Engine using `action: :people_command`.
  Existing invoke-named event builders do not change that domain action's contract;
  new callers follow `NodeRouter.dispatch/1` with `%Zaq.Event{}`.
- `Zaq.Engine.Api` validates `%{op: atom(), params: map()}` and delegates to
  `Zaq.Engine.PeopleGateway.dispatch/2`.
- Gateway maps operations (`:filter`, `:create`, `:update`, `:delete`, `:bulk_delete`,
  team/channel operations, etc.) to `Zaq.Accounts.People` domain calls.
- Channel add/edit requires an explicit matching retrieval connector; existing
  connector bindings are immutable. `:channel_routing_targets` returns disabled
  and enabled non-archived communication connectors, while `:person_routing_rules`
  supplies persisted overrides. BO caches these datasets outside validation.
  `ChannelConfig` supplies management discovery; connector-owned incoming eligibility
  and topic metadata determine which links expose
  incoming routing controls; Engine and BO do not inspect transport provider names.
  BO's shared routing input and form adapter produce the ordinary `rules` list,
  separately from channel `attrs`. `PeopleGateway` validates each rule's Person,
  connector, retrieval-channel and topic scope against the saved link, including
  clear requests. It reuses `IncomingMessageRouting.apply_rule_commands/2` inside
  the channel transaction, so routing errors roll back channel changes too.
  `IncomingMessageRouting` does not decode BO form fields or discover connector choices.
- Session administration uses fixed `:list_person_sessions`, `:revoke_person_session`,
  and `:revoke_all_person_sessions` operations. The gateway resolves the canonical
  Person from the positive `person_id` before calling `PeopleAuth`; BO receives only
  safe session metadata and active sessions are filtered with strict expiry semantics.
- `:resolve_selection` accepts `%{mode: :explicit | :all_matching, filters: map,
ids: [positive_integer]}`. IDs are inclusions in explicit mode, exclusions in
  all-matching mode. Filters are required; `%{}` explicitly means unfiltered.
  It reuses the listing's literal AND filters and stable `full_name, id` ordering,
  returning `{:ok, ids}` without pagination; malformed selections are rejected.
- People BO keeps compact filter-scoped selection across pages, resetting on filter
  changes. Opening bulk-delete confirmation resolves and freezes IDs server-side;
  confirmation consumes only that snapshot. Selection/filter changes or cancellation
  invalidate it. Later arrivals cannot join the deletion. `:bulk_delete` remains
  atomic (including cascades); invalid IDs reject the entire request and missing
  records roll back all deletes. The UI reports rollback as an error and clamps pages.

#### Canonical Person email

`Person` create/update changesets and `People.match_person/1` share
`Person.normalize_email/1`: trim, Unicode lowercase, and store blank email as `nil`.
Email is optional; omitting it on update preserves the stored value. Channel discovery
and backfill use the same canonical form. Duplicate creates/updates return an email
uniqueness changeset error rather than merging. Normalization does not validate syntax.

`PersonChannel` create/update changesets use `normalize_identifier/2` with the effective
platform, including platform-only updates. Only stored platform `email` uses the same
trim/Unicode-lowercase policy; its identifier is required. Other platform IDs retain
their case and whitespace. Ingress maps `email:imap` to `email`. People matching/linking
and identity channel selection normalize incoming identifiers and match stored values
exactly; runtime discovery does not scan or repair legacy variants. The unique
index `channels_connector_identifier_index` distinguishes links by
`(platform, channel_config_id, channel_identifier)`. Native identity ownership
remains unique within Channels-defined authority, independently of connector links.
Both channel changesets attach conflicts to `channel_identifier`
with **This channel identifier is already assigned.**; BO renders its existing field
error without disclosing the owner.

Creating a Person with an email, or adding/changing its profile email, creates a
normal connector-scoped email link in the same transaction. An explicit email
origin wins; other creation paths use `ChannelConfig`'s default connector selection
(the designated sender, or the sole non-archived sender). Disabled senders remain
bindable, but cannot deliver until enabled. Missing or ambiguous defaults return
an email changeset error rather than creating an unscoped link. Existing matching
links, preferences and connector bindings are retained when the default changes.
Clearing email preserves prior links. Profile emails also claim global native
ownership through `PersonIdentities`; ownership conflicts roll back all writes.
Identity release retains both connector and profile references.
`People.match_person/1` also resolves canonical email native identities retained
by existing links after profile email is cleared, without unscoped channel lookup
or profile mutation.
Failed discovery leaves no orphan Person or partial backfill. After a conflict on `people_email_index`, native
identity ownership or `channels_connector_identifier_index`, discovery retries once outside its
rolled-back transaction and rereads the committed winner. When called inside an
existing transaction it propagates the error instead of querying aborted SQL.
Contradictory email/phone and channel owners return a conflict, never reassign or
automatically merge. Unsupported channel platforms likewise fail atomically;
external permission import skips such unresolved principals without granting rights.

#### Person merges and historical identities

`People.merge_persons(survivor, single_or_list, opts \\ [])` accepts IDs or Person
structs and delegates atomic merge orchestration to `Zaq.Accounts.PersonMerger`.
The merger reconciles only supplied participants. The caller chooses the survivor;
email normalization migration alone discovers global components and chooses the lowest ID
in each connected identity component. Migration keys equate nonblank `Person.email`
with canonical email-channel identifiers; other channel keys use exact platform and
identifier. Transitive mixed-platform connections merge once. Blank Person emails
add no edges; blank legacy channel identifiers abort explicitly. Single-person
duplicate channels are cleaned separately, preserving the lowest channel ID/weight,
missing metadata and latest interaction in the migration's private singleton cleanup.
The migration also snapshots every source profile email and, after each component
merge, adds missing canonical email channels to the survivor. Losing profile emails
therefore remain discoverable even when no email-channel row existed originally.
This migration-only preservation keeps primary-email precedence and existing channel
metadata/activity; newly added identity channels have no recorded interaction.

- Survivor profile values win; missing fields and metadata leaves are filled from
  original records in ascending loser-ID order. Channel-seeded names count as missing.
  Teams are unioned and profile completeness recalculated.
- Channels are unioned by platform/canonical identifier, preferring the survivor's row,
  then original person/channel ID. Missing fields are filled and latest interaction
  wins; winner IDs and priority weights are preserved. Redundant rows are deleted before
  normalizing/reparenting the winner, within the merge transaction. Display history uses
  the original channel snapshot.
- Person rights are unioned per resource, independently of team rights. Grants on
  Person resources are reassigned and unioned per principal. Routing scopes are unioned,
  with survivor policy winning conflicts, otherwise lowest original person ID.
- Conversation ownership and typed notification recipient links move to the survivor;
  Replicated transcript and private execution ownership also move to the survivor.
  Existing replica UUIDs, placements, source identities and permission resources stay
  distinct; subsequent capture prefers the survivor's canonical replica and otherwise
  continues one deterministic transferred replica. Replays retain their original
  placements. Notification payloads remain unchanged. The merger uses ordinary owner APIs for
  channels, generic permission coordinates, routing, conversations and recipients;
  merge decisions belong to `PersonMerger`, validation/persistence to the owners.
- Authentication challenges and sessions are revoked for **every participant**, including
  the survivor, through ordinary PeopleAuth APIs in the same transaction. Credentials
  never transfer; loser auth rows cascade on deletion, survivor revocations persist.
  This remains available with corrupt auth configuration and rolls back with the merge.
  The authentication schema migration precedes historical email normalization so fresh
  replay can invoke the current merger without querying absent tables.
- Authentication challenges and sessions are revoked for **every participant**, including
  the survivor, through ordinary PeopleAuth APIs in the same transaction. Credentials
  never transfer; loser auth rows cascade on deletion, survivor revocations persist.
  This remains available with corrupt auth configuration and rolls back with the merge.
  The authentication schema migration precedes historical email normalization so fresh
  replay can invoke the current merger without querying absent tables.

The merger resolves and locks the complete supplied group in stable order, then loads
and locks its relationships. From these original snapshots it privately calculates
the complete profile, teams, aliases/history, channel reconciliation, permission unions,
routing winners and reference transfers before any write. Planned field values are
validated through owning changesets and APIs without no-op persistence. Database
constraints remain authoritative when applying mutations. Duplicate rows are deleted
before reassignment, references move before loser deletion, and all losers are deleted
before the final survivor email is written. `People.apply_merge_result/2` persists the
complete survivor, including protected aliases/history, in a single update through
`Person.merge_result_changeset/2`. This protected operation is not an ordinary resource
attribute API. The final Person and channels are reloaded inside the transaction and
returned only when it succeeds; nested callers retain control of their outer commit.

Merges serialize and reject self-merges, including aliases of the same identity.
Validation failures return controlled errors and roll back the whole merge, including
nested admin profile/channel edits. Team assignment/removal is transactional and
resolves and locks the current Person, preserving memberships across concurrent merges;
missing or forgotten identities return `:not_found`.

`People.update_person_resource/4` owns the outer transaction for combined requests:
merge persisted participants first, then apply ordinary profile/channel edits once to
the returned survivor. Explicit fields override merged values under both `"person"`
and `"other"` precedence; omitted fields retain the selected survivor's merge precedence.
Explicit `nil` values follow ordinary update semantics, including clearing optional
fields. Protected aliases/history cannot be cast from request attributes. Historical
labels always use original persisted snapshots. Existing channel edits must name the
same retained survivor channel ID, including transferred channels. A discarded ID
returns `:channel_not_found`, without retargeting. New channels use ordinary insert
uniqueness; collisions with retained channels or unrelated owners fail. Any edit failure
rolls back the entire request, including the preceding merge.

Losers are deleted. With default `retain_redirect: true`, their IDs and display history
are retained in the survivor's protected `merged_person_ids` and `merge_history` fields.
Ordinary create/update attributes cannot change these fields. Aliases are flattened
across successive merges. `retain_redirect: false` omits only new loser IDs/history;
inherited aliases/history from all merged people survive. Deleting the survivor also
deletes its aliases/history. Person IDs must not be manually recycled.

`People.get_person/1` is the alias-aware retrieval boundary. Build authorization
contexts from the returned survivor's ID and current teams. Downstream conversation,
routing, channel, permission and resource queries/writes use literal current IDs;
permission predicates do not reload supplied Person structs, and document query
predicates do not check Person existence. A failed retrieval must discard stale private
teams. `Ingestion.can_access_file?/2` retrieves the Person and uses current teams,
falling back to public access when missing. Explicit team-only query contexts keep
their contract; a nil Person is not an implicit permission grant and admin bypass is explicit.

BO detail shows **Merged entries** from the loaded Person's history: previous ID,
timestamp and original nonblank name, falling back to the primary channel identifier
(lowest weight, then ID), then `Person #<id>`. Inherited labels/timestamps are preserved.

Merges leave workflow definitions, run events/snapshots, cached inputs/results, approval
audit records and Oban arguments unchanged, including resumable runs. Historical names,
teams and approval attribution stay as recorded. Scheduled Person actions resolve IDs
through People lookup; notification and workflow recovery jobs use log and run IDs.
Unresolvable references follow the existing action's failure behavior.

For schema-first normalization, writer quiescence, backup and restore requirements, see
the [Person email normalization runbook](../operations/person-email-normalization.md).

### Conversation Title Generator (`Zaq.Engine.Conversations.TitleGenerator`)

- Generates a 6-word-max title from the first user message via LLM.
- Uses `Zaq.Agent.LLM.chat_config/1` and `Zaq.Agent.LLMRunner`.
- Called asynchronously (`Task.start/1`) — never blocks the message-storage path.
- Broadcasts `{:title_updated, id, title}` on `"conversation:<id>"` PubSub topic on success.
- `generate/2` — returns `{:ok, title} | {:error, reason}`.

### Token Usage Aggregator (`Zaq.Engine.Conversations.TokenUsageAggregator`)

- Oban worker; queue: `:conversations`, max 3 attempts.
- Triggered after each assistant message that has a non-nil `model`.
- Aggregates daily `prompt_tokens` + `completion_tokens` per model into
  `conversation.metadata["token_usage"][date][model]`.

### Messages — Incoming (`Zaq.Engine.Messages.Incoming`)

- Canonical struct for all inbound messages crossing the adapter boundary.
- Enforce keys: `:content`, `:channel_id`, `:provider`.
- Optional: `:author_id`, `:author_name`, `:thread_id`, `:message_id`, `:person`, `:attachments`, `:metadata`, `:routing_context`, `:is_dm`, `:content_filter`.
- All channel adapters must map their transport payload to this struct before passing to any
  ZAQ component.
- When crossing nodes, this payload is carried in `%Zaq.Event.request`.

Thread references select existing history scopes; they do not carry message content
or grant access. Shared room history supplies local thread messages, bounded parent
history, and an accessible parent message whose external ID matches the thread ID.
If that original is absent, available authorized history remains usable without a
provider fetch or a search of sibling transcripts. Direct-message history keeps its
existing chat scope. Adapter-supplied quoted payload text is not injected into
retrieval or agent prompts.

### Incoming Message Routing

- `Zaq.Engine.IncomingMessageRoutingRule` is the single persistence model for incoming-message routing policy.
- Routing rule writes enter the Engine node through action `:upsert_incoming_message_routing_rules`. The Engine command normalizes rule maps and reuses `IncomingMessageRouting.upsert_rule/2` and `delete_rule/1` for all persistence and validation.
- `Zaq.Engine.Messages.Incoming.RoutingContext` carries transport-derived routing facts: `channel_config_id`, `retrieval_channel_id`, `topic_id`, and normalized attributes.
- Channels and BO Chat dispatch `%Incoming{}` to Engine with action `:route_incoming_message`.
- `Zaq.Engine.IncomingMessageRouter` resolves Person identity, honors any explicit event `agent_selection`, resolves the most specific valid routing rule, and returns an executable `%Zaq.Event{}` for `NodeRouter` continuation.
- BO Chat's agent selector is transient event state (`event.assigns["agent_selection"]`, `source: "bo_explicit"`), not a persisted routing rule.
- Email mailbox routing is represented by topic-scoped rules using `channel_config_id + topic_id`.
- Legacy global settings, provider settings, retrieval-channel fields, and IMAP `agent_routing` settings are not routing sources of truth.

Routing precedence:

1. Explicit event `agent_selection` (for example BO Chat selector)
2. Person + retrieval-channel rule
3. Person + topic rule
4. Person + provider rule
5. Person global rule
6. Retrieval-channel rule
7. Topic rule
8. Provider rule
9. Global rule
10. None (workflow-only, source `no_matching_rule`)

Agent-targeting rules and explicit selections must resolve to agents that are active and conversation-enabled; invalid configured-agent references are skipped during resolution.

`Default` in a scoped selector still means inheritance: clearing that rule allows
broader configured-agent rules to apply. It is not the removed built-in Default
Agent. Explicit `None` is terminal. When no eligible rule remains, the router fires
the existing workflow-only event, retains applicable history capture, and does not
admit an agent execution or manufacture an assistant response. Existing configured
assignments and absent/inherited rules are not rewritten by this cutover.

Global settings displays an unset root selection as `Unconfigured`, separately
from the explicit `None` choice. Neither is the removed `Default Zaq Agent`.
BO chat's empty transient selection is `Default (routing)`:
it still follows persisted routing rules, not a synthetic agent. Scoped selectors
retain `Default` (clear/inherit) and their explicit `NONE` override.
Saving Global `None` (value `"none"`) persists a terminal `:none` rule so later
portal bootstrap cannot mistake the deliberate choice for uninitialized routing.
Selecting `Unconfigured` (empty value), generic clear commands and
`System.set_global_default_agent_id(nil)` remove the rule. The default global-ID
getter still returns nil for both absent and None rules; BO opts into
`include_none: true` to project an explicit None separately.

Rule write commands accept a required `rules` list. Each rule carries optional scope keys (`person_id`, `channel_config_id`, `retrieval_channel_id`, `topic_id`), `routing_mode: "agent" | "none" | "clear"`, and `configured_agent_id` for agent mode. Example: `%{rules: [%{channel_config_id: 12, topic_id: "INBOX", routing_mode: "agent", configured_agent_id: 34}]}`. Single-rule updates submit a one-item list; IMAP mailbox saves use the same batch form so selected mailbox rules are updated through one standardized action call.

A rule may specify `write_mode: "insert_if_absent"` for bootstrap. Engine uses the
existing `upsert_rule/3` operation with `on_conflict: :nothing`, the same
changeset/policy validation and a database insert with conflict-do-nothing,
never a read followed by an upsert. Inserted rules return status `"inserted"`;
an existing/concurrent winner returns `"noop"` without being changed. If that
winner disappears before it can be read, `:routing_conflict_retry` is returned.
Unknown write modes and insert-only clear commands are rejected. Omitted or
`"upsert"` write mode retains normal administrative update semantics. This command
extension does not expose another agent tool.

### Messages — Outgoing (`Zaq.Engine.Messages.Outgoing`)

- Canonical struct for all outbound messages.
- Enforce keys: `:body`, `:channel_id`, `:provider`.
- `from_pipeline_result/2` — builds an `%Outgoing{}` from an `%Incoming{}` and a pipeline
  result map; copies routing fields and stores result map in `metadata`.
- When crossing nodes, this payload is typically returned in `%Zaq.Event.response`.

### Notifications Context (`Zaq.Engine.Notifications`)

- Single exit point for all outbound communication from ZAQ.
- `notify/1` — accepts only a validated `%Notification{}` struct.
  - Filters recipients to enabled matching connectors and configured bridges,
    retaining their application-facing platform and connector scope. See the
    [Notifications contract](notifications.md) for eligibility and delivery.
  - Creates a `NotificationLog` record, then delivers inline through Channels.
  - Returns a structured sent/skipped/failed result with final channel details on success.
- `bridge_available?/1` — returns true if a bridge is configured for the given platform.

`NotifyPerson` forwards the receipt's `message_id`, `thread_id`, and opaque
`thread_metadata` through Jido output validation. Metadata must be a map (omission
defaults to `%{}`; explicit `nil` is invalid), with arbitrary keys and nested values
preserved verbatim. Its NimbleOptions field uses `{:map, :any, :any}` because plain
`:map` restricts keys to atoms; Engine and the action do not normalize provider keys.

### Notification Struct (`Zaq.Engine.Notifications.Notification`)

- Build via `Notification.build/1` — validates subject, body, channel format.
- Fields: `recipient_channels`, `sender`, `subject`, `body`, `html_body`,
  `recipient_name`, `recipient_ref`, `metadata`.
- `recipient_ref` type: `{:user, integer()} | {:person, integer()} | nil`.
- Recipient scope and logging follow the
  [Notifications contract](notifications.md); transport resolution stays in Channels.

### Notification Log (`Zaq.Engine.Notifications.NotificationLog`)

- Ecto schema (`notification_logs`); stores payload (subject/body) and delivery audit trail.
- Status lifecycle: `pending → sent | skipped | failed`.
- `create_log/1` — inserts with status `"pending"`.
- `append_attempt/4` — atomic Postgres JSONB `||` append to `channels_tried`.
- `transition_status/2` — enforces valid transitions; uses `update_all` with current-status
  guard for stale-record safety.
- `record_threading/3` / `thread_anchor/2` — persist and resolve the **opaque** threading
  anchor of a **delivered** message. The anchor is the map the delivering bridge returned
  in its receipt, stored and returned verbatim; only the provider bridge interprets its
  keys (for email: `"message_id"`, `"in_reply_to"`, `"references"`, `"thread_id"`).

#### Outbound threading — anchor source of truth (invariant)

The notification center never interprets channel wire formats. Per delivery attempt,
`Notifications.resolve_anchor/2` fetches the prior anchor and passes it down on
`Outgoing.thread_anchor`; the provider bridge (e.g. `Zaq.Channels.EmailBridge`) mints
ids, builds headers, and returns a delivery receipt whose `anchor` the engine persists
on the `sent` transition. Resolution consults two stores in a fixed order:

1. **Primary — `NotificationLog.thread_anchor/2`.** The log is authoritative for the
   outbound chain: it is written by the code that saw delivery succeed, keyed by
   `(recipient_ref, thread_key)`, and only on the `sent` transition (never
   `skipped`/`failed`, so an undelivered message can't become a phantom parent).
2. **Fallback — `Conversations.latest_thread_anchor/4`.** The conversation store
   carries the anchor for a thread ZAQ did **not** start (an inbound email whose RFC
   id we inherited) and for messages persisted before the log path existed.
   `Conversations` has **zero channel knowledge**: the anchor is written at persist
   time by the delivering channel under `metadata["threading"]["anchor"]` and read
   back verbatim (presence is the only filter — the writing channel guarantees the
   anchor is usable). The grouping key and channel type are computed on the
   channels node: inbound envelopes arrive pre-stamped
   (`Incoming.metadata["conversation"]`, written by
   `Zaq.Channels.CommunicationBridge.put_conversation_identity/2`), and the
   Notifications fallback asks the channels node via the `:conversation_identity`
   event — engine modules never call bridge functions directly. Platforms whose
   bridge defines no grouping resolve a `nil` key and skip the lookup.

Both stores hand back the same string-keyed opaque map. Keep the two paths consistent
when editing either — a divergence would re-key a thread or drop the `References` head
(the thread root). Grouping stays `topic || subject` (via
`CommunicationBridge.outbound_conversation_key/4` on the channels node); it is
deliberately not re-keyed to the minted `Message-ID`. Email minting mechanics (Message-ID, References capping, sending domain)
live in the email bridge — see `docs/services/channels.md`. The generic anchor is
the single stored copy (no email-shaped duplicate, no backfill — the feature
shipped with write-time anchors from the start); rows without an anchor simply
don't resolve, starting a fresh chain.

### Welcome Email (`Zaq.Engine.Notifications.WelcomeEmail`)

- `deliver/1` — builds and dispatches a welcome email to a newly created user via
  `Notifications.notify/1`. Skips if the user has no email address.

### Password Reset Email (`Zaq.Engine.Notifications.PasswordResetEmail`)

- `deliver/2` — builds and dispatches a password reset email with a one-time token URL.
  Skips if the user has no email address.

### Ingestion Channel Behaviour (`Zaq.Engine.IngestionChannel`)

- Behaviour contract for document-source adapters.
- Required callbacks: `connect/1`, `disconnect/1`, `list_documents/1`, `fetch_document/2`.
- Optional callbacks: `schedule_sync/1` (polling), `handle_event/2` (event-driven).

### Retrieval Channel Behaviour (`Zaq.Engine.RetrievalChannel`)

- Behaviour contract for messaging platform adapters.
- Required callbacks: `connect/1`, `disconnect/1`, `send_message/3`, `send_question/2`,
  `handle_event/1`, `forward_to_engine/1`.

### Notification Channel Behaviour (`Zaq.Engine.NotificationChannel`)

- Behaviour contract for notification delivery adapters.
- Required callbacks: `available?/1`, `send_notification/2`.

### Data Sources Runtime (`Zaq.Engine.DataSources`)

- Owns durable provider watch-channel runtime state for external data-source webhooks.
- Persists `Zaq.Engine.DataSources.WatchChannel` rows with provider channel ids, resource ids, checkpoints, expiration, operational status, and provider metadata.
- Resolves webhook deliveries by provider `channel_id`/`resource_id`, or resolves provider setup/teardown by config and target source.
- Dispatches metadata-only provider deltas to Ingestion through `NodeRouter.dispatch/1`; checkpoint advancement happens only after Ingestion succeeds.
- Stores provider runtime status (`active`, `error`, `stopped`) separately from user-facing document watch status in Ingestion.

### Watch Channel Renewal (`Zaq.Engine.DataSources.WatchChannelRenewalWorker`)

- Oban worker on the `:channels` queue.
- Scheduled when an active watch channel has `expiration_at`; default lead time is one hour before provider expiration.
- Recomputes public webhook URL from `system.global.base_url` during renewal so URL changes are picked up.
- Creates a replacement provider channel before stopping and deleting the old row.

### Ingestion Supervisor (`Zaq.Engine.IngestionSupervisor`)

- Starts one child process per enabled ingestion `ChannelConfig`.
- Registered adapters: `"google_drive"` → `Zaq.Channels.Ingestion.GoogleDrive`,
  `"sharepoint"` → `Zaq.Channels.Ingestion.SharePoint`.
- Adapters started via `start_link/1`; `:permanent` restart strategy.
- Starts empty without crashing when no configs are found.

### Retrieval Supervisor (`Zaq.Engine.RetrievalSupervisor`)

- Starts one child process per enabled retrieval `ChannelConfig`.
- Registered adapters: `"slack"` → `Zaq.Channels.Retrieval.Slack`.
- Adapters started via `connect/1`; `:permanent` restart strategy.
- `adapter_for/1` — returns adapter module for a provider string or `nil`.

### Channel Adapter Loader (`Zaq.Engine.ChannelAdapterLoader`)

- Shared helper used by both supervisors.
- `children_for/3` — loads enabled configs, maps providers to adapter modules, builds
  Supervisor child specs.
- `load_configs/4` — queries `ChannelConfig.list_enabled_by_kind/2`; logs and returns `[]`
  when no configs found.
- `build_child_spec/5` — returns `[]` (with warning) for unknown providers.

For telemetry modules (`Zaq.Engine.Telemetry`, `Buffer`, `Collector`, workers), see `docs/services/telemetry.md`.

### Schemas

**`Zaq.Engine.Conversations.Conversation`** (`conversations`)

- Fields: `title`, `channel_user_id`, `channel_type`, `channel_config_id`, `status`,
  `metadata`, `user_id`.
- Valid channel types: `mattermost`, `slack`, `bo`, `api`.
- Valid statuses: `active`, `archived`.
- Primary key: UUID (`:binary_id`).

**`Zaq.Engine.Conversations.Message`** (`messages`)

- Fields: `role`, `content`, `model`, `prompt_tokens`, `completion_tokens`,
  `total_tokens`, `confidence_score`, `sources`, `latency_ms`, `metadata`.
- Valid roles: `user`, `assistant`.
- No `updated_at` timestamp.

**`Zaq.Engine.Conversations.MessageRating`** (`message_ratings`)

- Fields: `rating` (1–5), `comment`, `channel_user_id`, `user_id`, `person_id`, `message_id`.
- Unique constraints on `(message_id, user_id)` and non-null `(message_id, person_id)`.
  Person authors are mutually exclusive with BO/channel attribution. Merges retain
  survivor feedback on conflicts and transfer uncontested Person ratings.

**`Zaq.Engine.Conversations.ConversationShare`** (`conversation_shares`)

- Fields: `share_token` (auto-generated, URL-safe base64), `permission` (only `"read"`),
  `expires_at`, `shared_with_user_id`.
- Unique constraints on `share_token` and `(conversation_id, shared_with_user_id)`.

For telemetry schemas (`Point`, `Rollup`) and dashboard contracts, see `docs/services/telemetry.md`.

**`Zaq.Engine.DataSources.WatchChannel`** (`data_source_watch_channels`)

- Fields: `config_id`, `provider`, `target_source`, `target_provider_id`, `target_kind`,
  `channel_id`, `resource_id`, `resource_uri`, `checkpoint`, `expiration_at`, `status`,
  `last_error`, `metadata`.
- Valid target kinds: `file`, `folder`, `collection`.
- Valid statuses: `active`, `error`, `stopped`.
- Unique constraint on `(provider, channel_id)`.

---

## Files

```
lib/zaq/engine/
├── conversations/
│   ├── conversation.ex               # Ecto schema: conversations table
│   ├── conversation_share.ex         # Ecto schema: conversation_shares table
│   ├── message.ex                    # Ecto schema: messages table
│   ├── message_rating.ex             # Ecto schema: message_ratings table
│   ├── title_generator.ex            # Async LLM-based conversation title generation
│   └── token_usage_aggregator.ex     # Oban worker: daily token usage rollup per model
├── messages/
│   ├── incoming.ex                   # Canonical inbound message struct
│   └── outgoing.ex                   # Canonical outbound message struct
├── notifications/
│   ├── email_notification.ex         # SMTP email delivery via Swoosh
│   ├── notification.ex               # Notification struct + build/1 validation
│   ├── notification_log.ex           # Ecto schema + audit trail for notifications
│   ├── password_reset_email.ex       # Password reset email builder/dispatcher
│   └── welcome_email.ex              # Welcome email builder/dispatcher
├── telemetry/                        # See docs/services/telemetry.md
├── channel_adapter_loader.ex         # Shared child-spec builder for supervisors
├── conversations.ex                  # Public API: conversations/messages/ratings/shares
├── data_sources.ex                   # Provider watch-channel runtime coordination
├── data_sources/                     # WatchChannel schema and renewal worker
├── ingestion_channel.ex              # Behaviour contract for ingestion adapters
├── ingestion_supervisor.ex           # Supervises ingestion channel adapter processes
├── notification_channel.ex           # Behaviour contract for notification adapters
├── notifications.ex                  # Public API: notify/1 dispatch pipeline
├── retrieval_channel.ex              # Behaviour contract for retrieval adapters
├── retrieval_supervisor.ex           # Supervises retrieval channel adapter processes
├── supervisor.ex                     # Top-level supervisor for the :engine role
└── telemetry.ex                      # See docs/services/telemetry.md
```

---

## Configuration

SMTP configuration is read from `ChannelConfig` for provider `"email:smtp"`.

For all `telemetry.*` system config keys, see `docs/services/telemetry.md`.

Oban queues used by the Engine:

- `:conversations` — token usage aggregation
- `:channels` — data-source watch-channel renewal provider calls
- `:telemetry` and `:telemetry_remote` — see `docs/services/telemetry.md`

---

## Key Design Decisions

- **NodeRouter for cross-node calls** — BO LiveViews never call `Conversations` directly;
  all calls are routed via `NodeRouter` (prefer `dispatch/1`).
- **Notification payload stored in DB** — subject/body are stored in `NotificationLog`
  before inline delivery attempts so audit records survive delivery failures.
- **Notification dispatch is inline** — callers receive the final sent/skipped/failed status
  and, on success, the channel that was actually used.
- **Atomic JSONB append** — `NotificationLog.append_attempt/4` uses a raw Postgres `||`
  fragment for delivery-attempt audit trails.
- **Conversation title is generated async** — `Task.start/1` so title generation never
  blocks message persistence; title update is broadcast on PubSub.
- **Engine owns provider watch runtime state** — Channels may be DB-less, so provider
  watch-channel ids, checkpoints, expiration, and renewal state live in Engine.
- **Token aggregation via Oban** — `TokenUsageAggregator` enqueues a job per assistant
  message; aggregation is idempotent (overwrites the day's model bucket on each run).
- **Channel adapters registered at compile time** — `IngestionSupervisor` and
  `RetrievalSupervisor` hold a `@adapters` module attribute mapping provider strings
  to adapter modules; adding a new adapter requires only a map entry plus a DB config row.

---

## What's Left

### Should Do

- [ ] Dynamic adapter hot-loading — currently adapters are resolved only at supervisor
      startup; adding/removing a ChannelConfig requires an Engine node restart.
- [ ] Conversation pruning — no lifecycle management for old conversations; storage grows
      unbounded.

### Nice to Have

- [ ] Notification channel adapter for Slack/Mattermost direct messages
