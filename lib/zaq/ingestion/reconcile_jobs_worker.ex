defmodule Zaq.Ingestion.ReconcileJobsWorker do
  @moduledoc "Coalesces completion notifications and recovers missed ingestion reconciliation."

  use Oban.Worker,
    queue: :ingestion_reconciliation,
    unique: [
      period: :infinity,
      fields: [:worker, :args],
      states: [:available, :scheduled, :retryable]
    ]

  import Ecto.Query

  alias Zaq.Ingestion.{IngestJob, JobReconciliation}
  alias Zaq.Repo

  @page_size 100

  @doc "Schedules a projection update; a running update does not suppress a new notification."
  def enqueue(id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, %Oban.Job{id: worker_id}} when is_integer(worker_id) <-
           Oban.insert(new(%{"ingest_job_id" => id}, schedule_in: 1)) do
      :ok
    else
      :error -> {:error, :invalid_ingest_job_id}
      {:ok, %Oban.Job{}} -> {:error, :reconciliation_insert_busy}
      {:error, _reason} = error -> error
    end
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"ingest_job_id" => id}}), do: JobReconciliation.reconcile(id)

  def perform(%Oban.Job{args: args}) do
    last_id = Map.get(args, "after_root_id", 0)

    runs =
      Repo.all(
        from worker in Oban.Job,
          join: run in IngestJob,
          on: run.root_job_id == worker.id,
          where: worker.id > ^last_id,
          where: worker.state in ["completed", "cancelled", "discarded"],
          where: fragment("?->>'retention_hold' = 'true'", worker.meta),
          order_by: worker.id,
          limit: @page_size,
          select: {worker.id, run.id}
      )

    with :ok <- reconcile(runs) do
      continue(runs)
    end
  end

  defp reconcile(runs) do
    Enum.reduce_while(runs, :ok, fn {_root_id, id}, :ok ->
      case JobReconciliation.reconcile(id) do
        :ok -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp continue(runs) when length(runs) == @page_size do
    {last_id, _id} = List.last(runs)

    case Oban.insert(new(%{"after_root_id" => last_id})) do
      {:ok, %Oban.Job{id: id}} when is_integer(id) -> :ok
      {:ok, %Oban.Job{}} -> {:error, :reconciliation_insert_busy}
      {:error, _reason} = error -> error
    end
  end

  defp continue(_runs), do: :ok
end
