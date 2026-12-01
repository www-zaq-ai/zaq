defmodule Zaq.Ingestion.IngestChunkWorkerTest do
  use Zaq.DataCase, async: false

  alias Zaq.Ingestion.{
    Chunk,
    ChunkRefresh,
    Document,
    IngestChunkJob,
    IngestChunkWorker,
    IngestJob
  }

  alias Zaq.Repo

  defmodule RateLimitProcessor do
    def store_chunk_with_metadata(_chunk, _document_id, _chunk_index, _requested_at) do
      {:error, {:rate_limited, 42, %{status: 429}}}
    end
  end

  defmodule SuccessProcessor do
    def store_chunk_with_metadata(_chunk, _document_id, _chunk_index, _requested_at) do
      {:ok, %{id: 1}}
    end
  end

  defmodule FailingProcessor do
    def store_chunk_with_metadata(_chunk, _document_id, _chunk_index, _requested_at) do
      {:error, :boom}
    end
  end

  defmodule BinaryFailingProcessor do
    def store_chunk_with_metadata(_chunk, _document_id, _chunk_index, _requested_at) do
      {:error, "provider unavailable"}
    end
  end

  defmodule MapFailingProcessor do
    def store_chunk_with_metadata(_chunk, _document_id, _chunk_index, _requested_at) do
      {:error, %{reason: :invalid_payload}}
    end
  end

  defmodule DBConnectionFailingProcessor do
    def store_chunk_with_metadata(_chunk, _document_id, _chunk_index, _requested_at) do
      {:error, %DBConnection.ConnectionError{message: "connection down"}}
    end
  end

  defmodule PostgrexFailingProcessor do
    def store_chunk_with_metadata(_chunk, _document_id, _chunk_index, _requested_at) do
      {:error, %Postgrex.Error{}}
    end
  end

  defmodule SupersedingProcessor do
    def store_chunk_with_metadata(_chunk, document_id, _index, requested_at) do
      send(self(), :embedding_started)
      document = Zaq.Repo.get!(Document, document_id)
      newer = DateTime.add(requested_at, 1, :second)
      {:ok, _} = Document.upsert(%{source: document.source, content: "Replacement"}, newer)

      ChunkRefresh.pipeline_write(
        document_id,
        fn -> send(self(), :stale_insert) end,
        requested_at
      )
    end
  end

  setup do
    :ok = Chunk.create_table(1536)
    original_processor = Application.get_env(:zaq, :document_processor)

    on_exit(fn ->
      if is_nil(original_processor) do
        Application.delete_env(:zaq, :document_processor)
      else
        Application.put_env(:zaq, :document_processor, original_processor)
      end
    end)

    :ok
  end

  defp create_job(attrs \\ %{}) do
    %IngestJob{}
    |> IngestJob.changeset(
      Map.merge(%{file_path: "docs/chunk-worker.md", status: "processing", mode: "async"}, attrs)
    )
    |> Repo.insert!()
  end

  defp create_chunk_job(job, attrs) do
    document_id = Map.fetch!(attrs, :document_id)

    if is_nil(job.document_id) do
      job |> IngestJob.changeset(%{document_id: document_id}) |> Repo.update!()
    end

    %IngestChunkJob{}
    |> IngestChunkJob.changeset(
      Map.merge(
        %{
          ingest_job_id: job.id,
          chunk_index: 1,
          chunk_payload: %{"content" => "chunk content", "metadata" => %{}},
          status: "pending"
        },
        attrs
      )
    )
    |> Repo.insert!()
  end

  defp create_document(attrs \\ %{}) do
    default = %{
      source: "chunk-worker-#{System.unique_integer([:positive])}.md",
      content: "# Test"
    }

    %Document{}
    |> Document.changeset(Map.merge(default, attrs))
    |> Repo.insert!()
  end

  test "cancels a superseded chunk without entering the processor" do
    Application.put_env(:zaq, :document_processor, SupersedingProcessor)
    doc = create_document()
    job = create_job(%{document_id: doc.id})
    chunk_job = create_chunk_job(job, %{document_id: doc.id})
    newer = DateTime.add(job.inserted_at, 1, :second)
    assert {:ok, _} = Document.upsert(%{source: doc.source, content: "Replacement"}, newer)

    assert {:cancel, :stale_refresh} = perform_once(job, chunk_job)
    refute_received :embedding_started
    assert Repo.get!(IngestJob, job.id).status == "failed"
  end

  test "a refresh that wins during embedding still fences the write" do
    Application.put_env(:zaq, :document_processor, SupersedingProcessor)
    doc = create_document()
    job = create_job(%{document_id: doc.id})
    chunk_job = create_chunk_job(job, %{document_id: doc.id})

    assert {:cancel, :stale_refresh} = perform_once(job, chunk_job)
    assert_received :embedding_started
    refute_received :stale_insert
  end

  @tag :tmp_dir
  test "loads a cold processor before choosing its generation-aware arity", %{tmp_dir: dir} do
    [{module, binary}] =
      Code.compile_string("""
      defmodule Zaq.Ingestion.ColdChunkProcessorFixture do
        def store_chunk_with_metadata(_, _, _, requested_at) do
          send(self(), {:generation, requested_at})
          {:ok, %{}}
        end
      end
      """)

    :code.delete(module)
    :code.purge(module)
    File.write!(Path.join(dir, "#{module}.beam"), binary)
    true = Code.prepend_path(dir)

    on_exit(fn ->
      Code.delete_path(dir)
      :code.delete(module)
      :code.purge(module)
    end)

    refute :code.is_loaded(module)
    Application.put_env(:zaq, :document_processor, module)
    doc = create_document()
    job = create_job(%{document_id: doc.id})
    chunk_job = create_chunk_job(job, %{document_id: doc.id})

    assert :ok = perform_once(job, chunk_job)
    assert_received {:generation, requested_at}
    assert requested_at == job.inserted_at
  end

  defp perform_once(job, chunk_job) do
    IngestChunkWorker.perform(%Oban.Job{
      args: %{"chunk_job_id" => chunk_job.id, "job_id" => job.id},
      attempt: 1,
      max_attempts: 5
    })
  end

  test "snoozes using rate_limited delay and keeps chunk pending" do
    Application.put_env(:zaq, :document_processor, RateLimitProcessor)

    job = create_job()
    document = create_document()
    chunk_job = create_chunk_job(job, %{document_id: document.id})

    assert {:snooze, 42} =
             IngestChunkWorker.perform(%Oban.Job{
               args: %{"chunk_job_id" => chunk_job.id, "job_id" => job.id},
               attempt: 1,
               max_attempts: 5
             })

    refreshed_chunk_job = Repo.get!(IngestChunkJob, chunk_job.id)
    assert refreshed_chunk_job.status == "pending"
    assert refreshed_chunk_job.attempts == 1
    assert refreshed_chunk_job.error == "Rate limited (429), retrying"
  end

  test "does not reopen parent when job is already terminal" do
    Application.put_env(:zaq, :document_processor, SuccessProcessor)

    completed_at = DateTime.utc_now() |> DateTime.truncate(:second)

    job =
      create_job(%{
        status: "completed",
        completed_at: completed_at,
        total_chunks: 1,
        ingested_chunks: 1,
        chunks_count: 1
      })

    document = create_document()
    chunk_job = create_chunk_job(job, %{document_id: document.id})

    assert :ok =
             IngestChunkWorker.perform(%Oban.Job{
               args: %{"chunk_job_id" => chunk_job.id, "job_id" => job.id},
               attempt: 1,
               max_attempts: 5
             })

    refreshed_job = Repo.get!(IngestJob, job.id)
    refreshed_chunk_job = Repo.get!(IngestChunkJob, chunk_job.id)

    assert refreshed_job.status == "completed"
    assert DateTime.compare(refreshed_job.completed_at, completed_at) == :eq
    assert refreshed_chunk_job.status == "completed"
  end

  test "rebuilds source locators from the chunk payload" do
    defmodule LocatorCapturingProcessor do
      def store_chunk_with_metadata(chunk, _document_id, _chunk_index, _requested_at) do
        send(self(), {:captured_chunk, chunk})
        {:ok, %{id: 1}}
      end
    end

    Application.put_env(:zaq, :document_processor, LocatorCapturingProcessor)

    job = create_job()
    document = create_document()

    chunk_job =
      create_chunk_job(job, %{
        document_id: document.id,
        chunk_payload: %{
          "content" => "chunk content",
          "metadata" => %{},
          "start_page" => 4,
          "end_page" => 5,
          "start_line" => 96,
          "end_line" => 133
        }
      })

    assert :ok =
             IngestChunkWorker.perform(%Oban.Job{
               args: %{"chunk_job_id" => chunk_job.id, "job_id" => job.id},
               attempt: 1,
               max_attempts: 5
             })

    assert_received {:captured_chunk, chunk}
    assert chunk.start_page == 4
    assert chunk.end_page == 5
    assert chunk.start_line == 96
    assert chunk.end_line == 133
  end

  test "leaves locators nil for payloads enqueued before locators existed" do
    defmodule LegacyPayloadCapturingProcessor do
      def store_chunk_with_metadata(chunk, _document_id, _chunk_index, _requested_at) do
        send(self(), {:captured_chunk, chunk})
        {:ok, %{id: 1}}
      end
    end

    Application.put_env(:zaq, :document_processor, LegacyPayloadCapturingProcessor)

    job = create_job()
    document = create_document()
    chunk_job = create_chunk_job(job, %{document_id: document.id})

    assert :ok =
             IngestChunkWorker.perform(%Oban.Job{
               args: %{"chunk_job_id" => chunk_job.id, "job_id" => job.id},
               attempt: 1,
               max_attempts: 5
             })

    assert_received {:captured_chunk, chunk}
    assert chunk.start_page == nil
    assert chunk.end_page == nil
    assert chunk.start_line == nil
    assert chunk.end_line == nil
  end

  test "cancels when parent ingest job is missing" do
    assert {:cancel, :not_found} =
             IngestChunkWorker.perform(%Oban.Job{
               args: %{"chunk_job_id" => Ecto.UUID.generate(), "job_id" => Ecto.UUID.generate()},
               attempt: 1,
               max_attempts: 5
             })
  end

  test "cancels when chunk job is missing" do
    job = create_job()

    assert {:cancel, :not_found} =
             IngestChunkWorker.perform(%Oban.Job{
               args: %{"chunk_job_id" => Ecto.UUID.generate(), "job_id" => job.id},
               attempt: 1,
               max_attempts: 5
             })
  end

  test "cancels immediately when parent ingest job is failed or cancelled" do
    for status <- ["failed", "cancelled"] do
      job = create_job(%{status: status})

      assert {:cancel, :job_terminal} =
               IngestChunkWorker.perform(%Oban.Job{
                 args: %{"chunk_job_id" => Ecto.UUID.generate(), "job_id" => job.id},
                 attempt: 1,
                 max_attempts: 5
               })
    end
  end

  test "aborts parent job and cancels remaining chunks on fatal error" do
    defmodule DimensionMismatchProcessor do
      def store_chunk_with_metadata(_chunk, _document_id, _chunk_index, _requested_at) do
        {:error, :dimension_mismatch}
      end
    end

    Application.put_env(:zaq, :document_processor, DimensionMismatchProcessor)

    job = create_job(%{status: "processing"})
    document = create_document()
    chunk_job = create_chunk_job(job, %{document_id: document.id})

    pending_chunk =
      %IngestChunkJob{}
      |> IngestChunkJob.changeset(%{
        ingest_job_id: job.id,
        document_id: document.id,
        chunk_index: 2,
        chunk_payload: %{"content" => "another chunk", "metadata" => %{}},
        status: "pending"
      })
      |> Repo.insert!()

    assert {:cancel, :fatal_error} =
             IngestChunkWorker.perform(%Oban.Job{
               args: %{"chunk_job_id" => chunk_job.id, "job_id" => job.id},
               attempt: 1,
               max_attempts: 5
             })

    parent_job = Repo.get!(Zaq.Ingestion.IngestJob, job.id)
    assert parent_job.status == "failed"
    assert parent_job.error =~ "Embedding dimension mismatch"

    # abort_job marks all pending/processing chunks — including the one that triggered the error
    assert Repo.get!(Zaq.Ingestion.IngestChunkJob, chunk_job.id).status == "failed_final"
    assert Repo.get!(Zaq.Ingestion.IngestChunkJob, pending_chunk.id).status == "failed_final"
  end

  test "keeps chunk pending and returns error for non-rate-limit retries" do
    Application.put_env(:zaq, :document_processor, FailingProcessor)

    job = create_job()
    document = create_document()
    chunk_job = create_chunk_job(job, %{document_id: document.id})

    assert {:error, :boom} =
             IngestChunkWorker.perform(%Oban.Job{
               args: %{"chunk_job_id" => chunk_job.id, "job_id" => job.id},
               attempt: 1,
               max_attempts: 5
             })

    refreshed_chunk_job = Repo.get!(IngestChunkJob, chunk_job.id)
    refreshed_job = Repo.get!(IngestJob, job.id)

    assert refreshed_chunk_job.status == "pending"
    assert refreshed_chunk_job.attempts == 1
    assert refreshed_chunk_job.error == "boom"
    assert refreshed_job.status == "processing"
  end

  test "stores binary retry reason verbatim while keeping chunk pending" do
    Application.put_env(:zaq, :document_processor, BinaryFailingProcessor)

    job = create_job()
    document = create_document()
    chunk_job = create_chunk_job(job, %{document_id: document.id})

    assert {:error, "provider unavailable"} =
             IngestChunkWorker.perform(%Oban.Job{
               args: %{"chunk_job_id" => chunk_job.id, "job_id" => job.id},
               attempt: 1,
               max_attempts: 5
             })

    assert Repo.get!(IngestChunkJob, chunk_job.id).error == "provider unavailable"
  end

  test "stores inspected retry reason for structured errors" do
    Application.put_env(:zaq, :document_processor, MapFailingProcessor)

    job = create_job()
    document = create_document()
    chunk_job = create_chunk_job(job, %{document_id: document.id})

    assert {:error, %{reason: :invalid_payload}} =
             IngestChunkWorker.perform(%Oban.Job{
               args: %{"chunk_job_id" => chunk_job.id, "job_id" => job.id},
               attempt: 1,
               max_attempts: 5
             })

    assert Repo.get!(IngestChunkJob, chunk_job.id).error == "%{reason: :invalid_payload}"
  end

  test "aborts parent job with database connection error message" do
    Application.put_env(:zaq, :document_processor, DBConnectionFailingProcessor)

    job = create_job(%{status: "processing"})
    document = create_document()
    chunk_job = create_chunk_job(job, %{document_id: document.id})

    assert {:cancel, :fatal_error} =
             IngestChunkWorker.perform(%Oban.Job{
               args: %{"chunk_job_id" => chunk_job.id, "job_id" => job.id},
               attempt: 1,
               max_attempts: 5
             })

    assert Repo.get!(IngestJob, job.id).error ==
             "Database connection error. Please try again later."
  end

  test "aborts parent job with postgres error message" do
    Application.put_env(:zaq, :document_processor, PostgrexFailingProcessor)

    job = create_job(%{status: "processing"})
    document = create_document()
    chunk_job = create_chunk_job(job, %{document_id: document.id})

    assert {:cancel, :fatal_error} =
             IngestChunkWorker.perform(%Oban.Job{
               args: %{"chunk_job_id" => chunk_job.id, "job_id" => job.id},
               attempt: 1,
               max_attempts: 5
             })

    assert Repo.get!(IngestJob, job.id).error == "Database error. Please try again later."
  end

  test "marks chunk failed_final and finalizes job with errors on last attempt" do
    Application.put_env(:zaq, :document_processor, FailingProcessor)

    job = create_job(%{status: "processing"})
    document = create_document()
    chunk_job = create_chunk_job(job, %{document_id: document.id, chunk_index: 1})

    assert :ok =
             IngestChunkWorker.perform(%Oban.Job{
               args: %{"chunk_job_id" => chunk_job.id, "job_id" => job.id},
               attempt: 5,
               max_attempts: 5
             })

    refreshed_chunk_job = Repo.get!(IngestChunkJob, chunk_job.id)
    refreshed_job = Repo.get!(IngestJob, job.id)

    assert refreshed_chunk_job.status == "failed_final"
    assert refreshed_chunk_job.attempts == 5
    assert refreshed_chunk_job.error == "boom"

    assert refreshed_job.status == "completed_with_errors"
    assert refreshed_job.total_chunks == 1
    assert refreshed_job.ingested_chunks == 0
    assert refreshed_job.failed_chunks == 1
    assert refreshed_job.failed_chunk_indices == [1]
    assert refreshed_job.error =~ "1 chunks failed after retries"
    assert refreshed_job.completed_at != nil
  end

  test "keeps parent job in processing state when not all chunk jobs are terminal" do
    Application.put_env(:zaq, :document_processor, SuccessProcessor)

    job = create_job(%{status: "processing"})
    document = create_document()

    first_chunk =
      create_chunk_job(job, %{document_id: document.id, chunk_index: 1, status: "pending"})

    _second_chunk =
      create_chunk_job(job, %{document_id: document.id, chunk_index: 2, status: "pending"})

    assert :ok =
             IngestChunkWorker.perform(%Oban.Job{
               args: %{"chunk_job_id" => first_chunk.id, "job_id" => job.id},
               attempt: 1,
               max_attempts: 5
             })

    refreshed_job = Repo.get!(IngestJob, job.id)
    refreshed_first_chunk = Repo.get!(IngestChunkJob, first_chunk.id)

    assert refreshed_job.status == "processing"
    assert refreshed_job.total_chunks == 2
    assert refreshed_job.ingested_chunks == 1
    assert refreshed_job.chunks_count == 1
    assert refreshed_job.failed_chunks == 0
    assert refreshed_first_chunk.status == "completed"
  end

  test "marks parent job completed when all chunk jobs complete successfully" do
    Application.put_env(:zaq, :document_processor, SuccessProcessor)

    job = create_job(%{status: "processing"})
    document = create_document()
    chunk_job = create_chunk_job(job, %{document_id: document.id, chunk_index: 1})

    assert :ok =
             IngestChunkWorker.perform(%Oban.Job{
               args: %{"chunk_job_id" => chunk_job.id, "job_id" => job.id},
               attempt: 1,
               max_attempts: 5
             })

    refreshed_job = Repo.get!(IngestJob, job.id)

    assert refreshed_job.status == "completed"
    assert refreshed_job.total_chunks == 1
    assert refreshed_job.ingested_chunks == 1
    assert refreshed_job.chunks_count == 1
    assert refreshed_job.failed_chunks == 0
    assert refreshed_job.completed_at != nil
  end

  test "second parent job re-check skips processing when job was cancelled after chunk was fetched" do
    # The second Repo.get re-check in the `with` chain catches the window where a job
    # transitions to cancelled/failed AFTER the chunk is fetched but before processing begins.
    # We approximate this by creating a job already in "cancelled" state so the second check
    # (the only check a "between fetch" race relies on) returns a terminal status.
    Application.put_env(:zaq, :document_processor, SuccessProcessor)

    job = create_job(%{status: "cancelled"})
    document = create_document()
    chunk_job = create_chunk_job(job, %{document_id: document.id})

    assert {:cancel, :job_terminal} =
             IngestChunkWorker.perform(%Oban.Job{
               args: %{"chunk_job_id" => chunk_job.id, "job_id" => job.id},
               attempt: 1,
               max_attempts: 5
             })

    assert Repo.get!(IngestChunkJob, chunk_job.id).status == "pending"
  end

  test "abort_job is idempotent when two chunks fail with fatal error simultaneously" do
    defmodule FatalProcessor do
      def store_chunk_with_metadata(_chunk, _document_id, _chunk_index, _requested_at) do
        {:error, :dimension_mismatch}
      end
    end

    Application.put_env(:zaq, :document_processor, FatalProcessor)

    job = create_job(%{status: "processing"})
    document = create_document()
    chunk1 = create_chunk_job(job, %{document_id: document.id, chunk_index: 1})
    chunk2 = create_chunk_job(job, %{document_id: document.id, chunk_index: 2})

    # First chunk triggers abort — job becomes failed, all chunks become failed_final
    assert {:cancel, :fatal_error} =
             IngestChunkWorker.perform(%Oban.Job{
               args: %{"chunk_job_id" => chunk1.id, "job_id" => job.id},
               attempt: 1,
               max_attempts: 5
             })

    # Second chunk finds parent already in aborted state — short-circuits without error
    assert {:cancel, :job_terminal} =
             IngestChunkWorker.perform(%Oban.Job{
               args: %{"chunk_job_id" => chunk2.id, "job_id" => job.id},
               attempt: 1,
               max_attempts: 5
             })

    parent_job = Repo.get!(IngestJob, job.id)
    assert parent_job.status == "failed"
    assert parent_job.error =~ "Embedding dimension mismatch"
  end

  test "marks parent job completed_with_errors when all chunks are terminal but some failed" do
    Application.put_env(:zaq, :document_processor, SuccessProcessor)

    job = create_job(%{status: "processing"})
    document = create_document()

    pending_chunk =
      create_chunk_job(job, %{document_id: document.id, chunk_index: 1, status: "pending"})

    _failed_chunk =
      create_chunk_job(job, %{
        document_id: document.id,
        chunk_index: 2,
        status: "failed_final",
        attempts: 5,
        error: "previous failure"
      })

    assert :ok =
             IngestChunkWorker.perform(%Oban.Job{
               args: %{"chunk_job_id" => pending_chunk.id, "job_id" => job.id},
               attempt: 1,
               max_attempts: 5
             })

    refreshed_job = Repo.get!(IngestJob, job.id)

    assert refreshed_job.status == "completed_with_errors"
    assert refreshed_job.total_chunks == 2
    assert refreshed_job.ingested_chunks == 1
    assert refreshed_job.chunks_count == 1
    assert refreshed_job.failed_chunks == 1
    assert refreshed_job.failed_chunk_indices == [2]
    assert refreshed_job.error =~ "1 chunks failed after retries"
    assert refreshed_job.completed_at != nil
  end
end
