defprotocol Zaq.Engine.Workflows.ExecutionDriver do
  @moduledoc """
  Starts, suspends and stops work for a resolved execution. Drivers own the
  caller and worker lifetimes; step semantics belong to the shared engine.
  """

  def start(driver, run, opts, launch)
  def resume(driver, run, opts, launch)
  def pause(driver, run)
  def cancel(driver, run)
end
