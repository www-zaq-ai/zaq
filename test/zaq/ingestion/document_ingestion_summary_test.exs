defmodule Zaq.Ingestion.DocumentIngestionSummaryTest do
  use Zaq.DataCase, async: false
  use ExUnitProperties

  alias Zaq.Ingestion.{Chunk, Document, DocumentIngestionSummary, IngestChunkJob, IngestJob}
  alias Zaq.Repo

  setup do
    :ok = Chunk.create_table(1536)
  end

  test "counts language-specific, simple and unindexed chunks without overlapping" do
    statuses = ~w(completed completed failed_final pending)
    languages = ~w(french japanese arabic german)
    document = create_run(statuses, languages)

    assert %{
             "total_chunks_detected" => 4,
             "total_chunks_indexed" => 2,
             "total_chunks_simple_indexed" => 1,
             "detected_languages" => ["arabic", "french", "german", "japanese"],
             "errors" => [
               %{"chunk_index" => 3, "language" => "arabic", "message" => "Embedding failed"}
             ]
           } = summary = DocumentIngestionSummary.current(document)

    refute Map.has_key?(summary, "indexed_languages")
  end

  property "simple-indexed is a subset of indexed, and indexed never exceeds detected" do
    check all(statuses <- list_of(member_of(~w(completed pending failed_final)), max_length: 35)) do
      document = create_run(statuses, List.duplicate("urdu", length(statuses)))
      summary = DocumentIngestionSummary.current(document)

      assert 0 <= summary["total_chunks_simple_indexed"]
      assert summary["total_chunks_simple_indexed"] <= summary["total_chunks_indexed"]
      assert summary["total_chunks_indexed"] <= summary["total_chunks_detected"]
    end
  end

  defp create_run(statuses, languages) do
    failed = for {"failed_final", index} <- Enum.with_index(statuses, 1), do: index

    job =
      %IngestJob{}
      |> IngestJob.changeset(%{
        file_path: "summary-#{Ecto.UUID.generate()}.md",
        total_chunks: length(statuses),
        ingested_chunks: Enum.count(statuses, &(&1 == "completed")),
        failed_chunk_indices: failed
      })
      |> Repo.insert!()

    {:ok, document} = Document.create(%{source: job.file_path})
    document = Repo.update!(Ecto.Changeset.change(document, chunk_refresh_id: job.id))
    Repo.update!(IngestJob.changeset(job, %{document_id: document.id}))

    statuses
    |> Enum.zip(languages)
    |> Enum.with_index(1)
    |> Enum.each(fn {{status, language}, index} ->
      save_child(job.id, document.id, index, status, language)
    end)

    document
  end

  defp save_child(job_id, document_id, index, status, language) do
    Repo.insert!(%IngestChunkJob{
      ingest_job_id: job_id,
      document_id: document_id,
      chunk_index: index,
      chunk_payload: %{"language" => language},
      indexed_at: if(status == "completed", do: DateTime.utc_now()),
      error: if(status == "failed_final", do: "Embedding failed")
    })

    if status == "completed" do
      configuration = if rem(index, 2) == 0, do: "simple", else: language

      {:ok, _} =
        Chunk.create(%{
          document_id: document_id,
          chunk_index: index,
          content: "Indexed text",
          language: language,
          metadata: %{"search_configuration" => configuration}
        })
    end
  end
end
