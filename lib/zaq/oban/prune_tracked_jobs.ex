defmodule Zaq.Oban.PruneTrackedJobs do
  @moduledoc "Keeps tracked job results and uniqueness records for thirty days after tree completion."

  use Oban.Worker, queue: :default, max_attempts: 3

  import Ecto.Query

  alias Zaq.Ingestion.ReconcileJobsWorker
  alias Zaq.Oban.JobTracking
  alias Zaq.Repo

  @maintenance_batch_size 1000

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"cutoff" => cutoff, "after_id" => after_id}}) do
    with {:ok, cutoff, _offset} <- DateTime.from_iso8601(cutoff), do: prune(cutoff, after_id)
  end

  def perform(%Oban.Job{args: %{"cutoff" => cutoff, "maintenance" => true}}) do
    with {:ok, cutoff, _offset} <- DateTime.from_iso8601(cutoff), do: prune_maintenance(cutoff)
  end

  def perform(%Oban.Job{}), do: prune(DateTime.add(DateTime.utc_now(), -30, :day), 0)

  defp prune(cutoff, after_id) do
    case JobTracking.prune(cutoff, after_id) do
      {:ok, nil} ->
        prune_maintenance(cutoff)

      {:ok, next_id} ->
        continue(cutoff, %{"after_id" => next_id})

      {:error, _reason} = error ->
        error
    end
  end

  defp prune_maintenance(cutoff) do
    workers = Enum.map([__MODULE__, ReconcileJobsWorker], &Oban.Worker.to_string/1)

    expired =
      from job in Oban.Job,
        where: job.worker in ^workers and job.state in ["completed", "discarded", "cancelled"],
        where:
          fragment(
            "GREATEST(?, ?, ?) < ?",
            job.completed_at,
            job.discarded_at,
            job.cancelled_at,
            ^cutoff
          )

    batch = from job in expired, order_by: job.id, select: job.id, limit: @maintenance_batch_size
    {count, _} = Repo.delete_all(from job in expired, where: job.id in subquery(batch))

    if count == @maintenance_batch_size, do: continue(cutoff, %{"maintenance" => true}), else: :ok
  end

  defp continue(cutoff, args) do
    args = Map.put(args, "cutoff", DateTime.to_iso8601(cutoff))

    case Oban.insert(
           new(args, unique: [period: 300, states: [:available, :scheduled, :retryable]])
         ) do
      {:ok, %Oban.Job{id: id}} when is_integer(id) -> :ok
      {:ok, %Oban.Job{}} -> {:error, :prune_insert_busy}
      {:error, _reason} = error -> error
    end
  end
end
