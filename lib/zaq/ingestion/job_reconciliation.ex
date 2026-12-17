defmodule Zaq.Ingestion.JobReconciliation do
  @moduledoc """
  Projects committed Oban execution state into durable ingestion summaries.
  Manual cancellation and retry serialize with reconciliation on the ingest run.
  """

  import Ecto.Query

  alias Zaq.Engine.Telemetry
  alias Zaq.Ingestion.{IngestChunkJob, IngestChunkWorker, IngestJob, JobLifecycle}
  alias Zaq.Oban.JobTracking
  alias Zaq.Repo

  @terminal ~w(completed cancelled discarded)

  @doc "Updates the file summary after Oban acknowledges a worker result."
  def reconcile(id) do
    Repo.transaction(fn ->
      with %IngestJob{root_job_id: root_id} = job when is_integer(root_id) <- lock_run(id),
           %Oban.Job{} = root <-
             Repo.one(from worker in Oban.Job, where: worker.id == ^root_id, lock: "FOR UPDATE") do
        refresh_summary(job, root)
      else
        _ -> :unchanged
      end
    end)
    |> notify_committed()
  end

  @doc "Locks the run for reconciliation, retry or cancellation."
  def lock_run(id) do
    Repo.one(from j in IngestJob, where: j.id == ^id, lock: "FOR UPDATE")
  end

  @doc "Selects the persisted chunk workers belonging to this file job."
  def chunk_workers(root_id) do
    from j in Oban.Job,
      where: j.worker == ^Oban.Worker.to_string(IngestChunkWorker),
      where: fragment("?->>'tracking_version' = '1'", j.meta),
      where: fragment("?->>'parent_job_id' = ?", j.meta, ^Integer.to_string(root_id))
  end

  defp refresh_summary(job, root) do
    snapshot = chunk_snapshot(root.id)
    finished? = root.state in @terminal and snapshot.active == 0
    attrs = summary_attrs(job, root, snapshot, finished?)
    changeset = IngestJob.changeset(job, attrs)

    updated =
      if changeset.changes == %{} do
        :unchanged
      else
        case JobLifecycle.save(job, attrs) do
          {:ok, updated} -> {job.status, updated}
          {:error, reason} -> Repo.rollback(reason)
        end
      end

    if finished? and root.meta["retention_hold"] == true do
      JobTracking.set_retention_hold(root.id, false)
    end

    updated
  end

  defp chunk_snapshot(root_id) do
    chunk_workers(root_id)
    |> join(:left, [worker], chunk in IngestChunkJob, on: worker.id == chunk.oban_job_id)
    |> select([worker, chunk], %{
      active: filter(count(worker.id), worker.state not in @terminal),
      indexed:
        filter(count(worker.id), not is_nil(chunk.indexed_at) or worker.state == "completed"),
      failed:
        filter(
          count(worker.id),
          worker.state in ["cancelled", "discarded"] and is_nil(chunk.indexed_at)
        ),
      failed_indices:
        fragment(
          "COALESCE(array_agg(? ORDER BY ?) FILTER (WHERE ? IN ('cancelled', 'discarded') AND ? IS NULL AND ? IS NOT NULL), '{}')",
          chunk.chunk_index,
          chunk.chunk_index,
          worker.state,
          chunk.indexed_at,
          chunk.chunk_index
        )
    })
    |> Repo.one!()
  end

  defp summary_attrs(job, root, snapshot, finished?) do
    counters = %{
      ingested_chunks: snapshot.indexed,
      failed_chunks: snapshot.failed,
      failed_chunk_indices: snapshot.failed_indices
    }

    case {job.status, root.state, finished?, snapshot.failed} do
      {"failed", _, true, _} ->
        Map.put(counters, :completed_at, completed_at(job))

      {"failed", _, false, _} ->
        %{}

      {_, state, true, _} when state in ["cancelled", "discarded"] ->
        Map.merge(counters, %{
          status: "failed",
          error: job.error || "Preparation stopped before indexing completed",
          completed_at: completed_at(job)
        })

      {_, "completed", true, 0} ->
        Map.merge(counters, %{status: "completed", error: nil, completed_at: completed_at(job)})

      {_, "completed", true, failed} ->
        Map.merge(counters, %{
          status: "completed_with_errors",
          error: "#{failed} chunks failed after retries",
          completed_at: completed_at(job)
        })

      _ ->
        counters
    end
  end

  defp completed_at(job), do: job.completed_at || DateTime.utc_now()

  defp notify_committed({:ok, {previous_status, %IngestJob{} = job}}) do
    if job.status != previous_status, do: record_completion(job)
    JobLifecycle.notify(job)
    :ok
  end

  defp notify_committed({:ok, :unchanged}), do: :ok
  defp notify_committed({:error, _reason} = error), do: error

  defp record_completion(%IngestJob{status: "completed"} = job) do
    dimensions = %{mode: job.mode, volume: job.volume_name || "default"}
    Telemetry.record("ingestion.completed.count", 1, dimensions)
    Telemetry.record("ingestion.chunks.created", job.ingested_chunks, dimensions)
  end

  defp record_completion(%IngestJob{status: "completed_with_errors"} = job) do
    Telemetry.record("ingestion.document.failed.final.count", 1, %{
      mode: job.mode,
      volume: job.volume_name || "default"
    })
  end

  defp record_completion(_job), do: :ok
end
