defmodule Zaq.Ingestion.MultilingualRealIngestionTest do
  @moduledoc """
  Runs four real Markdown fixtures through file read, layout chunking, Lingua,
  external embedding HTTP, persistence and document progress materialization.
  Only the external embedding HTTP response is stubbed.
  """

  use Zaq.DataCase, async: false

  import Zaq.Ingestion.ChunkFixtures, only: [list_chunks_by_document: 1]

  alias Ecto.Adapters.SQL.Sandbox

  alias Zaq.Ingestion.{
    Chunk,
    Document,
    DocumentIngestionSummary,
    DocumentProcessor,
    FTSBackend,
    IngestChunkJob,
    IngestChunkWorker,
    IngestJob,
    IngestWorker
  }

  alias Zaq.Repo
  alias Zaq.SystemConfigFixtures
  alias Zaq.TestSupport.OpenAIStub

  @dimension 1536
  @fixture_dir Path.expand("../../fixtures/multilingual_ingestion", __DIR__)

  setup_all do
    Sandbox.mode(Repo, :auto)

    try do
      Chunk.create_table(@dimension)
    after
      Sandbox.mode(Repo, :manual)
    end

    :ok
  end

  setup do
    FTSBackend.reset_cache()
    :persistent_term.put({FTSBackend, :backend}, FTSBackend.Native)
    SystemConfigFixtures.seed_embedding_config(%{model: "test-model", dimension: "#{@dimension}"})

    original_processor = Application.get_env(:zaq, :document_processor)
    Application.put_env(:zaq, :document_processor, DocumentProcessor)

    Req.Test.stub(Zaq.Embedding.Client, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, OpenAIStub.embedding_response(@dimension) |> Jason.encode!())
    end)

    on_exit(fn ->
      FTSBackend.reset_cache()

      if is_nil(original_processor),
        do: Application.delete_env(:zaq, :document_processor),
        else: Application.put_env(:zaq, :document_processor, original_processor)
    end)

    :ok
  end

  for {name, expected} <- [
        {"english", ~w(english)},
        {"english_french", ~w(english french)},
        {"arabic", ~w(arabic)},
        {"english_french_arabic", ~w(arabic english french)}
      ] do
    test "#{name} Markdown fixture persists chunk languages and returns a direct-call report" do
      fixture = Path.join(@fixture_dir, unquote(name) <> ".md")

      assert {:ok, document, report} = DocumentProcessor.process_single_file_with_report(fixture)
      chunks = list_chunks_by_document(document.id)
      stored = Repo.get!(Document, document.id)
      assert chunks != []
      assert report.failed_chunks == 0
      assert report.ingested_chunks == length(chunks)
      assert report.total_chunks == length(chunks)
      assert Enum.sort(Enum.uniq(Enum.map(chunks, & &1.language))) == unquote(expected)
      assert report.failed_chunk_indices == []
      assert DocumentIngestionSummary.current(stored) == nil
      refute Repo.exists?(IngestJob)
      assert stored.source == document.source
      assert stored.content == File.read!(fixture)

      for chunk <- chunks do
        assert chunk.document_id == document.id
        assert chunk.section_path != []
        assert chunk.metadata["search_configuration"] == chunk.language

        assert {:ok, %Postgrex.Result{rows: [[true]]}} =
                 Repo.query(
                   "SELECT content_tsv = to_tsvector($1::text::regconfig, content) FROM chunks WHERE id = $2",
                   ["pg_catalog.#{chunk.language}", chunk.id]
                 )
      end
    end
  end

  test "the real chunk worker indexes multilingual payloads and finalizes the run summary" do
    fixture = Path.join(@fixture_dir, "english_french_arabic.md")

    {:ok, job} =
      %IngestJob{}
      |> IngestJob.changeset(%{
        file_path: fixture,
        mode: "inline",
        status: "processing"
      })
      |> Repo.insert()

    Oban.Testing.with_testing_mode(:manual, fn ->
      assert :ok =
               IngestWorker.perform(%Oban.Job{
                 args: %{"job_id" => job.id},
                 attempt: 1,
                 max_attempts: 3
               })
    end)

    job = Repo.get!(IngestJob, job.id)
    document = Repo.get!(Document, job.document_id)

    for index <- 1..job.total_chunks do
      chunk_job = Repo.get_by!(IngestChunkJob, ingest_job_id: job.id, chunk_index: index)

      assert :ok =
               IngestChunkWorker.perform(%Oban.Job{
                 args: %{"job_id" => job.id, "chunk_job_id" => chunk_job.id},
                 attempt: 1,
                 max_attempts: 5
               })
    end

    stored = Repo.get!(Document, document.id)
    chunks = list_chunks_by_document(document.id)
    summary = DocumentIngestionSummary.current(stored)

    assert Repo.get!(IngestJob, job.id).status == "completed"
    assert summary["status"] == "completed"
    assert summary["detected_languages"] == ~w(arabic english french)
    assert summary["total_chunks_detected"] == job.total_chunks
    assert summary["total_chunks_indexed"] == length(chunks)
    assert summary["total_chunks_simple_indexed"] == 0
    assert Enum.sort(Enum.uniq(Enum.map(chunks, & &1.language))) == ~w(arabic english french)

    for chunk <- chunks do
      assert chunk.document_id == stored.id
      assert chunk.section_path != []
      assert chunk.metadata["search_configuration"] == chunk.language
    end
  end

  test "a direct embedding failure reports the failed chunk and direct retry repairs the index" do
    fixture = Path.join(@fixture_dir, "english_french.md")

    Req.Test.stub(Zaq.Embedding.Client, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)

      if String.contains?(Jason.decode!(raw)["input"], "Instructions de maintenance") do
        Plug.Conn.send_resp(conn, 503, "embedding unavailable")
      else
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, OpenAIStub.embedding_response(@dimension) |> Jason.encode!())
      end
    end)

    assert {:ok, document, report} = DocumentProcessor.process_single_file_with_report(fixture)
    assert report.failed_chunks == 1
    assert [failed_index] = report.failed_chunk_indices
    assert report.total_chunks == 2
    assert report.ingested_chunks == 1
    assert [%{language: "english"}] = list_chunks_by_document(document.id)
    refute Chunk.get_by_index(document.id, failed_index)

    Req.Test.stub(Zaq.Embedding.Client, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, OpenAIStub.embedding_response(@dimension) |> Jason.encode!())
    end)

    assert {:ok, _document, retry_report} =
             DocumentProcessor.process_single_file_with_report(fixture,
               reset_chunks: false,
               retry_chunk_indices: [failed_index]
             )

    assert retry_report.failed_chunks == 0
    assert retry_report.ingested_chunks == 2
    assert retry_report.failed_chunk_indices == []
    assert %{language: "french"} = Chunk.get_by_index(document.id, failed_index)
    assert DocumentIngestionSummary.current(Repo.get!(Document, document.id)) == nil
    refute Repo.exists?(IngestJob)
  end
end
