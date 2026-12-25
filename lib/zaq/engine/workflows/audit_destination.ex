defprotocol Zaq.Engine.Workflows.AuditDestination do
  @moduledoc """
  Controls retention of diagnostic evidence independently of the outputs and
  checkpoints needed to continue execution.
  """

  def step_logs(destination, logs)
  def record_step_event(destination, store, step_id, event)
  def record_independent_transition(destination, run, sequence, changes)
end
