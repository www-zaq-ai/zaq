defmodule Zaq.Engine.Extension.ConfidentialLogLevel do
  @moduledoc "Carries the Extension's process-local log suppression into the Jido timeout runner."

  @behaviour Jido.Exec.ContextPropagator

  @impl true
  def capture, do: Logger.get_process_level(self())

  @impl true
  def attach(level) do
    original = Logger.get_process_level(self())
    Logger.put_process_level(self(), level)
    original
  end

  @impl true
  def detach(original) do
    if original,
      do: Logger.put_process_level(self(), original),
      else: Logger.delete_process_level(self())

    :ok
  end
end
