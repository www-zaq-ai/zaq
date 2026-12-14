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
    FTSBackend,
    IngestChunkJob,
    IngestChunkWorker,
    IngestJob
  }

  alias Zaq.Repo
  alias Zaq.SystemConfigFixtures
  alias Zaq.TestSupport.{IndexingFixtures, OpenAIStub}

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

    Req.Test.stub(Zaq.Embedding.Client, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, OpenAIStub.embedding_response(@dimension) |> Jason.encode!())
    end)

    on_exit(&FTSBackend.reset_cache/0)

    :ok
  end

  for {name, expected} <- [
        {"english", ~w(english)},
        {"english_french", ~w(english french)},
        {"arabic", ~w(arabic)},
        {"english_french_arabic", ~w(arabic english french)}
      ] do
    test "#{name} Markdown fixture persists chunk languages and reports queued progress" do
      fixture = Path.join(@fixture_dir, unquote(name) <> ".md")

      assert {:ok, document, job} = IndexingFixtures.index_markdown_fixture!(fixture)
      chunks = list_chunks_by_document(document.id)
      stored = Repo.get!(Document, document.id)
      assert chunks != []
      summary = DocumentIngestionSummary.current(stored)
      assert job.failed_chunks == 0
      assert job.ingested_chunks == length(chunks)
      assert job.total_chunks == length(chunks)
      assert Enum.sort(Enum.uniq(Enum.map(chunks, & &1.language))) == unquote(expected)
      assert stored.chunk_refresh_id == job.id
      assert summary["status"] == "completed"
      assert summary["detected_languages"] == unquote(expected)
      assert summary["total_chunks_detected"] == job.total_chunks
      assert summary["total_chunks_indexed"] == length(chunks)
      assert summary["total_chunks_simple_indexed"] == 0
      assert summary["errors"] == []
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

  test "processing Actions agree with queued indexing across a partial retry" do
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

    source = "data_source/disk/fixtures/#{Path.basename(fixture)}"
    {:ok, %{id: document_id}} = Document.create(%{source: source, content: "Older content"})

    {:ok, reader} = People.create_person(%{full_name: "Ingestion parity reader"})

    assert {:ok, %{id: grant_id}} =
             Ingestion.set_document_permission(document_id, :person, reader.id, ["read"])

    Oban.Testing.with_testing_mode(:manual, fn ->
      job = IndexingFixtures.queue_download!(Path.basename(fixture), markdown)
      assert %{success: 1} = Oban.drain_queue(queue: :ingestion)

      assert %{document_id: nil, total_chunks: 2} = Repo.get!(IngestJob, job.id)
      assert [%{id: ^grant_id}] = Ingestion.list_document_permissions(document_id)
      refute_received {:embedded, _input}

      stub_recorded_embeddings(Map.put(responses, second.embedding_input, :reject))
      child = Repo.get_by!(IngestChunkJob, ingest_job_id: job.id, chunk_index: second.chunk_index)

      [worker] =
        Oban.Testing.all_enqueued(
          repo: Repo,
          worker: IngestChunkWorker,
          args: IngestChunkWorker.args(child)
        )

      worker |> Ecto.Changeset.change(max_attempts: 1) |> Repo.update!()
      assert %{success: 1, discard: 1} = Oban.drain_queue(queue: :ingestion_chunks)
      assert_received {:embedded, input} when input == first.embedding_input
      assert_received {:embedded, input} when input == second.embedding_input
      refute_received {:embedded, _input}

      assert %{status: "completed_with_errors", ingested_chunks: 1, failed_chunks: 1} =
               Repo.get!(IngestJob, job.id)

      assert [successful_chunk] = list_chunks_by_document(document_id)
      assert successful_chunk.language == "english"
      refute Chunk.get_by_index(document_id, second.chunk_index)

      assert %{"total_chunks_detected" => 2, "errors" => [%{"chunk_index" => failed_index}]} =
               DocumentIngestionSummary.current(Repo.get!(Document, document_id))

      assert failed_index == second.chunk_index
      assert [%{id: ^grant_id}] = Ingestion.list_document_permissions(document_id)
      assert {:ok, _grant} = Ingestion.delete_document_permission(grant_id)
      assert {:ok, _job} = Ingestion.retry_job(job.id)

      assert [%Oban.Job{id: retried_id}] =
               Oban.Testing.all_enqueued(
                 repo: Repo,
                 worker: IngestChunkWorker,
                 args: %{"job_id" => job.id}
               )

      assert retried_id == worker.id
      stub_recorded_embeddings(Map.take(responses, [second.embedding_input]))
      assert %{success: 1} = Oban.drain_queue(queue: :ingestion_chunks)
      assert_received {:embedded, input} when input == second.embedding_input
      refute_received {:embedded, _input}

      assert %{status: "completed", ingested_chunks: 2, failed_chunks: 0} =
               Repo.get!(IngestJob, job.id)

      assert [stored_first, %{language: "french"}] =
               queued_chunks =
               list_chunks_by_document(document_id)

      assert stored_first.id == successful_chunk.id

      assert %{"errors" => []} =
               DocumentIngestionSummary.current(Repo.get!(Document, document_id))

      for {stored, chunk, vector} <- Enum.zip([queued_chunks, prepared, vectors]) do
        assert stored.chunk_index == chunk.chunk_index
        assert stored.content == chunk.content
        assert stored.section_path == chunk.section_path
        assert is_binary(stored.metadata["section_id"])

        assert Map.drop(stored.metadata, ["search_configuration", "section_id"]) ==
                 json_metadata(Map.delete(chunk.metadata, :section_id))

        assert stored.embedding == Pgvector.HalfVector.new(vector.vector)
      end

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

  defp json_metadata(metadata), do: metadata |> Jason.encode!() |> Jason.decode!()
end
