defmodule Zaq.Ingestion.IngestWorker do
  @moduledoc """
  Acquires and prepares a Channels document, then publishes its chunk jobs.
  """

  use Oban.Worker,
    queue: :ingestion,
    max_attempts: 3,
    unique: [period: :infinity, fields: [:worker, :args], keys: [:job_id], states: :all]

  import Ecto.Query

  alias Zaq.Engine.Telemetry

  alias Zaq.Ingestion.{
    ChunkPreparation,
    ChunkRefresh,
    DocumentConversion,
    IndexRequest,
    IngestChunkJob,
    IngestChunkWorker,
    IngestJob,
    JobLifecycle,
    JobReconciliation
  }

  alias Zaq.Oban.JobTracking
  alias Zaq.Repo

  @queue_version JobLifecycle.queue_version()

  @doc "Arguments for the current queue contract."
  def args(job_id), do: %{"job_id" => job_id, "version" => @queue_version}

  @impl Oban.Worker
  def perform(
        %Oban.Job{args: %{"job_id" => job_id, "version" => @queue_version}, id: oban_id} =
          oban_job
      ) do
    case Repo.get(IngestJob, job_id) do
      %IngestJob{root_job_id: ^oban_id} = job -> process(job, oban_job)
      _ -> {:cancel, :job_not_found}
    end
  end

  def perform(%Oban.Job{args: %{"job_id" => id}}), do: JobLifecycle.reject_obsolete_job(id)
  def perform(%Oban.Job{}), do: {:cancel, :unsupported_job_version}

  defp process(job, %Oban.Job{attempt: attempt, max_attempts: max}) do
    dimensions = %{mode: job.mode, volume: job.volume_name || "default"}

    case start_preparation(job) do
      {:ok, %IngestJob{} = processing} ->
        case prepare(processing, dimensions) do
          :ok -> :ok
          {:error, reason} -> handle_error(processing, reason, attempt, max, dimensions)
        end

      {:ok, :sealed} ->
        :ok

      {:error, reason} ->
        handle_error(job, reason, attempt, max, dimensions)
    end
  end

  defp start_preparation(job) do
    Repo.transaction(fn ->
      locked_job = JobReconciliation.lock_run(job.id)

      cond do
        JobTracking.sealed?(locked_job.root_job_id) -> :sealed
        locked_job.status == "pending" -> JobLifecycle.mark_processing!(locked_job)
        locked_job.status == "processing" -> locked_job
        true -> Repo.rollback(:job_terminal)
      end
    end)
  end

  defp prepare(job, dimensions) do
    with {:ok, context} <- IndexRequest.worker_context(job),
         input = IndexRequest.read_input(job.root_job_id),
         {:ok, record, context} <- worker_record(job, input, context),
         mode = input["image_handling"],
         context = conversion_context(job, context, mode),
         {:ok, %{content: markdown}} <-
           DocumentConversion.convert(%{record: record, image_handling: mode}, context),
         {:ok, %{chunks: [_ | _] = chunks}} <-
           ChunkPreparation.prepare(%{content: markdown}, context) do
      staged = %{"record" => IndexRequest.input_metadata(record), "markdown" => markdown}
      persist_preparation(job, chunks, staged, dimensions)
    else
      {:ok, %{chunks: []}} -> {:error, :no_searchable_content}
      {:error, _reason} = error -> error
    end
  end

  defp worker_record(job, %{"content" => nil}, context) do
    with {:ok, fresh, context} <- IndexRequest.fetch_lazy(job.file_path, context),
         {:ok, _id} <- ChunkRefresh.reserve(job.id, fresh, context),
         {:ok, record} <- IndexRequest.download(fresh, context) do
      {:ok, record, context}
    end
  end

  defp worker_record(job, input, context) do
    with {:ok, record} <- IndexRequest.record(input),
         {:ok, record, context} <-
           IndexRequest.authorize_materialized(record, job.file_path, context),
         {:ok, _id} <- ChunkRefresh.reserve(job.id, record, context) do
      {:ok, record, context}
    end
  end

  defp conversion_context(job, context, mode) do
    Map.merge(context, %{
      on_progress: progress_reporter(job),
      require_image_descriptions: mode == "describe"
    })
  end

  defp persist_preparation(job, chunks, staged, dimensions) do
    Repo.transaction(fn ->
      locked_job = JobReconciliation.lock_run(job.id)

      if JobTracking.sealed?(locked_job.root_job_id) do
        :ok
      else
        publish_preparation(locked_job, chunks, staged, dimensions)
      end
    end)
    |> case do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp publish_preparation(job, chunks, staged, dimensions) do
    with "processing" <- job.status,
         :ok <- IndexRequest.replace_input(job.root_job_id, staged),
         :ok <- schedule_chunk_jobs(job, chunks, staged, dimensions) do
      :ok
    else
      {:error, reason} -> Repo.rollback(reason)
      _ -> Repo.rollback(:job_terminal)
    end
  end

  defp schedule_chunk_jobs(job, chunks, staged, dimensions) do
    indexed = Enum.map(chunks, &{&1, &1.chunk_index})
    IngestChunkJob.upsert_many(job.id, nil, indexed)

    JobLifecycle.transition!(job, %{
      source_record: staged["record"],
      total_chunks: length(indexed),
      ingested_chunks: 0,
      failed_chunks: 0,
      failed_chunk_indices: [],
      error: nil
    })

    children =
      from(chunk in IngestChunkJob,
        where: chunk.ingest_job_id == ^job.id,
        order_by: chunk.chunk_index
      )
      |> Repo.all()
      |> Enum.map(fn chunk ->
        {"index_chunk", IngestChunkWorker.new(IngestChunkWorker.args(chunk)),
         &IngestChunkJob.link_worker(chunk, &1)}
      end)

    with :ok <- JobTracking.expand(job.root_job_id, children) do
      Telemetry.record("ingestion.chunk.scheduled.count", length(children), dimensions)
      :ok
    end
  end

  defp handle_error(_job, :job_terminal, _attempt, _max, _dimensions),
    do: {:cancel, :job_terminal}

  defp handle_error(job, reason, attempt, max, dimensions) do
    error_msg = format_error(reason)
    structural? = structural_error?(reason)
    {attrs, metric, result} = preparation_failure(reason, error_msg, attempt, max, structural?)

    case Repo.transact(fn -> save_preparation_failure(job.id, attrs) end) do
      {:ok, :ignored} ->
        {:cancel, :job_terminal}

      {:ok, updated} ->
        JobLifecycle.notify(updated)
        Telemetry.record(metric, 1, dimensions)
        result

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp preparation_failure(reason, message, attempt, max, structural?)
       when attempt >= max or structural? do
    label =
      if structural?,
        do: "Structural error (not retriable): #{message}",
        else: "Failed after #{max} attempts: #{message}"

    {%{status: "failed", error: label, completed_at: DateTime.utc_now()},
     "ingestion.document.failed.final.count", {:cancel, reason}}
  end

  defp preparation_failure(reason, message, attempt, _max, _structural?) do
    {%{status: "pending", error: "Attempt #{attempt} failed: #{message}"},
     "ingestion.retry.count", {:error, reason}}
  end

  defp save_preparation_failure(id, attrs) do
    case JobReconciliation.lock_run(id) do
      %IngestJob{status: status} = job when status in ["pending", "processing"] ->
        JobLifecycle.save(job, attrs)

      _ ->
        {:ok, :ignored}
    end
  end

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}), do: attempt * 5

  defp progress_reporter(job) do
    fn payload -> JobLifecycle.report_preparation_progress(job.id, payload) end
  end

  defp structural_error?(reason) do
    reason in [
      :stale_refresh,
      :source_identity_changed,
      :watch_no_longer_active,
      :dimension_mismatch,
      :no_searchable_content,
      :unauthorized
    ]
  end

  defp format_error(:no_searchable_content) do
    "No searchable text was extracted. For scanned PDFs, check the image-to-text provider credentials and retry ingestion."
  end

  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_error(_reason), do: "Document preparation failed"
end
