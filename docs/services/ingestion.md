# Ingestion Service

## Overview

The Ingestion service processes documents into searchable, embeddable chunks stored
in PostgreSQL with PGVector. It uses tracked Oban jobs for ingestion and supports
hybrid search (full-text + vector with RRF fusion), real-time job status via PubSub,
and a Python-based pre-processing pipeline for PDF, DOCX, PPTX, XLSX, CSV, and image files.

---

## Pipeline Flow

```
Canonical records or signed downloads
  → IndexDocument                          ← authorize and enqueue a tracked Oban root
  → IngestBatchWorker                      ← expand folders or batches through Channels
  → IngestWorker                           ← ConvertDocumentToMarkdown → ChunkContent
      → persist prepared chunks and enqueue children atomically
  → IngestChunkWorker                      ← GenerateEmbeddings → StoreEmbeddedChunks
      → persist indexing results; Oban acknowledges worker completion
  → ReconcileJobsWorker                    ← publish durable IngestJob progress
```

---

Back Office, Agent, workflow, and watch requests use `IndexDocument`. Lazy
files are downloaded through Channels; signed materialized files reuse their
supplied content. Disk sources also use Channels. `GetJobStatus` reports
progress for the root and its descendants. Older queue payloads with an
unsupported job version are cancelled and must be enqueued again.

When upgrading an existing deployment, stop the application nodes before
applying the migrations that remove the mirrored chunk state. Start all nodes
with the new code before resuming the queues. The migrations retain existing
ingestion summaries and link current-version jobs that are still in Oban.

## Convert a downloaded document without indexing

The [`ConvertDocumentToMarkdown` Action](../../lib/zaq/agent/tools/ingestion/convert_document_to_markdown.ex)
accepts the materialized `record` returned by `DownloadDocument`. It uses the
downloaded representation (including its MIME type and base64 encoding), not the
source service's original document type. A Record without content must be
downloaded first. Conversion does not fetch the source, create an ingestion job,
or write to the knowledge base.

- **PDF:** `image_handling: "describe"` uses the PDF pipeline's vision descriptions.
  This is the PDF default. Missing vision credentials cause conversion to fail
  rather than return text-only Markdown. Existing ingestion can still fall back
  to text-only output.
- **DOCX, PPTX, XLSX:** `image_handling: "ignore"` drops embedded image references
  without calling a vision model. Captions, text, and tables remain. This is the
  Office default. Use `image_handling: "describe"` to include descriptions of
  embedded raster images. Explicit description requires usable vision credentials
  before conversion starts, even for image-free files. Failed or partial
  descriptions return an error.
- **CSV and Markdown:** omit `image_handling`. Unsupported formats and explicit
  modes return errors; standalone images and image export are not supported.

The Action limits decoded input to 20 MiB and Markdown output to 5 MiB. To save
the result, pass `content`, `name`, and `mime_type` to `CreateDocument` with an
explicit destination provider and folder. In Agent tool calls, pass any
[scoped content reference](agent.md#composed-action-execution-zaqagenttoolsactioncontract)
unchanged. The `source` field is descriptive metadata, not authorization to
write. Do not expose conversion workflow history to users who are not authorized
to read its source content.

Ingestion and standalone conversion share downloaded-format selection, scratch
staging, and file converters. Downloads marked `utf-8` already contain text.
Base64 is decoded internally with the standard alphabet, so raw binary bytes
never become a workflow output. The shared decoder accepts wrapped or unpadded
standard Base64 and rejects malformed data.

Office ingestion describes embedded images when Image-to-Text is configured in
System settings. It uses the configured credential, endpoint and model, plus the
active `image_to_text` prompt template. Like PDF ingestion, automatic Office
conversion skips image descriptions when no API key is available, including
when the provider uses no authentication. Standalone `ignore` mode skips vision.

The [DOCX](../../lib/zaq/ingestion/python/steps/docx_to_md.ex),
[PPTX](../../lib/zaq/ingestion/python/steps/pptx_to_md.ex) and
[XLSX](../../lib/zaq/ingestion/python/steps/xlsx_to_md.ex) converter wrappers
accept description, extraction and report options for single-file and folder
conversion. `describe_images: true` produces described Markdown and a
`<output>.result.json` report; temporary images are removed. `images_dir` is a
separate extraction mode that retains caller-owned assets. The modes are mutually
exclusive. Options include API key, endpoint, model, custom/system prompts,
request timeout, response cleaning and progress callbacks. Description failures
preserve existing Markdown outputs; reports retain structured error details.

The [Python fetch task](../../lib/mix/tasks/zaq.fetch_python.ex) bundles the shared
Office helpers with the converters at the
[committed revision](../../priv/python/crawler-ingest.revision). CI and Docker
use this same fetched bundle.

---

## Chunk supplied content without indexing

`ChunkContent` accepts UTF-8 `content` up to 5 MiB and a `format` of `markdown`
(default) or `text`. It uses the same indexed chunk preparation and metadata
builder as queued ingestion. Pass the conversion Action's
`content` directly as Markdown.

The `chunks` list is in source order with one-based `chunk_index` values.
Each chunk includes its searchable `content`, token count, section path and
metadata, and separate `embedding_input` enriched with section context.
Source locators in `metadata.start` and `metadata.end` use `P<page>|L<line>`.
Use `chunk_index`, not the generated section ID, to correlate results across
steps. A successful empty list means there is no searchable text, not an
ingestion failure. This Action does not read files or create documents or jobs.
Workflow history may retain both text fields; limit run access to authorized
readers.

## Generate embeddings without indexing

`GenerateEmbeddings` requires `texts`: an ordered list of 1–16 non-blank UTF-8
strings, each at most 64 KiB. For one text, pass `{"texts": ["Hello"]}`.
To embed the output of `ChunkContent`, send the
ordered `embedding_input` values as `texts`. Keep the same ordered chunk list
to map each result's one-based `index` back to its `chunk_index`, especially
when sending a subset. Duplicate text is not deduplicated.

The Action uses the configured provider and does not write documents or
vectors. It makes one request per input; size workflow timeouts for sequential
requests. A result with `status: "ok"` contains the `vector`, validated
`dimension`, and the provider-reported `model` (or the requested model if
the provider omits it). Other results contain an error code and, for provider
HTTP errors, the status code without the response body.

Provider errors do not discard successful vectors. On a rate limit, the
failing result and all `not_attempted` results carry `retry_after_seconds`.
Filter those positions and retry them after the delay. Workflow history may
retain input text and vectors; limit run access to authorized readers.

Single-chunk ingestion uses the same provider response handling and retry delay.
The worker snoozes the affected job on a rate limit; the Action reports the
delay per input and leaves retry scheduling to its caller.

## Store embedded chunks

`StoreEmbeddedChunks` writes to the shared index. The workflow must carry a
trusted actor for a current Back Office super admin. A signed source Record
identifies the document; a read handle or an actorless workflow does not grant
indexing access.

Pass the whole `GetDocument.record` as `DownloadDocument.record`, then pass the
materialized Record to conversion and storage. The download checks that the
provenance and handle name the same source. The upstream metadata travels with
the bytes, without a second metadata lookup.
Start storage with a new UUID as `attempt_id`, that `record`, converted
`markdown`, and up to 16 `items`. Each item pairs a `chunk` from `ChunkContent`
with its successful `embedding` result. Set `embedding.chunk_index` to the
original chunk index after mapping the embedding result's batch `index` back
to the submitted chunk. Keep the model, dimension, and vector in the embedding.

Setup verifies `provenance_ref` and uses source identity and ancestry from the
signed claims. Filename, URL, and MIME type are descriptive and may be edited.
The seal does not cover the generated Markdown, chunks, or vectors.

Indexing existing documents leaves their grants alone. Creating a source-backed
document schedules a separate permission sync. Until that succeeds, the new
document has no grants for ordinary readers. Permission changes and watch
notifications reconcile grants through the same sync without waiting for
embedding. A complete empty projection revokes grants; a failed or incomplete
read leaves the current projection intact.

Send later batches or retry failed indices with the same `attempt_id` and
`items` alone. A committed index returns `already_stored` on replay. Errors on
one item do not undo other writes, and a newer refresh fences the previous
attempt. The configured model and dimension must still match the attempt;
start a new refresh after changing either. The Action does not call the
embedding provider.

### Index Channels records with `IndexDocument`

Pass a UUID in `attempt_id` and either one signed `record` or a nonempty
`records` list. A Record can be a folder, a lazy file from Channels, or a
downloaded file. Workers reload lazy files and download through Channels.
Folder and bulk requests expand into tracked file jobs, deduplicated by
signed source identity. Disk files use the Disk Channels provider.

Back Office, agents, workflows and automated watches use this Action.
Agent and workflow access requires a current Back Office super admin. Back
Office passes its authenticated actor and rechecks provider access, and watch
delivery uses source-bound authority that is rechecked before downloading.

Each file receives one refresh UUID. Workers and standalone Actions share the
same conversion, chunking, embedding and storage operations. Inputs live
in private storage tied to their job; Oban arguments and status contain
references and progress. Queued PDF conversion can fall back to text when
image descriptions are unavailable unless `image_handling: "describe"` was
explicitly supplied. Source files are limited to 20 MiB after decoding for
both standalone and queued conversion. A batch can include up to 28 MiB of
materialized record content in total, measured as supplied before decoding.
Converted Markdown is limited to 100 MiB for queued preparation and storage,
and 5 MiB for standalone processing.
Rate limits snooze the affected chunks. An empty
document fails before replacing the index. Incompatible queued jobs must be
enqueued again.

The Action returns `root_job_id`. Repeating the same attempt and input
returns the same ID while the job is retained. Use
[`GetJobStatus`](engine.md#background-job-status) for aggregate status or
per-file results. `document_id` is available after storage begins, and
`successful` indicates that the entire tree has completed successfully.
In Back Office, the jobs drawer shows the requester's recent batch expansions,
including failures before any file job is created. Once a batch has expanded,
the file jobs show the individual indexing results.

#### When to reserve a refresh

Reserve early when a chain is known to end in an index write. Call
`ChunkRefresh.reserve/3` on the Ingestion role as soon as you have the signed
source identity, before downloading, converting, or embedding. A slower chain
then cannot replace the index after a newer chain for the same source has
reserved its place. Pass the returned `reservation_id` and the same `attempt_id`
to storage. A stale, unknown, or mismatched reservation fails; storage never
substitutes a fresh attempt. Retry remaining items with the same attempt ID.

Reservation leaves existing content, chunks, and grants readable. They are
replaced only when the accepted refresh first starts storing. If the newer
chain stops before storage, the existing index remains readable and the older
attempt stays superseded.

For independent downloads, conversions, or embeddings whose results might
never be indexed, skip reservation. Storage then orders refreshes when they
first store, even if their source snapshots were downloaded in another order.
A newer reservation fences older queued writes before storage starts.
Ingestion replaces the document content and clears its old chunks in the
same guarded transaction.

## Modules

The Ingestion file browser and Move dialog use the same paginated `ListDocuments`
Action as agents and workflows. **Load more** continues the selected folder and
source. Changing either starts a new listing. Ingestion status is added to the
browsed records by the UI. The Move dialog sends the selected folder's ID to
Channels and is available only when the data source advertises Move support.

### Public API (`Zaq.Ingestion`)

The Ingestion role's `:get_ingestion_details` event fetches the persisted
extracted Markdown and current document summary on demand for BO's ingestion
details modal. It checks the event actor's document read permission before
returning content; an absent actor never grants access.

**Ingestion triggers**
- `IndexDocument` — the asynchronous entry point for signed Channels records.

Persisted source-record `materialization_context` carries the actor or trusted
watch-delivery intent. Router selection is a runtime dependency.

**Job queries**
- `list_jobs/1` — paginated job list with optional status filter
- `get_job/1` — fetch a single job by ID
- `retry_job/1` — re-queue the existing failed file worker or its cancelled/discarded chunk workers. A still-active worker returns `{:error, :already_queued}` without changing the summary. Successful chunks are preserved. If the tracked jobs have expired or use the retired payload, enqueue the document again.
- `cancel_job/1` — asks Oban to cancel active workers for the file. A finished
  run cannot be cancelled, even if its durable summary has not caught up.
  A cancelled run keeps the `failed` summary so it can be retried.
- `subscribe/0` — subscribe to `"ingestion:jobs"` PubSub topic for real-time updates

**Data-source record consumption**
- Ingestion consumes canonical `%Zaq.Contracts.Record{}` values from Channels bridges.
- Disk is treated like any other data source: `Zaq.Channels.DiskBridge` returns stable
  provider records and Storage-owned materialization handles.
- Ingestion identifies indexed records by the generic source convention
  `data_source/<provider>/<config>/<record-id>` and refreshes effective provider
  grants independently of indexing.
- Mounted volumes, file paths, bytes, rename/delete, and live file metadata are Storage
  concerns, not Ingestion concerns.

**Content filter / source search**
- `list_document_sources/1` — builds @-mention source choices from configured connectors + indexed document sources; supports name search and folder browse semantics

**Watch state and provider deltas**
- `SetDocumentWatch` sets the direct watch state for one signed file or folder
  Record or a nonempty batch. Back Office passes an authenticated actor through
  the Ingestion event boundary. Files must be indexed before watching; folders
  may be watched before indexing. An inherited watch is removed at its parent.
- A connector shares one provider webhook across its watched documents. Clearing
  its final watch stops that webhook. A teardown failure is reported separately
  from the document status, which stays unwatched.
- `request_watch/1`, `clear_watch/1` — update user-facing document watch status for local or provider targets.
- `mark_watch_active/2`, `mark_watch_error/2` — called after provider watch setup succeeds or fails.
- `process_data_source_changes/1` — consumes metadata-only provider deltas from Engine, schedules watched changed records for async ingestion, and deletes removed watched records.
- `count_watched_provider_documents/2` — counts watched provider documents for a data-source config.
- `data_source_inherited_watch/3`, `data_source_record_watch_state/2`, `data_source_record_watch_active?/1` — shared BO/processing helpers for direct and inherited folder watch state.

Watched-folder changes reconcile indexed descendants within the same provider
configuration, including through folders that have no indexed document. Each
file's effective permissions come from the provider. Explicit permission-only
changes do not queue content ingestion; ordinary updates can carry both content
and permission changes.

Watch jobs fetch the current file Record and check its direct watch or current
parent IDs before downloading. An inherited watch does not follow a file moved
outside the watched folder.

Pre-upgrade watch jobs without a stored actor or trusted watch-delivery marker
can fail authorization before writing to the index. Retry reuses the same job
and context. To recover, start a new authenticated ingestion in Back Office or
process a new trusted watch delivery. Provider checkpoints may already have
advanced, so the original delivery may not replay. Indexing can remain stale
or missing until recovery. The same recovery applies to jobs with invalid
source provenance.

**Access control**
- `sync_data_source_permission_projection/4` — refreshes indexed-document permission projections for source ids supplied by Channels after a provider bridge has completed a permission mutation. It never mutates source permissions. Disk ACL writes remain owned by Storage; the Ingestion UI and agent Action both enter through Channels. Projection failures return `{:document_sync_failed, file_id, reason}` rather than reporting full success.
- `can_access_file?/2` — returns true if a user may access a file; super admins bypass all checks; Everyone grants provide public access; documents with no permission rows are private (admin-only)
- `list_document_permissions/1` — list all permissions for a document with their persisted `source_key` (preloads `:person`, `:team`); manual and provider-sourced rows can coexist for a principal
- `list_person_permissions/1` — list all permissions for a person (preloads `:document`)
- External ACL principals delegate to shared People discovery. Email contacts
  receive an ordinary link to the default email connector at creation, so they
  remain eligible for Person notifications. Missing communication scope for an
  opaque provider identity is rejected rather than guessed by ingestion.
- `list_folder_permissions/2` — unique set of person/team permissions across all documents under a folder
- `set_document_permission/4` — upsert a manual permission record for `type \in [:person, :team]`, without overwriting a provider-sourced row
- `delete_document_permission/1` — remove a permission by ID

`inventory_source_permissions/1` is a maintenance read for the mount upgrade. Its
snapshot names the provider scope and already-classified source entries, including
explicit historical source coordinates. It propagates that ownership classification
to indexed references without refetching source grants or guessing by filename.
The result lists affected document IDs and all their permission rows, including
manual, provider-derived and Everyone grants. It includes zero-grant documents and
returns unresolved or conflicting references separately; indexed content and opaque
handles are not included. `source_fingerprint` hashes persisted source IDs and
parsed source/metadata coordinates across the scan, including clean sources;
content and opaque metadata do not affect it. An empty catalog does not hide
references to missing sources. The coordinated upgrade must freeze writers, revalidate this inventory,
and commit grant removal, the complete report and notification intent together.
That cleanup remains tracked under `zaq-w2e.48`; the inventory itself changes no
permissions or content. Confidentiality-policy data is outside this upgrade.

Before materializing a signed Disk or Google Drive file, `RecordSource` refreshes
its owner identity, complete ancestry, permissions and handle. A legacy signature
does not promote unsigned scope into binding evidence. Provider/configuration/native
identity must remain the same; a changed identity fails terminally before processing
or grant import. Direct v1 capability reads remain unchanged, and unsigned persisted
Records remain invalid.
- `list_documents_under_folder/2` — list docs under a folder path
- `delete_folder_target_permission/3` — remove one permission record when pruning folder-level grants

### Signed source identity

`Zaq.Contracts.Record.Provenance` issues version-2 signatures binding the Record's
identity and permission projection plus a separate `source` claim. Source facts
contain provider/configuration scope, the native record ID and kind, direct parent
IDs, an owner-issued `parent_revision`, and the opaque materialization handle.
Parent order and duplicates do not change the claim. Channels stamps document
provider/configuration scope from the resolved connector before signing; adapter
attributes cannot select a different connector. Raw provider data and unrelated
attributes are not copied into source claims.

`verify/2` validates both v1 and v2 signatures using their respective contracts.
`verify_source/2` requires complete v2 source facts and returns only that projection.
Legacy signatures or missing scope/revision return `:source_refresh_required`;
malformed facts return `:invalid_source_provenance`. Copied v2 fields cannot promote
a v1 signature. Source owners must refresh or compare current identity and parent
revision before policy decisions: a valid signature attests a snapshot, not current
existence, hierarchy, confidentiality levels or permission authority. Unsigned or
copied classification/clearance attributes do not become policy values.

All issuing and consuming roles must support the same signature schema; older
verifiers reject v2 Records rather than treating them as v1. Existing v1 Records
remain usable under their original permission contract, but not as complete policy
source evidence. The pure Record struct does not dispatch or refresh sources.

Record tool schemas advertise parent sets, opaque handles and parent revisions as
optional fields for legacy compatibility. A v2 Record must retain the signed
bindings it carries; copying only the legacy minimum can invalidate its signature.
`Agent.RecordResultTransformer` preserves nonempty parent sets and present parent
revisions in its model-facing projection without exposing unrelated provider
attributes. Tool conversion preserves opaque revision values; source verification,
not the schema or model projection, decides whether they are usable source facts.

### Verified indexed-source binding

`SourceBinding` stores the canonical policy coordinate separately from its exact
provider/configuration/native route. Disk retains its `storage_entry` UUID; mount
scope stays in Storage's catalog. The nullable Document columns contain no handle,
parent graph or copied policy levels. Existing rows are not backfilled from source
strings or metadata. Reading a binding reloads the Document and rejects absent,
partial or malformed coordinates.

For Disk and Google Drive, tracked ingestion workers refresh the owner before
acquiring content. `ChunkRefresh` checks the current owner again when it first
initializes an index refresh. The binding, content and refresh fence commit
together; a conflicting or malformed saved binding aborts the write. A completed
refresh can still replay without clearing its chunks. Providers without
verified ancestry keep their existing unbound indexing behavior.

Tracked job input removes the opaque download handle from both the Record and
its signed reference. Workers acquire a fresh handle from Channels; the stored
reference still identifies the requested source and signed ancestry.

`SyncSourcePermissionsWorker` reconciles grants independently. It reloads a
complete owner projection, maps source editing rights to document `read` and
`write`, and replaces the projection in a transaction. An incomplete read or
failed write preserves the previous grants. The binding migration refuses
rollback while binding columns are populated. Source bindings do not activate
confidentiality enforcement.

BO ingestion admission reloads the authenticated envelope user and current role
before issuing queued execution context. Only a current super administrator gets
the existing content-permission bypass. Actor-carried bypass bits and request-body
actors cannot issue it; password-blocked or missing BO users are rejected.

### NodeRouter Boundary (`Zaq.Ingestion.Api`)
- Ingestion role boundary used by `Zaq.NodeRouter.dispatch/1`
- Agent and workflow ingestion Actions dispatch to this boundary. The adapter
  delegates directly to Ingestion operations; Oban workers reuse those
  operations with queued Markdown limits and progress reporting.
- Uses shared internal boundary handling (`Zaq.InternalBoundaries.default_handle_event/3`)

### Oban Worker (`Zaq.Ingestion.IngestWorker`)
- Queue: `:ingestion`, max 3 attempts, 5s × attempt backoff
- One tracked file job per attempt while that job remains retained.
- Job lifecycle: `pending → processing → completed | completed_with_errors | failed`
- Preparation that produces no searchable chunks fails immediately with image-to-text credential guidance instead of waiting for child jobs that were never scheduled. This includes scanned documents whose converted Markdown contains only page markers.
- Broadcasts `{:job_updated, job}` on every state transition via PubSub
- Acquires a lazy file through Channels, then prepares it with
  `ConvertDocumentToMarkdown` and `ChunkContent`. Publishes chunk jobs
  together with the prepared input.

### Oban Worker (`Zaq.Ingestion.IngestChunkWorker`)
- Queue: `:ingestion_chunks`, max 5 attempts, unique per file/chunk pair while retained.
- Each worker handles one prepared chunk linked to its Oban job. A successful write records `indexed_at`; failed writes can leave a sanitized indexing diagnostic.
- Oban owns worker status, attempts and retry scheduling.
- On rate limit (`429`): snoozes retry delay using headers (`retry-after`, `ratelimit-reset`, `x-ratelimit-reset`), defaults to 60s

### Ingestion summaries

After Oban commits a terminal transition, `ObanTelemetry` schedules a coalesced
reconciliation for the file. `ReconcileJobsWorker` also revisits unreconciled
runs periodically, including after a worker crash. Reconciliation reads
committed execution state and durable chunk outcomes under the file run lock,
then publishes changed summaries after commit. Pruning keeps job trees until
their summaries have been reconciled.

### Job Lifecycle (`Zaq.Ingestion.JobLifecycle`)
- Internal helper for all `IngestJob` state transitions + PubSub broadcast
- `transition/2`, `transition!/2` — generic changeset-based update + broadcast
- `mark_processing!/1` starts preparation. Reconciliation saves terminal summaries before notifying subscribers.
- Broadcasts `{:job_updated, job}` to `"ingestion:jobs"` on every transition
- `report_preparation_progress/2` saves a timestamped snapshot on the active `IngestJob` before broadcasting `{:job_progress, job_id, payload}`. Progress arriving after the job leaves preparation is ignored. Malformed supported fields return `{:error, :invalid_preparation_progress}` without writing or broadcasting.
- BO restores unexpired snapshots after refresh through the existing job query. Restored snapshots retain their original age for the preparation timeout. New attempts and transitions out of preparation clear the snapshot, including updates made from stale worker structs.
- Persistence, BO restoration/live events, and the jobs panel share `Zaq.Contracts.PreparationProgress` validation: optional integer counters and string/null stage, status and label fields with string keys. Malformed snapshots/events are ignored; the panel falls back to its starting placeholder. Integer counts retain the existing UI clamping behavior.
- `broadcast_progress/2` remains a transient-only API for callers that do not need snapshot persistence.

### Document Chunking (`Zaq.Ingestion.DocumentChunker`)
- Layout-aware, hierarchical section detection for Markdown
- Detects: ATX headings (`#`),
  tables (`|...|`), figures (`![...](...)`), vision image blocks (`> **[Image: ...]**`)
- Builds heading stack to track parent path for each section
- Chunks sections into 400–900 token pieces (configurable via `config :zaq, Zaq.Ingestion`)
- Large sections split by paragraphs, then sentences if needed
- Store-raw / embed-enriched split: `chunk.content` preserves source lines but may join
  packed sections with blank lines, strip page markers, or repeat a row-split table
  header; the transient `chunk.embedding_input` (section-path context prefix + content)
  is used for embedding only — ingestion never stores it in the chunk index
  or shows it as searchable content
- Source locators are added during parsing: chunk metadata stores `start`/`end` as
  `P<page>|L<line>` strings so callers can trace chunks back to converter Markdown
- Token counts via `Zaq.Agent.TokenEstimator`

### Chunks (`Zaq.Ingestion.Chunk`)
- `list_by_page/2` returns every chunk in one document whose source locator range covers
  a page number; it extracts page bounds from metadata and is intended for scoped,
  per-document navigation rather than an index-optimized global page search

### Document Processor (`Zaq.Ingestion.DocumentProcessor`)
- `insert_precomputed_chunk/6` validates vectors and stores verbatim searchable
  content as part of a fenced refresh.
- `rrf_merge/2` — fuses full-text and vector candidates with RRF (Reciprocal Rank Fusion, k=60) keyed by `(document_id, chunk_index)`; only a chunk found in both legs receives both contributions. `query_extraction/2` accepts optional `:source_filter` path prefixes — files matched by exact source, folders matched by `LIKE prefix/%`.
- `similarity_search/2` — vector-only search with configurable distance threshold
- `similarity_search_count/1` — count of unique chunks matching via hybrid union
- `query_extraction/2` — context builder with an optional caller-supplied `:token_budget`; it never reads a global LLM context limit. Each authorized result contains chunk `content`, `metadata`, and `language` plus its document `source`, `title`, stored `watch_status`, `inserted_at`, and `updated_at`; timestamps are UTC ISO-8601 strings and nullable fields remain `nil`. The timestamps describe the ZAQ document row, and `watch_status` is the direct stored state rather than inherited folder-watch state. Ranking identifiers remain available to internal consumers. For denied results, content is replaced by the access-denied marker and the added document/chunk context fields are omitted.
- Supplied `:lexical_terms` are trimmed, deduplicated and sent as separate OR clauses without silently limiting their number or length. Each multiword clause retains the backend's AND semantics. The semantic query is embedded separately.
- Direct retrieval matches retain their own `rrf_score` (higher is better, only when fusion ran), measured cosine `vector_distance` (lower is better, only for vector matches), backend `bm25_score` and `retrieval_legs`. Native PostgreSQL's keyword score is its text-search rank, not literal BM25. Optional `:search_mode` selects `:semantic`, `:keyword` or default `:hybrid`; single-mode retrieval does not invoke fusion. Only exact direct matches are hydrated, never their section siblings. Agent-level re-ranking is composed after retrieval/fusion, not inside this domain API.
- An optional `:language` selects one detected language (including legacy nil
  in the `simple` bucket) across keyword and vector retrieval before
  candidate limits; `:unbounded` leaves final context limiting to the
  multilingual caller. Neither changes the late permission filter. The Ingestion
  role also exposes explicit language-discovery, search, fusion, exact-fetch and
  final-limit events. `limit_chunks/3` defaults its count ceiling to `100` and
  applies the explicit optional caller budget to serialized-output token estimates.
  A zero budget returns no chunks; retained chunks form the longest ranked prefix
  strictly below the budget. The final-limit event requires `max_total_results`
  and `token_budget` alongside `chunks`. The multilingual
  search tool invokes that limit globally after re-ranking. Candidate budgets
  (including the keyword retrieval limit) are distinct from final-output limits.
- `ChunkLanguages` holds a global, permission-unfiltered ETS inventory backed by
  persisted chunks. Chunk writes invalidate it across nodes via PubSub; the
  30-second expiry repairs missed invalidations and direct database deletions.

- The Back Office reads progress from the `IngestJob` whose ID matches
  the document's current refresh UUID, regardless of who requested indexing.
  Its child jobs supply detected languages and errors even for failed chunks;
  matching indexed chunks supply the language-neutral count. Progress callbacks
  update jobs, not documents. Older documents can still display their historical
  metadata summary.
- Uses `LanguageDetector` to persist each chunk's detected language. Native
  `content_tsv` uses the installed PostgreSQL configuration of that name or
  `simple` when unavailable; the generated column and one shared GIN index are
  provisioned during table creation and rebuilt by the multilingual migration.
  See [language indexing operations](../operations/language-indexing.md) for
  optional extension installation and rebuild precautions.
- Queued ingestion persists its input privately. For lazy files, workers request
  a fresh signed Record through Channels before downloading it.
- Binary staging in `RecordSource` follows the downloaded representation: a safe,
  lowercase downloaded filename suffix wins when compatible with the downloaded MIME
  or when that MIME is nil, blank, `application/octet-stream` or unmapped. Otherwise
  `ArtifactType` supplies the first suffix registered for the MIME type;
  structured-suffix fallbacks do not make unknown types recognized.
  Only nonspecific downloaded MIME permits fallback to a safe original filename
  suffix; unmapped specific MIME types without a safe downloaded suffix fall back
  to `.bin`. Original MIME is never
  used to infer the staged format. Bytes, source records, titles and provenance are
  preserved; row and plain-text downloads remain `.md`.

### Knowledge chunk navigation

`Zaq.Ingestion.KnowledgeChunks` owns shared exact hydration, document context,
navigation metadata and shaping through the existing `DocumentAccess` authority.
It does not embed, search or score content. Accessible search/fetch chunks contain
their persisted `chunk_id` plus nullable `previous_chunk_id`/`next_chunk_id`.
Neighbors are the nearest existing chunks in the same document's `chunk_index`
order, including gaps. They may cross section/language boundaries, but never
documents. A scoped SQL window computes adjacent IDs before filtering to matches
or requested IDs; neighboring content is not loaded for this purpose.

The `:get_knowledge_base_chunks` Ingestion event reuses the authorized batch read
behind the agent tool. It fetches only requested accessible IDs, preserves their
first-requested order and reports remaining IDs as unavailable without revealing
whether they are missing, private or outside the source scope. It does not apply
the search's count/token budget or perform implicit context expansion. Nil
identity never bypasses ACLs; privileged bypass requires literal
`skip_permissions: true` in trusted context, never model-supplied arguments.
Denied search placeholders redact content, chunk IDs, navigation and selected
metadata. They currently retain section headings in `section_path`; closing that
metadata leak requires coordinated fusion changes tracked in
[#917](https://github.com/www-zaq-ai/zaq/issues/917). Permissions are checked afresh
on exact fetch, including when a grant was revoked after search.

IDs reference persisted rows, not immutable document versions. Re-ingestion or
deletion can invalidate them; fetch reports stale IDs as unavailable. No backfill
or version-independent citation guarantee is implied.

### Document Access (`Zaq.Ingestion.DocumentAccess`)
- Centralized permission-filtered queries for counts/listings and source-filter handling
- Permission model:
  - documents granted to the system Everyone team are accessible to all
  - documents with matching person/team permission rows are accessible to the matched person/team
  - documents with no permission rows are private — only `skip_permissions: true` (BO admin) can access them
  - `skip_permissions: true` bypasses all filtering for admin/internal callers
- Exposes `build_source_filter_condition/1` used for consistent folder/file filter semantics

### Content Source (`Zaq.Ingestion.ContentSource`)
- Struct representing a user-selected content filter applied to a chat message
- Fields: `:connector` (string, e.g. volume name), `:source_prefix` (path prefix used in DB query), `:label` (display name shown in UI), `:type` (`:connector | :folder | :file | :current_folder`)
- `from_source/1` — parses a `Document.source` string into a `ContentSource`; returns `nil` on invalid input
- Used by `ChatLive` to populate `Incoming.content_filter`; the value travels through Engine incoming routing into the agent pipeline and is forwarded to `DocumentProcessor.hybrid_search/2` as `:source_filter`

### Language Detector (`Zaq.Ingestion.LanguageDetector`)
- Wraps Lingua detection for chunk text-search language selection
- Falls back to `"simple"` when token-count is too small or confidence is below threshold

### Python Pipeline (`Zaq.Ingestion.Python.Pipeline`)
- Orchestrates PDF → clean Markdown conversion via individual Python step scripts
- Steps: `PdfToMd → ImageDedup → CleanMd → [ImageToText] → [InjectDescriptions]`
- Without an API key, automatic PDF ingestion skips steps 4–5. When
  `require_image_descriptions: true`, the pipeline returns
  `{:error, :image_description_unavailable}` before conversion starts.
- PDFs with spaces in their filename are processed via a temporary symlink/copy alias
- On failure, debug images are moved to `<volume_base>/debugging/<pdf_name>/`
- `run/2` returns `{:ok, md_path} | {:error, reason}`

### Python Runner (`Zaq.Ingestion.Python.Runner`)
- Base wrapper for Python scripts in `priv/python/crawler-ingest/`
- `run/2` — resolves script path, selects `.venv/bin/python3` over system `python3`, calls `System.cmd/3`
- `scripts_dir/0` — returns absolute path to the scripts directory
- `python_executable/0` — returns venv python if available, else `"python3"`

### Python Step Modules (`Zaq.Ingestion.Python.Steps.*`)
- `PdfToMd` — converts PDF to Markdown with image extraction
- `DocxToMd` — converts DOCX to Markdown
- `PptxToMd` — converts PPTX to Markdown
- `XlsxToMd` — converts XLSX to Markdown
- `ImageDedup` — removes duplicate extracted images
- `CleanMd` — post-processes raw Markdown output
- [`ImageToText`](../../lib/zaq/ingestion/python/steps/image_to_text.ex) resolves the model, endpoint and prompt with
  `ImageToText.document_options/1` for PDF and `office_document_options/1` for DOCX, PPTX and XLSX.
  Office can use the saved API key for the configured endpoint and requires an explicit key for other endpoints.
- `InjectDescriptions` — injects image descriptions into Markdown

### Schemas

**`Zaq.Ingestion.Document`**
- Fields: `source` (unique), `content`, `title`, `content_type`, `metadata`, `tags`, `watch_status`, `watch_requested_at`, `watch_updated_at`, `watch_error`
- Watch statuses: `unwatched`, `pending`, `watched`, `error`.
- Watch fields are user-facing BO state only. Provider channel ids, resource ids, checkpoints, expiration, and runtime errors live in `Zaq.Engine.DataSources.WatchChannel`.
- External provider documents store provider parent ids in metadata so sparse delete/tombstone signals can still remove watched descendants.
- `upsert/1` — conflict on `source`, replaces content/title/metadata
- `get_by_source/1` — lookup by source string
- `delete/1` — deletes document and cascades to chunks
- Title auto-derived from filename if not provided

**`Zaq.Ingestion.Chunk`**
- Fields: `document_id`, `content`, `chunk_index`, `section_path`, `metadata`, `embedding`
- `embedding` stored as `Pgvector.Ecto.HalfVector`
- `delete_by_document/1` — clears all chunks before re-ingestion
- `put_embedding/2` — separate changeset step for async embedding writes

**`Zaq.Ingestion.IngestJob`**
- Fields: `file_path`, `status`, `mode`, `error`, `started_at`, `completed_at`, `total_chunks`, `ingested_chunks`, `failed_chunks`, `failed_chunk_indices`, `document_id`, `volume_name`
- Statuses: `pending | processing | completed | completed_with_errors | failed`
- Execution mode: `async`
- Primary key: UUID (`:binary_id`)

**`Zaq.Ingestion.IngestChunkJob`**
- Fields: `ingest_job_id`, `document_id`, `oban_job_id`, `chunk_index`, `chunk_payload`, `indexed_at`, `error`
- Purpose: persisted chunk-level retries and resumable ingestion after restarts

**`Zaq.Ingestion.Permission`**
- Schema: `document_permissions`
- Fields: `document_id`, `person_id`, `team_id`, `access_rights` (array of strings, default `["read"]`)
- Valid rights: `read`, `write`, `update`, `delete`
- Either `person_id` or `team_id` must be set (enforced by DB CHECK constraint and changeset validation)
- Unique partial indexes: `(document_id, person_id)` where person_id not null; `(document_id, team_id)` where team_id not null

### Embedding Client (`Zaq.Embedding.Client`)
- Standalone module (not under `agent/`) — used by both ingestion and search
- OpenAI-compatible `/embeddings` endpoint via `Req`
- Config: `endpoint`, `api_key`, `model`, `dimension`
- Default model: `bge-multilingual-gemma2`, default dimension: `3584`
- Mockable in tests via `req_options: [plug: {Req.Test, Zaq.Embedding.Client}]`

---

## Files

```
lib/zaq/ingestion/
├── api.ex                        # NodeRouter ingestion boundary handler
├── python/
│   ├── pipeline.ex               # PDF → clean Markdown orchestrator
│   ├── runner.ex                 # Base wrapper for Python script execution
│   └── steps/
│       ├── clean_md.ex           # Markdown post-processing step
│       ├── docx_to_md.ex         # DOCX → Markdown conversion
│       ├── image_dedup.ex        # Duplicate image removal
│       ├── image_to_text.ex      # Vision API image description
│       ├── inject_descriptions.ex # Inject image descriptions into Markdown
│       ├── pdf_to_md.ex          # PDF → Markdown with image extraction
│       ├── pptx_to_md.ex         # PPTX → Markdown conversion
│       └── xlsx_to_md.ex         # XLSX → Markdown conversion
├── chunk.ex                      # Ecto schema for chunks with PGVector halfvec embedding
├── document.ex                   # Ecto schema for ingested documents
├── document_access.ex            # Permission-filtered document query helpers
├── document_chunker.ex           # Layout-aware Markdown → sections → chunks
├── document_processor.ex         # Chunk metadata, vector insertion, and retrieval
├── folder_setting.ex             # Folder-level tag policy persistence
├── ingest_chunk_job.ex           # Ecto schema for persisted child chunk jobs
├── ingest_chunk_worker.ex        # Oban worker for chunk-level processing/retries
├── ingest_job.ex                 # Ecto schema for ingestion job tracking
├── ingest_worker.ex              # Oban worker for async job processing
├── ingestion.ex                  # Public API: trigger, query, retry, cancel, delete, rename, permissions
├── job_lifecycle.ex              # IngestJob state transitions + PubSub broadcast
├── job_reconciliation.ex         # Durable summaries derived from Oban and indexing outcomes
├── language_detector.ex          # Lingua-based chunk language detection
├── oban_telemetry.ex             # Post-acknowledgment reconciliation notifications
├── reconcile_jobs_worker.ex      # Coalesced reconciliation and recovery scans
├── temporary_materialization_store.ex # Job-scoped temporary provider download files
└── supervisor.ex                 # Starts the Ingestion role services

lib/zaq/embedding/
└── client.ex                     # Generic OpenAI-compatible embedding HTTP client

```

---

## Configuration

```elixir
# chunk/retrieval runtime knobs still in app env
config :zaq, Zaq.Ingestion,
  hybrid_search_limit: 20

config :zaq, Oban,
  repo: Zaq.Repo,
  queues: [ingestion: 3, ingestion_chunks: 6]
```

Runtime env vars used in `config/runtime.exs`:

- `OBAN_INGESTION_CONCURRENCY` (default `3`) — number of document-level ingestion jobs processed in parallel.
- `OBAN_INGESTION_CHUNKS_CONCURRENCY` (default `6`) — number of chunk child-jobs processed in parallel.

Impact:

- Lower `OBAN_INGESTION_CHUNKS_CONCURRENCY` reduces concurrent embedding/title generation pressure on LLM endpoints and DB writes.
- Higher values improve throughput, but can increase rate-limits and downstream load.
- Setting it to `1` serializes chunk worker execution per node.

Back Office System Config (`/bo/system-config`) now owns model-related settings:

- Embedding provider/model/api/dimension and chunk sizing are loaded via
  `Zaq.System.get_embedding_config/0`
- `Zaq.System.get_image_to_text_config/0` loads the selected Image-to-Text model
  and the endpoint and credentials from the configured provider.
- Retrieval distance and fusion tuning are loaded via `Zaq.System.get_retrieval_config/0`.
  Token budgets are supplied by callers, not read from global LLM settings.

### Docker storage defaults

For containerized runs, ZAQ defaults to:

- `STORAGE_VOLUMES=` (one-time import input for Disk data-source volume declarations)
- `STORAGE_VOLUMES_BASE=/zaq/volumes` (base path for imported Disk volume declarations)

When using the default bind mount (`./ingestion-volumes:/zaq/volumes`), ensure the host folder exists before startup.
If you use `./zaq-local.sh`, this folder is created automatically.

```bash
mkdir -p ingestion-volumes
```

Disk volumes are now edited in Back Office at Data Sources > Disk and stored in the normal `ChannelConfig` settings. `Zaq.Storage[:base_path]` remains environment-backed; every volume path is resolved relative to it, and deleting a volume declaration only makes that path inaccessible to ZAQ.

---

## Key Design Decisions

- **HalfVector not Vector** — embeddings stored as `Pgvector.Ecto.HalfVector` (float16) to halve storage
- **RRF fusion** — combines full-text rank and vector rank without score normalization issues
- **Upsert on source** — re-ingesting the same file replaces content, old chunks are deleted first
- **Store-raw / embed-enriched chunks** — stored `chunk.content` is always a byte-exact substring of the source document; retrieval context (the joined section path) is added only to the transient `embedding_input` sent to the embedding model
- **Dimension validation** — embedding dimension is checked against `EmbeddingClient.dimension()` before insert
- **Embedded image descriptions** — automatic PDF and Office ingestion uses the
  configured vision model when an API key is available. Otherwise, ingestion
  continues without image descriptions.
- **Multi-format conversion path** — non-Markdown files (`PDF`, `DOCX`, `PPTX`, `XLSX`, `CSV`, images) are normalized to Markdown before chunking
- **Temporary converter Markdown** — binary files (`.pdf`, `.docx`, etc.) may produce temporary `.md` files beside job-scoped materialized inputs because Python converters expect an output path. These files are cleanup-scoped scratch artifacts, not linked `Document` rows.
- **Provider watch ownership split** — Ingestion owns user-facing `Document.watch_status`, direct/inherited watch decisions, changed-record filtering, and document deletion. Engine owns provider watch-channel runtime state. Channels owns provider calls and webhook normalization.
- **Provider delta processing** — changed provider records are re-ingested only when directly watched or inherited through a watched folder. Removed/tombstone records delete existing documents only when the same shared watch-state logic says the record is watched.
- **Data-source sources** — document sources use provider/config/record identity (`data_source/<provider>/<config>/<record-id>`) for namespace isolation.
- **JobLifecycle extracted** — all IngestJob state transitions go through `JobLifecycle` to ensure PubSub broadcast is never missed
- **Permissions centralized for search/listing** — `DocumentAccess` is the canonical query surface for permission-scoped document visibility
- **HTML parsing not implemented** — `DocumentChunker.parse_layout/2` raises on `:html` format

## Testing and Property Invariants

Follow `docs/testing-approach.md` for ingestion changes. Add property tests when logic touches normalization, mapping, counters, filtering, or retry/state transitions.

Ingestion invariants that should be property-tested when affected:

- **Source identity** (`ExternalSource`): canonical data-source IDs remain stable under valid input transformations.
- **Converter scratch cleanup** (`DocumentConversion`, `TemporaryMaterializationStore`): temporary source bytes and converter outputs are removed when the conversion callback exits.
- **Chunking bounds** (`DocumentChunker`): emitted chunks respect configured token bounds and preserve deterministic ordering/indexing.
- **Job counter/state consistency** (`IngestChunkWorker`, `JobLifecycle`): parent totals and terminal statuses remain coherent for any mix of completed/failed chunk states.
- **Permission safety defaults** (`Permission` and access checks): missing permission rows make files private by default — only Everyone, person, or team permission rows grant access.

If a change touches one of these areas and no property test is added, document the reason in the PR.

---

## What's Left

### Should Do
- [ ] Add chunk deduplication (same content, different source)
- [ ] Expose ingestion progress as percentage in `IngestJob`
- [ ] Stream prepared chunk payloads for very large documents

### Nice to Have
- [ ] Implement HTML parsing in `DocumentChunker`
- [ ] Batch embedding requests to reduce LLM roundtrips
- [ ] Outbound ingestion-completion notifications for external systems
## Database prerequisites

Embedding table creation/reset verifies preinstalled `vector` with `halfvec` support;
runtime code and migrations never install extensions. ParadeDB index setup similarly
requires preinstalled `pg_search`, while native PostgreSQL does not. Local Mix setup
tasks install available extensions with the configured developer Repo credentials.
See [database setup](../database-setup.md) for local setup and the two managed-environment
DBA scripts.
