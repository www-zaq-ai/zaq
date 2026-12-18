defmodule Zaq.Ingestion.DocumentIngestionSummaryIntegrationTest do
  use Zaq.DataCase, async: false

  alias Zaq.Ingestion.{
    Chunk,
    Document,
    DocumentIngestionSummary,
    FTSBackend,
    IngestChunkJob,
    IngestJob
  }

  alias Zaq.Permissions
  alias Zaq.Repo

  setup do
    :ok = Chunk.create_table(1536)
  end

  test "progress survives reload and clears errors once the same job retries" do
    {document, job} =
      start_run("retry.md", %{total_chunks: 2, ingested_chunks: 1, failed_chunk_indices: [2]})

    child(job, 1, "french")
    failed = child(job, 2, "arabic", "Embedding unavailable")
    store_chunk(document.id, 1, "french", "simple")
    store_chunk(document.id, 1, "french", "simple")

    assert %{
             "job_id" => job_id,
             "total_chunks_detected" => 2,
             "total_chunks_indexed" => 1,
             "total_chunks_simple_indexed" => 1,
             "detected_languages" => ["arabic", "french"],
             "errors" => [%{"chunk_index" => 2, "message" => "Embedding unavailable"}]
           } = DocumentIngestionSummary.current(Repo.get!(Document, document.id))

    assert job_id == job.id
    store_chunk(document.id, 2, "arabic", "arabic")
    Repo.update!(Ecto.Changeset.change(failed, error: nil, indexed_at: DateTime.utc_now()))

    Repo.update!(
      IngestJob.changeset(job, %{
        status: "completed",
        ingested_chunks: 2,
        failed_chunk_indices: []
      })
    )

    assert %{
             "job_id" => ^job_id,
             "total_chunks_indexed" => 2,
             "total_chunks_simple_indexed" => 1,
             "total_errors" => 0,
             "errors" => []
           } = DocumentIngestionSummary.current(Repo.get!(Document, document.id))

    assert Repo.get!(Document, document.id) == document
  end

  test "batch read matches the active generation even if another job is newer or retried later" do
    {first, obsolete} =
      start_run("progress-isolation.md", %{total_chunks: 1, failed_chunk_indices: [1]})

    failed = child(obsolete, 1, "japanese", "obsolete error")

    {current, job} = start_run(first.source, %{total_chunks: 1, ingested_chunks: 1})
    child(job, 1, "english")
    store_chunk(current.id, 1, "english", "english")

    queued = create_job(current.source, %{document_id: current.id, total_chunks: 2})
    child(queued, 1, "german")

    Repo.update!(Ecto.Changeset.change(failed, error: nil))
    Repo.update!(IngestJob.changeset(obsolete, %{status: "processing", failed_chunk_indices: []}))

    {other, other_job} = start_run("other.md", %{total_chunks: 1, failed_chunk_indices: [1]})
    child(other_job, 1, "urdu", "other error")
    assert {:ok, _grant} = Permissions.grant_public(current)

    current_source = current.source
    other_source = other.source

    assert %{
             ^current_source => %{
               "job_id" => job_id,
               "detected_languages" => ["english"],
               "total_chunks_indexed" => 1,
               "total_errors" => 0
             },
             ^other_source => %{"job_id" => other_id, "detected_languages" => ["urdu"]}
           } =
             DocumentIngestionSummary.for_sources([current.source, other.source], %{
               skip_permissions: true
             })

    assert job_id == job.id
    assert other_id == other_job.id

    assert Map.keys(DocumentIngestionSummary.for_sources([current.source, other.source], %{})) ==
             [current.source]

    assert Repo.get!(Document, current.id) == current

    action_document =
      current |> Ecto.Changeset.change(chunk_refresh_id: Ecto.UUID.generate()) |> Repo.update!()

    assert DocumentIngestionSummary.current(action_document) == nil
  end

  test "reads historical metadata only while the document has no new generation" do
    legacy = %{"total_chunks_detected" => 2, "detected_languages" => ["french"]}
    attrs = %{source: "legacy.md", metadata: %{"ingestion" => legacy}}
    {:ok, document} = Document.create(attrs)
    assert DocumentIngestionSummary.current(document) == legacy

    replacement =
      Repo.update!(Ecto.Changeset.change(document, chunk_refresh_id: Ecto.UUID.generate()))

    assert DocumentIngestionSummary.current(replacement) == nil
  end

  test "omits requested documents that are not readable" do
    {document, job} = start_run("private-summary.md", %{total_chunks: 1})
    source = document.source

    assert %{
             ^source => %{
               "job_id" => job_id,
               "total_chunks_detected" => 1
             }
           } =
             DocumentIngestionSummary.for_sources([document.source], %{skip_permissions: true})

    assert job_id == job.id
    assert DocumentIngestionSummary.for_sources([document.source], %{}) == %{}
  end

  test "uses saved progress for a markerless document only when its job is not live" do
    saved_job_id = Ecto.UUID.generate()

    legacy = %{
      "job_id" => saved_job_id,
      "total_chunks_detected" => 9,
      "detected_languages" => ["french"]
    }

    assert {:ok, document} =
             Document.create(%{
               source: "legacy-summary-with-job.md",
               metadata: %{"ingestion" => legacy}
             })

    job = create_job(document.source, %{document_id: document.id, total_chunks: 2})
    child(job, 1, "german")

    assert DocumentIngestionSummary.current(document) == legacy

    live_legacy = Map.put(legacy, "job_id", job.id)

    document =
      Repo.update!(Ecto.Changeset.change(document, metadata: %{"ingestion" => live_legacy}))

    assert %{
             "job_id" => job_id,
             "total_chunks_detected" => 2,
             "detected_languages" => ["german"]
           } = DocumentIngestionSummary.current(document)

    assert job_id == job.id
  end

  test "uses the job matching a timestamp-only generation marker" do
    assert {:ok, document} =
             Document.create(%{
               source: "timestamp-only-summary.md",
               metadata: %{"ingestion" => %{"total_chunks_detected" => 9}}
             })

    matching_job =
      create_job(document.source, %{document_id: document.id, total_chunks: 1})

    newer_job =
      create_job(document.source, %{document_id: document.id, total_chunks: 2})

    matching_time = ~U[2026-01-02 03:04:05.000000Z]
    newer_time = ~U[2026-01-02 03:04:06.000000Z]
    matching_job = Repo.update!(Ecto.Changeset.change(matching_job, inserted_at: matching_time))
    newer_job = Repo.update!(Ecto.Changeset.change(newer_job, inserted_at: newer_time))
    child(matching_job, 1, "english")
    child(newer_job, 1, "french")

    document =
      Repo.update!(
        Ecto.Changeset.change(document, chunk_refresh_started_at: matching_job.inserted_at)
      )

    assert %{
             "job_id" => job_id,
             "total_chunks_detected" => 1,
             "detected_languages" => ["english"]
           } = DocumentIngestionSummary.current(document)

    assert job_id == matching_job.id

    stale_document =
      Repo.update!(
        Ecto.Changeset.change(document,
          chunk_refresh_started_at: DateTime.add(matching_job.inserted_at, -1, :second)
        )
      )

    assert DocumentIngestionSummary.current(stale_document) == nil
  end

  test "reports the cached ParadeDB backend in the current summary" do
    {document, job} = start_run("paradedb-summary.md", %{total_chunks: 1})
    cached_backend = :persistent_term.get({FTSBackend, :backend}, :missing)

    on_exit(fn ->
      case cached_backend do
        :missing -> :persistent_term.erase({FTSBackend, :backend})
        backend -> :persistent_term.put({FTSBackend, :backend}, backend)
      end
    end)

    :persistent_term.put({FTSBackend, :backend}, FTSBackend.ParadeDB)

    assert %{
             "job_id" => job_id,
             "index_backend" => "parade_db"
           } = DocumentIngestionSummary.current(document)

    assert job_id == job.id
  end

  defp start_run(source, attrs) do
    job = create_job(source, attrs)

    {:ok, document} =
      Document.insert_new(%{
        source: source,
        content: "Markdown",
        metadata: %{"provider" => "disk"}
      })

    document = Repo.update!(Ecto.Changeset.change(document, chunk_refresh_id: job.id))

    {document, Repo.update!(IngestJob.changeset(job, %{document_id: document.id}))}
  end

  defp create_job(source, attrs) do
    %IngestJob{}
    |> IngestJob.changeset(Map.merge(%{file_path: source, status: "processing"}, attrs))
    |> Repo.insert!()
  end

  defp child(job, index, language, error \\ nil) do
    Repo.insert!(%IngestChunkJob{
      ingest_job_id: job.id,
      document_id: job.document_id,
      chunk_index: index,
      chunk_payload: %{"language" => language},
      error: error
    })
  end

  defp store_chunk(document_id, index, language, configuration) do
    with %Document{chunk_refresh_id: run_id} <- Repo.get(Document, document_id),
         %IngestChunkJob{} = chunk <-
           Repo.get_by(IngestChunkJob, ingest_job_id: run_id, chunk_index: index) do
      Repo.update!(Ecto.Changeset.change(chunk, indexed_at: DateTime.utc_now()))
    end

    {:ok, _} =
      Chunk.create(%{
        document_id: document_id,
        chunk_index: index,
        language: language,
        content: "Indexed content",
        metadata: %{"search_configuration" => configuration}
      })
  end
end
