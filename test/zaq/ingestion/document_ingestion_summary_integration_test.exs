defmodule Zaq.Ingestion.DocumentIngestionSummaryIntegrationTest do
  use Zaq.DataCase, async: false

  alias Zaq.Ingestion.{Chunk, Document, DocumentIngestionSummary, IngestChunkJob, IngestJob}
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
    Repo.update!(IngestChunkJob.changeset(failed, %{error: nil, indexed_at: DateTime.utc_now()}))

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

    Repo.update!(IngestChunkJob.changeset(failed, %{error: nil}))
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
      Repo.update!(IngestChunkJob.changeset(chunk, %{indexed_at: DateTime.utc_now()}))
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
