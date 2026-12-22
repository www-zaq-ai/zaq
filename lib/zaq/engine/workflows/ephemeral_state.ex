defmodule Zaq.Engine.Workflows.EphemeralState do
  @moduledoc """
  Attempt-scoped connection to the state owned by an ephemeral runner. A
  cancelled attempt cannot update a later attempt through this handle.
  """

  @enforce_keys [:owner, :attempt]
  defstruct [:owner, :attempt]
end

defimpl Zaq.Engine.Workflows.ExecutionStore, for: Zaq.Engine.Workflows.EphemeralState do
  def get_run!(store), do: call(store, :get_run)
  def update_run(store, _run, attrs), do: call(store, {:update_run, attrs})
  def steps(store), do: call(store, :steps)
  def find_step(store, name), do: call(store, {:find_step, name})
  def terminal_step(store, name), do: call(store, {:terminal_step, name})
  def start_step(store, attrs), do: call(store, {:start_step, attrs})
  def finish_step(store, step, outcome), do: call(store, {:finish_step, step.id, outcome})
  def update_summary(_store), do: :ok
  def fail_orphaned_steps(store), do: call(store, :fail_orphaned_steps)
  def record_step_event(store, step_id, event), do: call(store, {:step_event, step_id, event})
  def create_approval(store, attrs), do: call(store, {:create_approval, attrs})

  defp call(store, operation) do
    case GenServer.call(store.owner, {:execution, store.attempt, operation}, :infinity) do
      {:error, :stale_workflow_attempt} -> exit(:stale_workflow_attempt)
      result -> result
    end
  end
end
