defmodule Zaq.Engine.Workflows.EphemeralState do
  @moduledoc """
  Attempt-scoped connection to the state owned by an ephemeral runner. A
  cancelled attempt cannot update a later attempt through this handle.
  """

  defstruct [:owner, :attempt, :reference]
end

defimpl Zaq.Engine.Workflows.ExecutionStore, for: Zaq.Engine.Workflows.EphemeralState do
  alias Zaq.Engine.Workflows.EphemeralRun

  def get_run!(store), do: call(store, :get_run)
  def fetch_run(store), do: EphemeralRun.call(store.reference, :snapshot)
  def pending_approval(store), do: EphemeralRun.call(store.reference, :pending_approval)

  def apply_decision(store, approval_id, decision, actor),
    do: EphemeralRun.call(store.reference, {:decide, approval_id, decision, actor})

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
      {:error, :execution_deadline_exceeded} -> throw(:execution_deadline_exceeded)
      {:error, :audit_delivery_failed} = error -> audit_error(operation, error)
      result -> result
    end
  end

  defp audit_error({:step_event, _, _}, error), do: error
  defp audit_error(_operation, _error), do: exit(:audit_delivery_failed)
end
