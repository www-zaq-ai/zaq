defmodule Zaq.Ingestion.ObanTelemetry do
  @moduledoc """
  Schedules ingestion reconciliation after Oban acknowledges terminal worker results.
  """

  require Logger

  alias Zaq.Ingestion.{JobLifecycle, ReconcileJobsWorker}

  @queue_version JobLifecycle.queue_version()

  def attach do
    :telemetry.attach_many(
      "oban-ingestion-reconciliation",
      [[:oban, :job, :stop], [:oban, :job, :exception]],
      &__MODULE__.handle_event/4,
      nil
    )
  end

  def handle_event(_event, _measure, %{job: job, state: state}, _config)
      when state in [:success, :discard, :cancelled] and
             job.worker in ["Zaq.Ingestion.IngestWorker", "Zaq.Ingestion.IngestChunkWorker"] do
    if job.meta["tracking_version"] == 1 and job.args["version"] == @queue_version do
      case ReconcileJobsWorker.enqueue(job.args["job_id"]) do
        :ok -> :ok
        {:error, _reason} -> Logger.warning("Could not schedule ingestion job reconciliation")
      end
    end
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.warning("Could not schedule ingestion job reconciliation")
  end

  def handle_event(_event, _measure, _meta, _config), do: :ok
end
