defmodule Zaq.Ingestion.SyncSourcePermissionsWorker do
  @moduledoc "Retries source permission synchronization independently of document ingestion."

  use Oban.Worker,
    queue: :default,
    max_attempts: 8,
    unique: [period: :infinity, states: [:available, :scheduled, :retryable]]

  alias Zaq.Ingestion

  @doc "Durably schedules a fresh permission read for a canonical source."
  def enqueue(source) do
    case Oban.insert(new(%{"source" => source})) do
      {:ok, _job} -> :ok
      {:error, _reason} = error -> error
    end
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"source" => source}}) do
    Ingestion.sync_source_permissions(source)
  end
end
