# Extension Action exchange

The shared wire definition is [`priv/proto/gateway.proto`](../../priv/proto/gateway.proto).
This document defines the optional `actions.v1` capability. The Engine's
Extension runtime implements its admission, execution and receipt ledger;
a health-only streaming peer remains supported without Action access.

## Discovery and execution

`ListActions` returns metadata for Registry tools and private Extension Actions:
stable `key`, human-readable `name`, description and optional Action version.
Entries are sorted by key. `page_size`
zero selects 50; 1–100 is accepted. `page_token` is the previous page's final
key, used as an exclusive cursor, with a maximum of 256 UTF-8 bytes. An empty
`next_page_token` ends enumeration. The catalog is not a durable snapshot.

`DescribeAction` returns that metadata plus an input JSON Schema and an optional
output JSON Schema, exported from the Action's declarations through
`Jido.Action.Schema`. An undeclared output schema is absent, not `{}`.
Registry membership is the discovery boundary; not every Action in the codebase
is exposed. Neither operation accepts an Elixir module name.

`ExecuteAction` takes a Registry key, a strict UTF-8 JSON object in
`arguments_json`, and an explicit `SYNC` or `ASYNC` mode. Unspecified and unknown
modes fail. `timeout_ms` is required for all three operations and must be between
1 and the negotiated maximum. It starts when the stream reader receives the
encoded message, includes decoding, dispatch and serialization, and is not
renewed by RELAYED. A request whose deadline has already passed at admission does
not start a worker.

With `actions.execution-timeout.v1` selected alongside `actions.v1`, Execute
requests may set `interrupt_on_timeout: true`. ZAQ gives Jido the remaining
`timeout_ms` budget when it starts the Action. Other operations and peers that
did not select the capability cannot set the flag; ZAQ rejects these requests
before dispatch. Omission or `false` leaves `timeout_ms` waiting-only.

ZAQ uses confidential Engine Events, preserves the invocation ID as `trace_id`,
and resolves the key through the Extension catalog. `ActionContract.execute/4` normalizes
arguments and invokes Jido with retries disabled. ZAQ creates trusted service
context with explicit permission opt-ins; no actor, permission flags, module,
callback, destination node or execution options are accepted from wire context.
Domain policies and credential resolution still apply. Existing Actions retain
their owning service calls; HTTP executes on Channels. Gateway owns commercial
authorization, signatures, result interpretation and business retries.

Results are strict JSON values encoded in `result_json`. Duplicate object keys
and malformed UTF-8 are rejected, including colliding atom/string result keys.
Existing atom-valued Action enums encode as JSON strings through Jason; no
untrusted strings are interned as atoms beyond the Action's declared schema.
Arbitrary Erlang terms
must not be stringified, atomized from input, or truncated into successful results.
Binary bodies require an Action-defined Base64 representation. HTTP statuses,
including non-2xx, belong to the HTTP Action result, not the transport error code.
Schema export is descriptive; it does not promise semantic version compatibility.

## Gateway configuration and settings

These Actions use the existing `actions.v1` capability. Discover them by key or
describe their schemas before use. They are outside the configured Agent tool registry.

- `system.read_public_config` accepts `{"key":"user_portal_base_url"}` and returns
  `{"value":"https://portal.example"}`. This is the effective boot configuration from
  `USER_PORTAL_BASE_URL`. Updating the environment requires restarting ZAQ.
  The Action checks the key against its allowlist and returns the configured
  value unchanged. Gateway validates the URL before using it.
  The value identifies the portal; it does not identify a ZAQ installation or
  convey trust in any signing key. Gateway appends contract-defined endpoint
  paths such as `/api/gateway/v1/bindings/enroll` to the configured base.
- `system.read_setting` accepts `{"key":"installation_state","decrypt":true}`.
  Both fields are required. Absent entries return `{"found":false}`; present
  entries return `{"found":true,"value":"..."}`. With `decrypt: false`, the
  result is the stored string, including ciphertext if the value was encrypted.
  With `decrypt: true`, plaintext, invalid ciphertext and unavailable keys all
  fail the read of a present value.
- `system.write_setting` takes `key`, `value` (string) and `encrypted` (boolean);
  all are required. `encrypted: true` encrypts before storage. Successful writes
  return `{}` after an ordinary atomic upsert. If writes overlap, the last write
  to the row wins. ZAQ does not store a separate encryption-mode field.

Keys are 1–128 lowercase ASCII letters, digits, underscores, dots or hyphens
and start with a letter or digit. The negotiated complete-envelope bounds
apply to requests and replies. Gateway owns any Base64 encoding needed to carry
binary data as a string. PostgreSQL text cannot store a literal NUL; encode
values containing it before using clear storage. Empty strings are stored as
values, distinct from absence.

State belongs to the ZAQ database and its configured authenticated gateway
deployment. The settings Actions use keys as supplied unless trusted caller
context provides a prefix. Extension supplies `system.extension.gateway_state.`.
Reconnects and credential handover retain this namespace; request arguments
cannot select a different prefix or access other ZAQ settings. Use separate
ZAQ databases for separate trust domains. Gateway must select the intended ZAQ
stream when multiple installations are connected.

An execution failure such as a crypto failure uses the existing `ACTION_FAILED`
outcome. It does not mean the entry is absent. On an explicit enrollment retry
after an uncertain write, read the persisted key first, use it if present, and
generate a new one only on a successful absent read. A prior write can still race
that read and the next write. Surface read failures or inconsistent state for
operator reconciliation, starting with another read. Never replay a write
automatically. See
[settings custody and backups](system-config.md#gateway-settings-custody).

## Protected Gateway enrollment state

Streams selecting `enrollment.state.cas.v1` can access the dedicated encrypted
enrollment record. The Actions take no key and cannot access ordinary settings:

- `system.read_enrollment_state` takes `{}`. It returns `{"found":false}` only
  for an explicitly initialized empty profile. A populated profile returns
  `{"found":true,"revision":"1","state":"…"}`.
- `system.compare_and_write_enrollment_state` takes `expected_revision` (a
  canonical positive signed-64-bit decimal string or `null` for initialization)
  and `state` (at most 48 KiB of opaque UTF-8 bytes). Success returns the new
  `revision`; a failed comparison returns `{"error":"revision_conflict"}` and
  leaves the state intact. Identical bytes still advance the revision.

Negotiation requires a 65,536-byte Action reply and Extension envelope
limit or larger; the encoded read JSON may use at most 65,024 bytes.
A failed read cannot establish that the identity is missing. A lost
write reply does not authorize replaying network or file operations; reread
state and revision before deciding how to reconcile.

## Outbound HTTP management

These Actions also use `actions.v1`. The authenticated gateway for this ZAQ
database may manage HTTP providers and credentials it creates. This scope
survives reconnects and changes to stream certificates. Existing BO-created
records do not enter the scope, and callers cannot assign the scope in Action
arguments. The Actions are outside the configured Agent tool registry.

| Action | Arguments and success result |
| --- | --- |
| `system.read_public_config` | `{"key":"custom_authorization_schemes"}` returns `{"value":[...]}`. |
| `system.replace_http_authorization_schemes` | `{"schemes":["GatewayEnrollment"]}` returns the saved `{"schemes":[...]}`. An empty list disables all custom schemes. |
| `system.read_http_allowed_methods` | `{}` returns the effective `{"methods":[...]}`, including defaults when unset. |
| `system.replace_http_allowed_methods` | `{"methods":["GET","HEAD","OPTIONS","POST"]}` returns the saved `{"methods":[...]}`. The Extension-only write requires a nonempty list of supported methods. |
| `http.list_providers` | `{}` lists scoped providers. Use `id` for a single lookup or `after_id` for the next page. |
| `http.save_provider` | Takes `name`, `authorization_scheme`, `host_patterns`, `enabled`, and optional `id`. Returns the saved provider metadata. |
| `http.delete_provider` | Takes `id`. Returns `{"deleted":true}` if removed. Delete referencing credentials first. |
| `http.list_credentials` | Takes `provider_id` plus optional `id` or `after_id`. Returns only credential IDs, names, and provider IDs. |
| `http.save_credential` | Takes `provider_id`, `name`, `token`, and optional `id`. Returns `id`, `name`, and `provider_id`. For replacement, supply the existing `id`. |
| `http.delete_credential` | Takes `provider_id` and `id`. Returns `{"deleted":true}` and invalidates the reference for later dispatches. |

List results have `items` and, when there is another page, `next_after_id`.
Pages contain at most 50 records. An `id` filter takes precedence over
`after_id`; a missing or unauthorized ID returns an empty list. A credential
list for an unavailable provider returns `{"error":"not_found"}`.

Schema violations use the existing `INVALID_ARGUMENT` failure. Domain errors
use a result object with an `error` field. The operation's output schema
enumerates its error values, including `not_found`, `name_taken`,
`provider_in_use`, `invalid_configuration`, and storage or encryption failures.

The global scheme and method updates each replace only their own allowlist.
Each replacement is atomic and last-write-wins between the gateway and BO.
Providers and their allowed hosts are managed separately; all outbound HTTP
policy still applies.

Send plaintext tokens only as `token` arguments to `http.save_credential` on
the authenticated stream. ZAQ encrypts them in Connect storage and never
returns them in management results. Use the returned ID as `credential_id`
in `general.http_request`; literal Authorization headers remain invalid.
Credentials survive restarts and are not deleted when a request is sent.
The gateway decides when to retire them and whether an enrollment attempt
should be repeated. After a disconnect or timeout, read back the current
policy or scoped metadata before deciding how to reconcile. Metadata cannot
confirm which token is stored; if needed, explicitly replace the token on the
confirmed ID. ZAQ does not automatically replay writes or HTTP requests.

## Negotiation

Both peers must select `actions.v1` during the existing Hello exchange. ZAQ offers
the limits below; Gateway selects a value no larger than each offered value and
the selected envelope ceiling. Every field is required and nonzero. ZAQ rejects
inconsistent limits before executing any Action. Unknown optional capabilities
are not selected. A peer selecting only `health.v1` remains supported and must
not send Action requests or receipts.

| Limit | ZAQ offer | Valid selected minimum |
| --- | --- | --- |
| `max_concurrent` | 8 | 1 |
| `max_unreceipted_replies` | 32 | 2 |
| `max_unreceipted_bytes` | 67,108,864 | `max_reply_envelope_bytes + 512` |
| `max_timeout_ms` | 60,000 | 1 |
| `max_json_depth` | 32 | 1; never above 64 |
| `max_reply_envelope_bytes` | min(8,388,608, envelope ceiling) | 512 |
| `receipt_timeout_ms` | 60,000 | 1,000 |

The existing Global gRPC setting defaults to 64 MiB. Its negotiated envelope
ceiling bounds all complete encoded protobuf envelopes. Reply limits count the
entire encoded `ZaqEnvelope`, excluding the five-byte gRPC prefix, HTTP/2 headers
and TLS overhead. JSON depth counts an outer object/array as one; scalars add no
depth. No gRPC compression is negotiated by this capability.

## Correlation and outcomes

Action request IDs are canonical lowercase hyphenated UUIDv4 strings, globally
fresh across stream generations. The same envelope ID appears on RELAYED,
terminal reply and receipts. Replies can complete out of order across IDs.

SYNC sends one terminal reply. ASYNC is valid only for execute and sends RELAYED
after successful dispatch, before its terminal reply. RELAYED means neither
successful validation nor completed side effects. List and describe always send
one terminal reply. Failures before successful dispatch send only a failure.

A duplicate ID that is still executing, awaiting completion or awaiting any
receipt causes `ProtocolError.INVALID_ENVELOPE` and closes the stream. It never
produces a second ActionReply that could settle the original invocation. Invalid
UUIDs, absent/unknown operations and Action messages without negotiated capability
likewise cause an explicit protocol error and closure. Valid requests with invalid
arguments or unknown keys receive an ActionFailure when reply capacity is available.
Fresh IDs are mandatory even after receipt; bounded memory is not durable deduplication.

`effects_may_have_occurred` is conservative: false only when execution has not
started. An Action error, serialization failure, oversized result or deadline
after dispatch must not be interpreted as proof that no side effects occurred.
No failure code grants permission to retry automatically. Safe messages exclude
arguments, credentials, raw Action errors, stack traces and transport internals.

For `general.http_request`, `ActionFailure.http_not_dispatched_reason` can
provide a narrower guarantee: ZAQ rejected this invocation before sending any
outbound HTTP request. The failure still uses `ACTION_FAILED` and
`effects_may_have_occurred: true` because the Action itself started. No
capability change is required; older peers can ignore the optional field.

- `HTTP_INVALID_REQUEST`: local HTTP request validation failed.
- `HTTP_METHOD_NOT_ALLOWED`: the outbound HTTP method allowlist blocked it.
- `HTTP_CONFIGURATION_REJECTED`: local policy or credential preparation rejected it.
- `HTTP_DNS_FAILED`: the explicit destination lookup before HTTP dispatch failed.

An absent, unspecified or unknown reason provides no no-dispatch evidence.
Transport errors, deadlines, lost replies and response validation failures do
not set the field. This guarantee applies only to the correlated invocation,
not any earlier attempt.

## Credits and receipts

Every ActionReply has a stream-wide sequence starting at one and increasing by
one in send order. Sequences do not restart per invocation. Gateway must promptly
receipt every reply, including RELAYED, with the same ID and sequence. A receipt
confirms transport consumption, not business acceptance, signature verification
or durable storage. Health, Hello, receipts and protocol errors do not consume
Action reply credits and are serviced independently of Action work.

Before admission, ZAQ reserves one reply slot and `max_reply_envelope_bytes` for
the terminal reply. ASYNC additionally reserves one slot and 512 bytes for RELAYED.
The actual encoded reply replaces its reservation on emission; surplus bytes are
released then. Only its exact receipt releases the remaining bytes and slot.
Reservations plus sent-but-unreceipted replies must stay within both selected
budgets. Running worker count must stay within `max_concurrent`.

A known rejection, including a full worker pool or insufficient credit for the
normal reply reservation, reserves one reply slot and 512 bytes.
If even that reservation cannot fit, ZAQ sends the credit-independent
`ProtocolError.RESOURCE_EXHAUSTED` and closes the stream; it does not buffer
unbounded rejection replies. A result larger than the reserved reply ceiling is
replaced with RESULT_TOO_LARGE within the same terminal reservation. Failure
envelopes must fit 512 bytes. No partial result or application fragmentation exists.

An inbound message that exceeds the negotiated envelope ceiling is rejected
before protobuf decoding. Its stream-level RESOURCE_EXHAUSTED error has no
request ID because the rejected message was not decoded.

The receipt deadline starts when the runtime hands the reply to its single
writer. This also bounds a blocked send; Gun's send acknowledgment proves queueing,
not peer receipt. Only one reply at a time is handed to that writer.

Receipts for zero, unknown, already receipted or mismatched sequences/IDs are
protocol violations and close the stream without releasing unrelated credits.
Gateway likewise rejects missing, repeated, skipped or non-increasing reply
sequences and impossible outcome transitions. Reliable ordered gRPC needs no
duplicate-receipt recovery. A sent reply not receipted within `receipt_timeout_ms`
closes the stream. Generation teardown releases transport reservations, not
execution capacity for workers that are still running. An Engine-owned task
pool retains their invocation IDs and execution capacity even if the Extension
runtime itself restarts.

## Deadlines and disconnection

ZAQ emits one DEADLINE_EXCEEDED terminal reply when its waiting deadline expires.
By default the Action can keep running. With `interrupt_on_timeout: true`, Jido
also attempts to interrupt its Action runner. Interruption is best effort:
a submitted database statement or an HTTP peer can still finish. This reply
does not confirm rollback or that effects have stopped. Execution capacity
stays occupied until the dispatch worker exits. A late completion is discarded,
never emitted as a second terminal.

Gateway local timeout may occur first. It stops delivering outcomes to the caller
but retains bounded, generation-fenced bookkeeping for the ID until terminal reply
or disconnect. It continues consuming and receipting valid RELAYED/terminal replies.
Timed-out records still count against its pending admission budget, so repeatedly
timing out cannot accumulate unlimited tombstones. After a terminal reply, no
tombstone is needed because no second terminal is permitted. Unknown replies or
outcomes from an old generation cannot resolve a new invocation.

Disconnect makes unresolved outcomes unknown and does not request interruption.
Reconnection starts a fresh Hello, sequence and credit ledger. The transport
provides no automatic invocation replay, durable execution or exactly-once execution.

## Verification and HTTP scope

`test/zaq/engine/extension/action_stream_test.exs` exercises the encrypted stream's
discovery, execution, credits and rejection behavior. `action_http_test.exs` uses
the real HTTP Action, NodeRouter and Channels with a controlled external server
to verify concurrent completion, deadline accounting, confidentiality and old-stream
fencing. Confidential HTTP context propagates through both Channels and Engine
preparation events. Other Actions retain their own existing context contracts.

`action_wire_test.exs` checks ten independent golden envelopes shared with the
Rust gateway, including byte-preserved JSON numbers above 2^53. The opt-in
`rust_interoperability_test.exs` runs a real gateway Action probe: set
`GATEWAY_BINARY` and `GATEWAY_ACTION_PROBE_BINARY` to built binaries and run with
`--include commercial_gateway`. The probe deliberately executes benign
`arithmetic.add` twice, once in each mode.

With a matching Gateway revision, the same Rust interoperability suite runs
`action_probe --system-settings` against an isolated ZAQ database transaction.
It checks Action discovery, the portal URL, clear and encrypted state, explicit
decryption, overwrite and Health over the authenticated local stream.

The `handover_fixture` test is separately opt-in. It uses Gateway's
`zaq_handover_fixture` test executable (`GATEWAY_HANDOVER_FIXTURE`) and
`gatewayctl` (`GATEWAY_CTL_BINARY`) to hold a real Action across leaf renewal
and CA rollover. It verifies that the original result completes on the old
stream and that new CLI calls route to the successor.

Action exchange does not change the HTTP Action's decoded/truncated response
defaults or merge the separate raw-response work. Signed portal byte fidelity,
raw Base64 HTTP responses and distributed channel-only transport proof remain
separate integration requirements. No commercial policy executes in ZAQ's relay.
