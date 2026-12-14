defmodule Zaq.Ingestion.IngestChunkWorker do
  @moduledoc """
  Oban worker that processes a single persisted chunk ingestion job.

  This worker is the chunk-level execution unit for the async ingestion pipeline:

  - reads one `IngestChunkJob` payload,
  - generates embeddings and stores them through the shared ingestion Actions,
  - updates chunk-job status/retry state,
  - recomputes and updates parent `IngestJob` progress counters.

  Retries are handled by Oban. For rate-limit (`429`) errors, the worker returns
  `{:snooze, delay_seconds}` so retry delay follows provider headers when available.
  """

  use Oban.Worker,
    queue: :ingestion_chunks,
    max_attempts: 5,
    unique: [
      period: :infinity,
      fields: [:worker, :args],
      keys: [:job_id, :chunk_job_id],
      states: :all
    ]

  import Ecto.Query

  alias Zaq.Engine.Telemetry
  alias Zaq.Ingestion

  alias Zaq.Ingestion.{
    Chunk,
    ChunkRefresh,
    DocumentChunker,
    IndexRequest,
    IngestChunkJob,
    IngestJob,
    JobLifecycle,
    ProcessingActions
  }

  alias Zaq.Oban.JobTracking
  alias Zaq.Repo

  @queue_version JobLifecycle.queue_version()

  @terminal_job_statuses ["completed", "completed_with_errors", "failed", "cancelled"]
  @aborted_job_statuses ["failed", "cancelled"]

  defguardp is_fatal_error(reason)
            when reason in [:dimension_mismatch, :unauthorized, :watch_no_longer_active] or
                   is_struct(reason, DBConnection.ConnectionError) or
                   is_struct(reason, Postgrex.Error)

  @doc "Arguments for the current queue contract."
  def args(%IngestChunkJob{} = chunk) do
    %{"job_id" => chunk.ingest_job_id, "chunk_job_id" => chunk.id, "version" => @queue_version}
  end

  @impl Oban.Worker
  def perform(%Oban.Job{
        args: %{"chunk_job_id" => chunk_job_id, "job_id" => job_id, "version" => @queue_version},
        attempt: attempt,
        max_attempts: max_attempts
      }) do
    with %IngestJob{status: status}
         when status not in @aborted_job_statuses <- Repo.get(IngestJob, job_id),
         %IngestChunkJob{ingest_job_id: ^job_id} = chunk_job <-
           Repo.get(IngestChunkJob, chunk_job_id),
         %IngestJob{status: status} = ingest_job
         when status not in @aborted_job_statuses <- Repo.get(IngestJob, job_id) do
      if chunk_job.status == "completed" do
        maybe_finalize_job(ingest_job)
      else
        chunk_job = transition_chunk!(chunk_job, %{status: "processing", attempts: attempt})

        process_result(
          process_chunk(ingest_job, chunk_job),
          ingest_job,
          chunk_job,
          attempt,
          max_attempts
        )
      end
    else
      %IngestJob{} -> {:cancel, :job_terminal}
      _ -> {:cancel, :not_found}
    end
  end

  def perform(%Oban.Job{args: %{"job_id" => id}}) do
    JobLifecycle.reject_obsolete_job(id)
  end

  def perform(%Oban.Job{}), do: {:cancel, :unsupported_job_version}

  defp process_result({:ok, document_id}, ingest_job, chunk_job, _attempt, _max_attempts) do
    record_indexed_document(ingest_job, chunk_job, document_id)
    finalize_chunk_success(ingest_job, chunk_job)
  end

  defp process_result(:ok, ingest_job, chunk_job, _attempt, _max_attempts) do
    finalize_chunk_success(ingest_job, chunk_job)
  end

  defp process_result(result, ingest_job, chunk_job, attempt, max_attempts) do
    case result do
      {:error, :stale_refresh} ->
        Ingestion.abort_job(ingest_job, "Superseded by a newer document refresh.")
        {:cancel, :stale_refresh}

      {:error, {:rate_limited, delay_seconds, _details}} ->
        transition_chunk!(chunk_job, %{status: "pending", error: "Rate limited (429), retrying"})

        Telemetry.record("ingestion.chunk.retry.count", 1, %{
          mode: ingest_job.mode,
          volume: ingest_job.volume_name || "default"
        })

        {:snooze, delay_seconds}

      {:error, reason} when attempt >= max_attempts ->
        finalize_chunk_final_failure(ingest_job, chunk_job, reason)
        {:error, reason}

      {:error, reason} when is_fatal_error(reason) ->
        Ingestion.abort_job(ingest_job, format_reason(reason))
        {:cancel, :fatal_error}

      {:error, reason} ->
        transition_chunk!(chunk_job, %{status: "pending", error: format_reason(reason)})

        Telemetry.record("ingestion.chunk.retry.count", 1, %{
          mode: ingest_job.mode,
          volume: ingest_job.volume_name || "default"
        })

        {:error, reason}
    end
  end

  defp process_chunk(job, chunk_job) do
    with {:ok, context} <- IndexRequest.worker_context(job) do
      context = Map.put(context, :ingestion_input, true)
      store_chunk(job, chunk_job, context, IndexRequest.read_input(job.root_job_id))
    end
  end

  defp store_chunk(job, chunk_job, context, %{"record" => record, "markdown" => markdown}) do
    with {:ok, _attempt} <- ChunkRefresh.reserve(job.id, record, context) do
      ProcessingActions.store(job.id, prepared_chunk(chunk_job), context, %{
        record: record,
        markdown: markdown,
        reservation_id: job.id
      })
    end
  end

  defp store_chunk(job, chunk_job, context, nil), do: resume_chunk(job.id, chunk_job, context)

  defp store_chunk(_job, _chunk_job, _context, _input),
    do: {:error, :invalid_index_document_input}

  defp resume_chunk(attempt_id, chunk_job, context) do
    with {:ok, document} <- ChunkRefresh.resume(attempt_id, context, attempt_id) do
      if Repo.get_by(Chunk, document_id: document.id, chunk_index: chunk_job.chunk_index) do
        {:ok, document.id}
      else
        ProcessingActions.store(attempt_id, prepared_chunk(chunk_job), context)
      end
    end
  end

  defp prepared_chunk(%IngestChunkJob{chunk_payload: payload, chunk_index: index}) do
    content = payload["content"]
    section_path = payload["section_path"] || []

    %{
      chunk_index: index,
      content: content,
      section_path: section_path,
      metadata: payload["metadata"],
      embedding_input: DocumentChunker.Chunk.embedding_input(content, section_path)
    }
  end

  defp record_indexed_document(job, chunk_job, document_id) do
    Repo.transaction(fn ->
      locked_job = Repo.one!(from j in IngestJob, where: j.id == ^job.id, lock: "FOR UPDATE")

      if is_nil(locked_job.document_id) do
        locked_job
        |> Ecto.Changeset.change(document_id: document_id)
        |> Repo.update!()

        IndexRequest.release_input(job.root_job_id)
        JobTracking.put_result(job.root_job_id, %{"document_id" => document_id})
      end

      transition_chunk!(chunk_job, %{document_id: document_id})
    end)
  end

  defp finalize_chunk_success(ingest_job, chunk_job) do
    transition_chunk!(chunk_job, %{status: "completed", error: nil})
    maybe_finalize_job(ingest_job)
  end

  defp finalize_chunk_final_failure(ingest_job, chunk_job, reason) do
    transition_chunk!(chunk_job, %{status: "failed_final", error: format_reason(reason)})

    Telemetry.record("ingestion.chunk.failed.final.count", 1, %{
      mode: ingest_job.mode,
      volume: ingest_job.volume_name || "default"
    })

    maybe_finalize_job(ingest_job)
  end

  defp maybe_finalize_job(ingest_job) do
    result =
      Repo.transaction(fn ->
        locked_job =
          IngestJob
          |> where([j], j.id == ^ingest_job.id)
          |> lock("FOR UPDATE")
          |> Repo.one!()

        if locked_job.status in @terminal_job_statuses do
          :ok
        else
          snapshot = IngestChunkJob.finalization_snapshot(locked_job.id)

          attrs = %{
            total_chunks: snapshot.total,
            ingested_chunks: snapshot.completed,
            chunks_count: snapshot.completed,
            failed_chunks: snapshot.failed_final,
            failed_chunk_indices: snapshot.failed_chunk_indices
          }

          locked_job
          |> finalization_decision(snapshot)
          |> apply_finalization(locked_job, snapshot, attrs)
        end
      end)

    case result do
      {:ok, %IngestJob{} = updated_job} -> JobLifecycle.notify(updated_job)
      _ -> :ok
    end

    :ok
  end

  defp finalization_decision(_job, snapshot) do
    cond do
      snapshot.total == 0 -> :processing
      snapshot.terminal < snapshot.total -> :processing
      snapshot.failed_final == 0 -> :completed
      true -> :completed_with_errors
    end
  end

  defp apply_finalization(:processing, job, _snapshot, attrs) do
    JobLifecycle.transition!(job, Map.merge(attrs, %{status: "processing"}))
  end

  defp apply_finalization(:completed, job, snapshot, attrs) do
    Telemetry.record("ingestion.completed.count", 1, %{
      mode: job.mode,
      volume: job.volume_name || "default"
    })

    Telemetry.record("ingestion.chunks.created", snapshot.completed, %{
      mode: job.mode,
      volume: job.volume_name || "default"
    })

    JobLifecycle.mark_completed!(job, attrs)
  end

  defp apply_finalization(:completed_with_errors, job, snapshot, attrs) do
    Telemetry.record("ingestion.document.failed.final.count", 1, %{
      mode: job.mode,
      volume: job.volume_name || "default"
    })

    JobLifecycle.transition!(
      job,
      Map.merge(attrs, %{
        status: "completed_with_errors",
        completed_at: DateTime.utc_now(),
        error: "#{snapshot.failed_final} chunks failed after retries"
      })
    )
  end

  defp format_reason(:dimension_mismatch),
    do: "Embedding dimension mismatch — the AI model configuration may have changed."

  defp format_reason(%DBConnection.ConnectionError{}),
    do: "Database connection error. Please try again later."

  defp format_reason(%Postgrex.Error{}),
    do: "Database error. Please try again later."

  defp format_reason(reason) when is_binary(reason), do: reason
  defp format_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_reason(reason), do: inspect(reason)

  defp transition_chunk!(chunk_job, attrs) do
    chunk_job
    |> IngestChunkJob.changeset(attrs)
    |> Repo.update!()
  end
end
