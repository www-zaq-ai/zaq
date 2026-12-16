defmodule Zaq.Ingestion.IngestChunkWorker do
  @moduledoc """
  Embeds and stores one prepared chunk. Oban owns execution state and retries;
  Ingestion persists the indexing outcome and fences writes by refresh attempt.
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
    ChunkLanguages,
    ChunkRefresh,
    DocumentChunker,
    IndexRequest,
    IngestChunkJob,
    IngestJob,
    JobLifecycle,
    JobReconciliation,
    ProcessingActions
  }

  alias Zaq.Oban.JobTracking
  alias Zaq.Repo

  @queue_version JobLifecycle.queue_version()
  @active_statuses ["pending", "processing"]

  @doc "Arguments for the current queue contract."
  def args(%IngestChunkJob{} = chunk) do
    %{"job_id" => chunk.ingest_job_id, "chunk_job_id" => chunk.id, "version" => @queue_version}
  end

  @impl Oban.Worker
  def perform(%Oban.Job{
        id: worker_id,
        args: %{"chunk_job_id" => chunk_job_id, "job_id" => job_id, "version" => @queue_version}
      })
      when is_integer(worker_id) do
    with %IngestJob{status: status} = job when status in @active_statuses <-
           Repo.get(IngestJob, job_id),
         %IngestChunkJob{ingest_job_id: ^job_id, oban_job_id: ^worker_id} = chunk <-
           Repo.get(IngestChunkJob, chunk_job_id) do
      job
      |> process_chunk(chunk)
      |> handle_result(job, chunk)
    else
      %IngestJob{} -> {:cancel, :job_terminal}
      _ -> {:cancel, :not_found}
    end
  end

  def perform(%Oban.Job{args: %{"job_id" => id}}), do: JobLifecycle.reject_obsolete_job(id)
  def perform(%Oban.Job{}), do: {:cancel, :unsupported_job_version}

  defp process_chunk(job, chunk) do
    with {:ok, context} <- IndexRequest.worker_context(job) do
      process_input(job, chunk, context, IndexRequest.read_input(job.root_job_id))
    end
  end

  defp process_input(job, chunk, context, %{"record" => record, "markdown" => markdown}) do
    with {:ok, _attempt} <- ChunkRefresh.reserve(job.id, record, context) do
      store_chunk(job, chunk, context, %{
        record: record,
        markdown: markdown,
        reservation_id: job.id
      })
    end
  end

  defp process_input(job, chunk, context, nil) do
    with {:ok, document} <- ChunkRefresh.resume(job.id, context, job.id) do
      if Chunk.index_exists?(document.id, chunk.chunk_index) do
        :ok
      else
        store_chunk(job, chunk, context, %{})
      end
    end
  end

  defp process_input(_job, _chunk, _context, _input), do: {:error, :invalid_index_document_input}

  defp store_chunk(job, chunk, context, setup) do
    with {:ok, item} <- ProcessingActions.embed(prepared_chunk(chunk)),
         {:ok, :stored} <-
           Repo.transact(fn -> persist_chunk(job, chunk, item, context, setup) end) do
      ChunkLanguages.invalidate()
      :ok
    end
  end

  defp persist_chunk(job, chunk, item, context, setup) do
    context = Map.put(context, :defer_index_cache_invalidation, true)

    with %IngestJob{status: status} = current when status in @active_statuses <-
           JobReconciliation.lock_run(job.id),
         refresh_setup = if(is_nil(current.document_id), do: setup, else: %{}),
         {:ok, id} <- ProcessingActions.store(job.id, item, context, refresh_setup) do
      record_indexed_document(current, id)
      chunk |> Ecto.Changeset.change(indexed_at: DateTime.utc_now(), error: nil) |> Repo.update!()
      {:ok, :stored}
    else
      {:error, _reason} = error -> error
      _ -> {:error, :job_terminal}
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

  defp record_indexed_document(%IngestJob{document_id: nil} = job, document_id) do
    job |> Ecto.Changeset.change(document_id: document_id) |> Repo.update!()

    from(chunk in IngestChunkJob, where: chunk.ingest_job_id == ^job.id)
    |> Repo.update_all(set: [document_id: document_id])

    IndexRequest.release_input(job.root_job_id)
    JobTracking.put_result(job.root_job_id, %{"document_id" => document_id})
  end

  defp record_indexed_document(_job, _document_id), do: :ok

  defp handle_result(:ok, _job, _chunk), do: :ok
  defp handle_result({:error, :job_terminal}, _job, _chunk), do: {:cancel, :job_terminal}

  defp handle_result({:error, {:rate_limited, delay, _details}}, job, _chunk) do
    Telemetry.record("ingestion.chunk.retry.count", 1, %{
      mode: job.mode,
      volume: job.volume_name || "default"
    })

    {:snooze, delay}
  end

  defp handle_result({:error, :stale_refresh}, job, _chunk) do
    Ingestion.abort_job(job, "Superseded by a newer document refresh.")
    {:cancel, :stale_refresh}
  end

  defp handle_result({:error, reason}, job, _chunk)
       when reason in [:dimension_mismatch, :unauthorized, :watch_no_longer_active] do
    Ingestion.abort_job(job, format_reason(reason))
    {:cancel, :fatal_error}
  end

  defp handle_result({:error, reason}, _job, chunk) do
    save_error(chunk, format_reason(reason))
    {:error, reason}
  end

  defp save_error(chunk, error) do
    chunk |> Ecto.Changeset.change(error: error) |> Repo.update!()
  end

  defp format_reason(:dimension_mismatch),
    do: "Embedding dimension mismatch — the AI model configuration may have changed."

  defp format_reason(reason) when is_binary(reason), do: reason
  defp format_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_reason(_reason), do: "Chunk indexing failed"
end
