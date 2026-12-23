defmodule Zaq.Engine.Workflows.Audit.None do
  @moduledoc "Keeps only the data required to execute or resume a run."

  defstruct []
end

defimpl Zaq.Engine.Workflows.AuditDestination, for: Zaq.Engine.Workflows.Audit.None do
  def step_logs(_destination, _logs), do: []
  def record_step_event(_destination, _store, _step_id, _event), do: :ok
  def record_independent_transition(_destination, _run, _sequence, _changes), do: :ok
end
