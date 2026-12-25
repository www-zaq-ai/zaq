defmodule Zaq.Engine.Workflows.Audit.Database do
  @moduledoc "Retains evidence in durable step records or independent ephemeral run history."

  defstruct []
end

defimpl Zaq.Engine.Workflows.AuditDestination, for: Zaq.Engine.Workflows.Audit.Database do
  alias Zaq.Engine.Workflows.Audit.History
  alias Zaq.Engine.Workflows.ExecutionStore

  def step_logs(_destination, logs), do: logs

  def record_step_event(_destination, store, step_id, event) do
    case ExecutionStore.record_step_event(store, step_id, event) do
      {:ok, _step} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  def record_independent_transition(_destination, run, sequence, changes),
    do: History.append(run, sequence, changes)
end
