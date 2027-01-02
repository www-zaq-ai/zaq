defprotocol Zaq.Engine.Workflows.ExecutionStore do
  @moduledoc """
  Run-scoped state used by the shared execution engine.

  A successful write acknowledges an accepted transition before Runic can use
  its result. Implementations retain the native values needed for replay
  independently of their audit representation.
  """

  def get_run!(store)
  def fetch_run(store)
  def pending_approval(store)
  def apply_decision(store, approval_id, decision, actor)
  def update_run(store, run, attrs)
  def steps(store)
  def find_step(store, name)
  def terminal_step(store, name)
  @doc "Records a running step; trusted `:single_attempt` rejects a previous claim for that step."
  def start_step(store, attrs)
  def finish_step(store, step, outcome)
  def update_summary(store)
  def fail_orphaned_steps(store)
  def record_step_event(store, step_id, event)
  def create_approval(store, attrs)
end
