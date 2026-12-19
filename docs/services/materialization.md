# Materialization Service

## Overview

`Zaq.Materialization` redeems signed, JSON-safe handles for records whose content is
available from another service role.

Records carry metadata plus optional `materialization_handle`. The handle is a signed
bearer locator: possession is enough to redeem content because handles are only disclosed
on Records after the data-source boundary authorizes `read` access. It contains only:

- `v` — handle version
- `type` — allowlisted materializer key
- `locator` — materializer-specific primitive fields

Handles intentionally do not contain destination roles, actions, modules, credentials,
actors, or permission decisions. Do not mint or expose a materialization handle for a
Record until its caller is authorized to read that Record; redemption does not re-check
provider ACLs.

Record provenance v2 binds the exact opaque handle alongside source facts, so
substituting another valid handle invalidates that Record's provenance. This does
not change handle redemption into a policy or permission check. Current source
identity/revision verification remains separate; see
[signed source identity](ingestion.md#signed-source-identity).

`Zaq.Events.TrustedContext` is the only reusable projection of that runtime context across
role and bridge boundaries. It retains the canonical actor and literal
`skip_permissions: true`; credentials, arbitrary event options, request parameters, and
runtime module overrides are not transported. Event builders may consume local router and
config dependencies without storing them in the transported context.

Document materializers mark their content and metadata role events confidential,
including child download dispatches. The flag comes from trusted event construction,
not a locator or provider payload, and keeps identifiers and bytes out of the router's
observer stream. It adds no authority or redemption-time policy check.

## Flow

1. A source adapter returns an unmaterialized `%Zaq.Contracts.Record{}` with
   `content: nil` and `materialization_handle`.
2. JSON/tool serialization preserves the signed handle.
3. `Zaq.Materialization` verifies the handle and looks up the materializer type in
   `Zaq.Materialization.Registry`.
4. `Zaq.Materialization` validates per-redemption options against the handler's
   declared option list. Options must have string keys; atom keys and undeclared keys
   are rejected as `:invalid_materialization_options`, not normalized.
5. The trusted handler validates the locator and builds a fixed `%Zaq.Event{}` through
   role event helpers.
6. `NodeRouter` routes by role to any node running that service.
7. Returned content is normalized into `%{record: %Zaq.Contracts.Record{}}`.

## Data Source Documents

`data_source_document` is implemented by
`Zaq.Channels.Materializers.DataSourceDocument`.

Locator fields:

- `provider` — provider key, validated again by Channels when `config_id` is present
- `file_id` — provider document identifier
- `config_id` — optional explicit data-source configuration
- `document_mime_type` — optional source MIME type for export decisions

Per-redemption options:

- `document_mime_type` — optional source MIME type when the caller needs to override or
  supply representation metadata outside the signed locator.
- `export_mime_type` — optional requested export MIME type. This is request-time
  representation state, not document identity, so it is passed separately from the
  signed locator. When present it overrides any configured default for the source
  MIME type.

`data_source_document` declares `document_mime_type` and `export_mime_type` in
`materialization_options/0`; validation is centralized in `Zaq.Materialization`.

The handler always dispatches `:data_source_download_document` to the Channels role via
`Zaq.Channels.Events`; callers cannot select another action. Channels passes the normalized
trusted context to data-source file callbacks as a separate argument rather than embedding
identity or permission flags in provider parameters.

Pass the complete `GetDocument.record` to `DownloadDocument` to retain its
metadata while fetching content. The materializer verifies the Record and
matches its signed provider, configuration and file identity to the handle.
The result retains the provenance and ancestry without retrieving metadata
again. The downloaded MIME type may describe a different representation,
such as a spreadsheet exported to CSV. Names, URLs and MIME types are
descriptive. Index grants are reconciled separately from the source.

Record references without a signed `parent_ids` claim are rejected, including
references persisted by earlier workflow runs. Restart such a run to acquire
fresh Records rather than resuming it from the old reference.

Back Office previews and queued ingestion resolve source coordinates to a fresh
Record before materializing it. The lookup matches the requested provider,
configuration, and file ID against the fresh Record's verified provenance after
the source read check. These paths do not redeem handles persisted by earlier
releases. Raw preview references are viewer-bound and carry the source identity;
the raw request repeats the source access check.

## Communication Media

`communication_media` is implemented by
`Zaq.Channels.Materializers.CommunicationMedia`.

Communication history stores durable source metadata, not handles. Channels
builders use `source_metadata/3` and `issue/4` with the same normalized locator.
Confidential history hydration reconstructs a lazy Record and newly issues its
handle without downloading bytes. Handles are deterministic signed locators, not
node-local references or expiring tokens: reissuance need not change their bytes.
Runtime aliases are separate and scoped to the logical agent server. Redemption
still validates the actor and current connector, and IMAP still checks UIDVALIDITY.

Locator fields include `provider`, `reference`, optional display metadata
(`name`, `mime_type`, `media_kind`, `size`), optional config provenance
(`channel_config_id`), and source provenance (`source_author_id`,
`source_channel_id`, `source_message_id`). Canonical history hydration adds a
version-1 `canonical_attachment` claim binding the canonical `transcript_id` and
`message_id`. This runtime claim is signed but never persisted into source metadata.
Each redemption reads that exact message through Engine's existing `:conversation`
event with `action: :canonical_message`, using the trusted event actor. Engine
reuses the transcript-read policy and returns its sanitized message projection.
Channels then checks the returned placement and matches the stored attachment's
identity and complete normalized durable source against the signed locator before
dispatching `:materialize_record`. Read failures, missing/ambiguous attachments and
source mismatches fail before provider I/O. The original author remains provenance,
not the permission decision: any current authorized transcript reader can download.
Revoking all effective read grants invalidates future canonical downloads, including
the uploader's, while a surviving manual grant remains effective.

Unscoped handles retain the author-ID check and explicit trusted-internal
`skip_permissions: true` compatibility. A present invalid/unknown canonical claim
never falls back to that legacy policy, even with permission bypass. Existing rich
stored descriptors gain scoped handles through fresh authorized hydration; legacy
display-only descriptors remain unavailable. Deploy the updated materializer on all
executing roles before issuing scoped handles; old unscoped handles retain their old
restrictions until rehydrated. Signed provider provenance still routes the existing
fetch, and model arguments cannot override it. Authorization cannot retract bytes
already delivered.

IMAP email attachments use the same `communication_media` materializer. Their
locator additionally binds `mailbox`, `uid_validity`, `uid`, MIME `section`, and
transfer `encoding`. Email redemption routes to the exact enabled
`channel_config_id`, verifies it is an `email:imap` config, rechecks current
`UIDVALIDITY`, fetches one `BODY.PEEK[section]`, decodes supported transfer
encodings, and returns a materialized file `Record`.

## Disk Documents

`disk_document` is implemented by `Zaq.Storage.Materializers.DiskDocument`.
Disk Records use the bundled extension mappings, including `audio/mp4` for M4A,
`audio/ogg` for OGG and OGA, and `audio/flac` for FLAC. Storage returns the
authorized file's name and MIME type alongside its bytes. Audio bytes are
base64-encoded, and Materialization retains the encoding in Record attributes.
No ingestion document is required.

Locator fields:

- `file_id` — the stable Storage entry id, the same id `Zaq.Channels.DiskBridge`
  puts on every disk record it returns
- `config_id` — optional Disk data-source `ChannelConfig` id. Storage reads the
  current persisted config at redemption time and fails closed if the config is
  disabled, missing, or ambiguous.

Per-redemption options:

- `document_mime_type` — accepted for cross-source compatibility with data-source
  document redemption. Storage currently ignores it and returns the raw disk bytes.
- `export_mime_type` — accepted for cross-source compatibility with data-source
  document redemption. Storage currently ignores it until export conversion is implemented.

The Disk handler dispatches byte reads to `:materialize_document` on Storage.
Trusted callers can set `:materialization_max_bytes` in the redemption context.
Storage authorizes the file before reading and returns `{:error, :file_too_large}`
when the bytes exceed that limit. The context follows nested handles to Disk.
When a verified Disk handle is scoped to a data-source configuration and
canonical fields are requested, the materialization registry routes acquisition
to Channels. Channels assembles the Record using Disk entries and effective
Storage grants. The nested Disk handle redeems the bytes through Storage.

## Extension Rules

To add a new materializable source:

1. Add a handler implementing `Zaq.Materialization.Handler` in the owning service context.
2. Register a stable string key in `Zaq.Materialization.Registry`.
3. Declare supported per-redemption options through `materialization_options/0`.
4. Validate all locator fields strictly in the handler.
5. Build fixed role events through the owning role's event helper.
6. Add tampering, malformed input, registry, option validation, and role-routing tests.

Do not expose bridge modules, destination roles, action names, file paths, credentials, or
permission claims in handles.
