# Ingestion Service

## Overview

The Ingestion service processes documents into searchable, embeddable chunks stored
in PostgreSQL with PGVector. It supports async (Oban) and inline processing modes,
hybrid search (full-text + vector with RRF fusion), real-time job status via PubSub,
and a Python-based pre-processing pipeline for PDF, DOCX, PPTX, XLSX, CSV, and image files.

---

## Pipeline Flow

```
Canonical records (from any data-source bridge)
  → Zaq.Ingestion.ingest_records/2          ← creates one IngestJob per record, queues Oban worker
  → IngestWorker.perform/1                  ← document-level orchestrator
      → [Python.Pipeline.run/2]             ← optional: PDF → clean Markdown
      → [DocxToMd/PptxToMd/XlsxToMd]        ← optional: office docs → temporary Markdown
      → [CSV parsing / image-to-text]       ← optional: CSV/images → Markdown
      → DocumentProcessor.prepare_file_chunks/1
          → File.read/1                     ← read file content
          → Document.upsert/1               ← upsert document record
          → DocumentChunker.parse_layout/2  ← detect sections (headings, tables, figures)
          → DocumentChunker.chunk_sections/1 ← split into token-bounded chunks
          → persist ingest_chunk_jobs rows  ← one persisted child job per chunk
      → enqueue IngestChunkWorker jobs      ← queue: :ingestion_chunks
  → IngestChunkWorker.perform/1             ← chunk-level processor
      → store_chunk_with_metadata/3         ← for each chunk:
          → EmbeddingClient.embed/1         ← embed embedding_input (section-path context + verbatim content)
          → Chunk.changeset + Repo.insert   ← store to DB with PGVector halfvec
      → updates parent IngestJob counters   ← ingested_chunks/total_chunks/failed_chunks
```

---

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
  Office default.
- **CSV and Markdown:** omit `image_handling`. Unsupported formats and explicit
  modes return errors; standalone images and image export are not supported.

The Action limits decoded input to 20 MiB and Markdown output to 5 MiB. To save
the result, pass `content`, `name`, and `mime_type` to `CreateDocument` with an
explicit destination provider and folder. The `source` field is descriptive
metadata, not authorization to write. Do not expose conversion workflow history
to users who are not authorized to read its source content.

Ingestion and standalone conversion share downloaded-format selection, scratch
staging, and file converters. Downloads marked `utf-8` already contain text.
Base64 is decoded internally with the standard alphabet, so raw binary bytes
never become a workflow output. Standalone conversion accepts wrapped or
unpadded Base64; existing ingestion still requires padding where applicable and
rejects whitespace.

---

## Chunk supplied content without indexing

`ChunkContent` accepts UTF-8 `content` up to 5 MiB and a `format` of `markdown`
(default) or `text`. It uses the configured ingestion chunk sizes. Pass the
conversion Action's `content` directly as Markdown.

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

## Store embedded chunks

`StoreEmbeddedChunks` writes to the shared index. The workflow must carry a
trusted actor for a current Back Office super admin. A signed source Record
identifies the document; a read handle or an actorless workflow does not grant
indexing access.

For indexing, set `include_indexing_metadata: true` in the trusted
`DownloadDocument` Action context and pass its Record to conversion and storage.
The source name, URL, MIME type, and parent IDs travel with the content when
available. Permission synchronization reads grants separately.
Start storage with a new UUID as `attempt_id`, that `record`, converted
`markdown`, and up to 16 `items`. Each item pairs a `chunk` from `ChunkContent`
with its successful `embedding` result. Set `embedding.chunk_index` to the
original chunk index after mapping the embedding result's batch `index` back
to the submitted chunk. Keep the model, dimension, and vector in the embedding.

Setup verifies `provenance_ref` and uses the signed source identity and metadata
without contacting the source again. Changing the Record's display fields does
not change what is indexed as source metadata. The snapshot does not sign or
validate the generated Markdown, chunks, or vectors.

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
The ordinary ingestion queue uses the original enqueue time so the same
request ordering applies across both entry points. A newer reservation fences
queued setup and chunk writes even before storage starts. Ingestion replaces
the document content and clears its old chunks in the same guarded transaction.

## Modules

### Public API (`Zaq.Ingestion`)

The Ingestion role's `:get_ingestion_details` event fetches the persisted
extracted Markdown and current document summary on demand for BO's ingestion
details modal. It checks the event actor's document read permission before
returning content; an absent actor never grants access.

**Ingestion triggers**
- `ingest_records/2` — the entry point; takes `%Zaq.Contracts.Record{}` values from any data-source bridge and a `%{mode: :async | :inline}` map, and answers `{:ok, jobs}` or `{:error, {:partial_failure, jobs, errors}}`
- `ingest_record/2` — one record; a file record becomes a job, a folder record is expanded through `RecordSource.list_children/1` and fanned back into `ingest_records/2`

Persisted source-record `materialization_context` carries the actor or trusted
watch-delivery intent. Router selection is a runtime dependency.

**Job queries**
- `list_jobs/1` — paginated job list with optional status filter
- `get_job/1` — fetch a single job by ID
- `retry_job/1` — re-queue a failed job, or failed chunks of a partially completed job. The pending transition and worker insertion are transactional; a uniqueness conflict returns `{:error, :already_queued}` without leaving the job pending. Explicit retries deduplicate incomplete document workers by worker and ingestion-job ID for their full lifetime, regardless of retry flags. Completed document workers do not block explicit retries.
- `cancel_job/1` — stop a pending or processing job, including queued and executing document/chunk Oban workers. The existing `failed` status is retained so the same job can be retried.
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

The BO ingestion selection toolbar opens the existing share modal for bulk file
permission changes when the provider supports permission management. Folders
are excluded, including in mixed selections.
The bulk modal lists the frozen selection with the browser file icons in a fixed
five-row viewport; longer selections scroll within the list.
Public access reflects the selected files: checked when all are public, unchecked
when none are, and an explicit mixed state when they differ. Mixed selections
default to keeping existing access, with separate actions to make files public
or remove file-level public grants. A preview shows the affected count before
saving. Inherited public access remains unchanged and is managed on the folder;
unavailable permissions are shown as unknown and can be refreshed.
Person and team sharing shows per-principal and per-right file counts, including
mixed rights and separate file-level and inherited counts. Editing an existing
principal starts each right at Keep; Add and Remove are explicit per-right choices
with an affected-file preview. Each recipient has one row combining observed
access and pending edits. Edit opens the shared permission chips inline; their
menus offer Keep/Add/Remove explicitly. Done collapses the editor without saving;
Undo clears that recipient's pending changes. Remove is disabled for verified
rights with no file-level grant. Compact summaries omit unused rights; access
details retain the full counts and inherited grants. One search finds existing
recipients and directory matches that use the existing Add handler. Pending edits
stay visible during filtering, and the footer counts pending right/public changes.
Remove clears only that principal's requested
file-level rights. Add avoids creating a direct grant for rights already inherited.
Each file's unrelated grants and rights remain unchanged.
Failed files retain the requested change for retry, including projection-sync
failures. The UI re-reads each file before
replacement, but the existing replacement API does not protect against concurrent
permission edits between that read and write.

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
- `list_documents_under_folder/2` — list docs under a folder path
- `delete_folder_target_permission/3` — remove one permission record when pruning folder-level grants

### NodeRouter Boundary (`Zaq.Ingestion.Api`)
- Ingestion role boundary used by `Zaq.NodeRouter.dispatch/1`
- Uses shared internal boundary handling (`Zaq.InternalBoundaries.default_handle_event/3`)

### Oban Worker (`Zaq.Ingestion.IngestWorker`)
- Queue: `:ingestion`, max 3 attempts, 5s × attempt backoff
- Unique jobs per args within 120s window (prevents duplicate ingestion)
- Job lifecycle: `pending → processing → completed | completed_with_errors | failed`
- Preparation that produces no searchable chunks fails immediately with image-to-text credential guidance instead of waiting for child jobs that were never scheduled. This includes scanned documents whose converted Markdown contains only page markers.
- Broadcasts `{:job_updated, job}` on every state transition via PubSub
- `DocumentProcessor` implements the preparation and generation-aware chunk storage
  callbacks in `Zaq.DocumentProcessorBehaviour`. Both inline and asynchronous
  ingestion finish through child jobs.

### Oban Worker (`Zaq.Ingestion.IngestChunkWorker`)
- Queue: `:ingestion_chunks`, max 5 attempts, unique per `{job_id, chunk_job_id}` args window
- Processes one persisted chunk payload per job (`ingest_chunk_jobs`)
- On success: marks chunk `completed` and recomputes parent `IngestJob` counters
- On failure: marks chunk `pending` for retry; on final attempt marks `failed_final`
- On rate limit (`429`): snoozes retry delay using headers (`retry-after`, `ratelimit-reset`, `x-ratelimit-reset`), defaults to 60s
- Parent job is terminal only when all chunk jobs are terminal:
  - `completed` when all chunks succeeded
  - `completed_with_errors` when at least one chunk is `failed_final`

### Job Lifecycle (`Zaq.Ingestion.JobLifecycle`)
- Internal helper for all `IngestJob` state transitions + PubSub broadcast
- `transition/2`, `transition!/2` — generic changeset-based update + broadcast
- `mark_processing!/1`, `mark_completed!/2`, `mark_failed/3`, `mark_failed!/3`, `mark_pending_retry!/2`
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
- `process_single_file/1` — full pipeline: read → upsert doc → chunk → embed → store
- `prepare_file_chunks/1` — parses document and returns persisted chunk payloads for child jobs
- Non-Markdown converters write temporary `.md` files next to job-scoped materialized inputs because the Python pipeline expects output paths; those files are scratch artifacts, not indexed documents.
- `process_folder/1` — processes supported files in a directory (`.md .pdf .docx .pptx .xlsx .csv .png .jpg .jpeg`)
- `store_chunk_with_metadata/3` — embeds `embedding_input || content`, validates dimension, inserts verbatim `content`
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

- The Back Office reads progress from the `IngestJob` whose request time matches
  the document's current generation, including jobs started in inline mode.
  Its child jobs supply detected languages and errors even for failed chunks;
  matching indexed chunks supply the language-neutral count. Progress callbacks
  update jobs, not documents. Older documents can still display their historical
  metadata summary. Direct `DocumentProcessor` calls return an in-memory report
  and do not create progress records.
- Uses `LanguageDetector` to persist each chunk's detected language. Native
  `content_tsv` uses the installed PostgreSQL configuration of that name or
  `simple` when unavailable; the generated column and one shared GIN index are
  provisioned during table creation and rebuilt by the multilingual migration.
  See [language indexing operations](../operations/language-indexing.md) for
  optional extension installation and rebuild precautions.
- Current limitation: `prepare_file_chunks/1` materializes all chunk payloads in memory before persistence/scheduling
- Queued source ingestion persists source identity and requests a fresh Record
  at execution time.
  `RecordSource.materialize/1` redeems handles through `Zaq.Materialization`; records without
  handles are reissued from trusted provider/config/file attributes before download.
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
- Steps 4–5 (image-to-text + inject descriptions) are skipped when no Scaleway API key is configured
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
- `ImageToText` — generates image descriptions via Scaleway Vision API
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
- Fields: `file_path`, `status`, `mode`, `error`, `started_at`, `completed_at`, `chunks_count`, `total_chunks`, `ingested_chunks`, `failed_chunks`, `failed_chunk_indices`, `document_id`, `volume_name`
- Statuses: `pending | processing | completed | completed_with_errors | failed`
- Modes: `async | inline`
- Primary key: UUID (`:binary_id`)

**`Zaq.Ingestion.IngestChunkJob`**
- Fields: `ingest_job_id`, `document_id`, `chunk_index`, `chunk_payload`, `status`, `attempts`, `error`
- Statuses: `pending | processing | completed | failed_final`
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
├── document_processor.ex         # Full pipeline: read, chunk, embed, store, search
├── folder_setting.ex             # Folder-level tag policy persistence
├── ingest_chunk_job.ex           # Ecto schema for persisted child chunk jobs
├── ingest_chunk_worker.ex        # Oban worker for chunk-level processing/retries
├── ingest_job.ex                 # Ecto schema for ingestion job tracking
├── ingest_worker.ex              # Oban worker for async job processing
├── ingestion.ex                  # Public API: trigger, query, retry, cancel, delete, rename, permissions
├── job_lifecycle.ex              # IngestJob state transitions + PubSub broadcast
├── language_detector.ex          # Lingua-based chunk language detection
├── oban_telemetry.ex             # Oban telemetry setup
├── temporary_materialization_store.ex # Job-scoped temporary provider download files
└── supervisor.ex                 # Starts Oban under the :ingestion role

lib/zaq/embedding/
└── client.ex                     # Generic OpenAI-compatible embedding HTTP client

lib/zaq/ingestion/
└── document_processor_behaviour.ex  # Behaviour contract (Zaq.DocumentProcessorBehaviour) for document processor implementations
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
- Image-to-text config (Scaleway API key) loaded via `Zaq.System.get_image_to_text_config/0`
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
- **Python pre-processing pipeline** — non-Markdown files are converted to Markdown before chunking; image descriptions are injected via Scaleway Vision API when a key is configured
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
- **Temporary materialization cleanup** (`RecordSource`, `TemporaryMaterializationStore`, `IngestWorker`): every job-scoped temporary root returned in `cleanup_paths` is removed after processing.
- **Chunking bounds** (`DocumentChunker`): emitted chunks respect configured token bounds and preserve deterministic ordering/indexing.
- **Job counter/state consistency** (`IngestChunkWorker`, `JobLifecycle`): parent totals and terminal statuses remain coherent for any mix of completed/failed chunk states.
- **Permission safety defaults** (`Permission` and access checks): missing permission rows make files private by default — only Everyone, person, or team permission rows grant access.

If a change touches one of these areas and no property test is added, document the reason in the PR.

---

## What's Left

### Should Do
- [ ] Support non-markdown file types (PDF, DOCX) natively via `DocumentProcessor.Behaviour` (Python pipeline is a bridge)
- [ ] Add chunk deduplication (same content, different source)
- [ ] Expose ingestion progress as percentage in `IngestJob`
- [ ] Batch/stream `prepare_file_chunks/1` payload persistence for very large documents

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
