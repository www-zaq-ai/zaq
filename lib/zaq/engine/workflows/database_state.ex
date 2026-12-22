defmodule Zaq.Engine.Workflows.DatabaseState do
  @moduledoc """
  Handle to a persisted run. Existing workflow queries and transactions remain
  the authority for durable execution state.
  """

  @enforce_keys [:run_id]
  defstruct [:run_id]
end

defimpl Zaq.Engine.Workflows.ExecutionStore, for: Zaq.Engine.Workflows.DatabaseState do
  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.WorkflowRun

  def get_run!(store), do: Workflows.get_run!(store.run_id)
  def update_run(_store, run, attrs), do: Workflows.update_run(run, attrs)
  def steps(store), do: Workflows.list_step_runs(store.run_id)
  def find_step(store, name), do: Workflows.get_step_run_by_name(store.run_id, name)
  def terminal_step(store, name), do: Workflows.get_terminal_step_run(store.run_id, name)

  def start_step(store, attrs),
    do: Workflows.create_step_run(%WorkflowRun{id: store.run_id}, attrs)

  def finish_step(_store, step, {:completed, results, logs}),
    do: Workflows.complete_step_run(step, results, logs)

  def finish_step(_store, step, {:failed, errors, logs, opts}),
    do: Workflows.fail_step_run(step, errors, logs, opts)

  def finish_step(_store, step, {:skipped, metadata}),
    do: Workflows.skip_step_run(step, metadata)

  def finish_step(_store, step, :waiting), do: Workflows.wait_step_run(step)
  def update_summary(store), do: Workflows.tick_log_summary(store.run_id)
  def fail_orphaned_steps(store), do: Workflows.fail_orphaned_step_runs(store.run_id)

  def record_step_event(_store, step_id, event), do: Workflows.record_step_event(step_id, event)
  def create_approval(_store, attrs), do: Workflows.create_approval(attrs)
end
