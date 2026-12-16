defmodule Zaq.E2E.ProcessorState do
  @moduledoc """
  Simulated failures of `Zaq.E2E.DocumentProcessorFake`, per file name: the browser journeys
  run at once, so a journey only ever fails its own (uniquely named) files. Started by
  `test/test_helper.exs` for the browser suite.
  """

  use Agent

  def start_link(_opts \\ []) do
    Agent.start_link(fn -> %{} end, name: __MODULE__)
  end

  @doc "Makes the next `count` ingestions of `file_name` (a base name) fail."
  def fail_next(file_name, count \\ 1) when is_integer(count) and count >= 0 do
    Agent.update(__MODULE__, &Map.put(&1, file_name, count))
  end

  @doc "Returns `:fail` and consumes one failure of the file `name`, else `:ok`."
  def check_and_consume(name) do
    Agent.get_and_update(__MODULE__, fn failures ->
      case Map.get(failures, name, 0) do
        0 -> {:ok, failures}
        n -> {:fail, Map.put(failures, name, n - 1)}
      end
    end)
  end
end
