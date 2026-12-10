defmodule Zaq.Ingestion.MultilingualRealIngestionTest do
  @moduledoc """
  Runs four real Markdown fixtures through file read, layout chunking, Lingua,
  external embedding HTTP, persistence and document progress materialization.
  Only the external embedding HTTP response is stubbed.
  """

  use Zaq.DataCase, async: false

  import Zaq.Ingestion.ChunkFixtures, only: [list_chunks_by_document: 1]

  alias Ecto.Adapters.SQL.Sandbox

  alias Zaq.Accounts.People
  alias Zaq.Agent.Tools.Ingestion.{ChunkContent, GenerateEmbeddings}
  alias Zaq.Embedding.Client
  alias Zaq.Ingestion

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

  test "processing Actions and both ingestion paths agree across a queued partial retry" do
    fixture = Path.join(@fixture_dir, "english_french.md")
    markdown = File.read!(fixture)

    assert {:ok, %{chunks: [first, second] = prepared}} =
             Jido.Exec.run(ChunkContent, %{content: markdown}, %{})

    inputs = Enum.map(prepared, & &1.embedding_input)
    responses = %{first.embedding_input => 0.125, second.embedding_input => 0.25}
    stub_recorded_embeddings(responses)

    assert {:ok, %{results: [%{index: 1, status: "ok"}, %{index: 2, status: "ok"}] = vectors}} =
             Jido.Exec.run(GenerateEmbeddings, %{texts: inputs}, %{})

    assert_received {:embedded, input} when input == first.embedding_input
    assert_received {:embedded, input} when input == second.embedding_input
    refute_received {:embedded, _input}

    {:ok, %{id: document_id}} =
      DocumentProcessor.store_document("Older content", Path.basename(fixture))

    {:ok, reader} = People.create_person(%{full_name: "Ingestion parity reader"})

    assert {:ok, %{id: grant_id}} =
             Ingestion.set_document_permission(document_id, :person, reader.id, ["read"])

    assert {:ok, %{id: ^document_id}, %{ingested_chunks: 2}} =
             DocumentProcessor.process_single_file_with_report(fixture)

    assert_received {:embedded, input} when input == first.embedding_input
    assert_received {:embedded, input} when input == second.embedding_input
    refute_received {:embedded, _input}

    assert [%{id: ^grant_id}] = Ingestion.list_document_permissions(document_id)
    inline_chunks = list_chunks_by_document(document_id)

    for {stored, chunk, vector} <- Enum.zip([inline_chunks, prepared, vectors]) do
      assert stored.chunk_index == chunk.chunk_index
      assert stored.content == chunk.content
      assert stored.section_path == chunk.section_path
      assert is_binary(stored.metadata["section_id"])

      assert Map.drop(stored.metadata, ["search_configuration", "section_id"]) ==
               json_metadata(Map.delete(chunk.metadata, :section_id))

      assert stored.embedding == Pgvector.HalfVector.new(vector.vector)
    end

    job =
      %IngestJob{}
      |> IngestJob.changeset(%{file_path: fixture, mode: "async", status: "pending"})
      |> Repo.insert!()

    Oban.Testing.with_testing_mode(:manual, fn ->
      assert :ok =
               IngestWorker.perform(%Oban.Job{
                 args: %{"job_id" => job.id},
                 attempt: 1,
                 max_attempts: 3
               })

      assert %{document_id: ^document_id, total_chunks: 2} = Repo.get!(IngestJob, job.id)
      assert [%{id: ^grant_id}] = Ingestion.list_document_permissions(document_id)
      refute_received {:embedded, _input}

      stub_recorded_embeddings(Map.put(responses, second.embedding_input, :reject))
      assert :ok = perform_chunk(job.id, first.chunk_index, 1)
      assert :ok = perform_chunk(job.id, second.chunk_index, 5)
      assert_received {:embedded, input} when input == first.embedding_input
      assert_received {:embedded, input} when input == second.embedding_input
      refute_received {:embedded, _input}

      assert %{status: "completed_with_errors", ingested_chunks: 1, failed_chunks: 1} =
               Repo.get!(IngestJob, job.id)

      assert [successful_chunk] = list_chunks_by_document(document_id)
      assert {:ok, _grant} = Ingestion.delete_document_permission(grant_id)
      assert {:ok, _job} = Ingestion.retry_job(job.id)

      assert [%Oban.Job{args: %{"retry_failed_chunks" => true}} = retry_job] =
               Oban.Testing.all_enqueued(
                 repo: Repo,
                 worker: IngestWorker,
                 args: %{"job_id" => job.id}
               )

      stub_recorded_embeddings(Map.take(responses, [second.embedding_input]))
      assert :ok = IngestWorker.perform(%{retry_job | attempt: 1})
      refute_received {:embedded, _input}

      assert :ok = perform_chunk(job.id, second.chunk_index, 1)
      assert_received {:embedded, input} when input == second.embedding_input
      refute_received {:embedded, _input}

      assert %{status: "completed", ingested_chunks: 2, failed_chunks: 0} =
               Repo.get!(IngestJob, job.id)

      assert [stored_first, _stored_second] = queued_chunks = list_chunks_by_document(document_id)
      assert stored_first.id == successful_chunk.id
      assert Enum.map(queued_chunks, &chunk_fields/1) == Enum.map(inline_chunks, &chunk_fields/1)
      assert Ingestion.list_document_permissions(document_id) == []
    end)
  end

  defp stub_recorded_embeddings(responses) do
    test = self()

    Req.Test.stub(Client, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      input = Jason.decode!(body)["input"]
      send(test, {:embedded, input})

      case Map.fetch!(responses, input) do
        :reject -> Plug.Conn.send_resp(conn, 400, "embedding rejected")
        value -> Req.Test.json(conn, OpenAIStub.embedding_response(@dimension, value))
      end
    end)
  end

  defp perform_chunk(job_id, index, attempt) do
    chunk_job = Repo.get_by!(IngestChunkJob, ingest_job_id: job_id, chunk_index: index)

    IngestChunkWorker.perform(%Oban.Job{
      args: %{"job_id" => job_id, "chunk_job_id" => chunk_job.id},
      attempt: attempt,
      max_attempts: 5
    })
  end

  defp json_metadata(metadata), do: metadata |> Jason.encode!() |> Jason.decode!()

  defp chunk_fields(chunk) do
    chunk
    |> Map.take([:chunk_index, :content, :section_path, :metadata, :language, :embedding])
    |> Map.update!(:metadata, &Map.delete(&1, "section_id"))
  end
end
