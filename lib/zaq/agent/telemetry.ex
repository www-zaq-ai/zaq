defmodule Zaq.Agent.Telemetry do
  @moduledoc "Sends Agent metrics to the Engine telemetry collector."

  alias Zaq.Event
  alias Zaq.NodeRouter

  @doc "Records a metric without making telemetry availability part of the Agent result."
  def record(key, value, dimensions) do
    event =
      Event.new(%{key: key, value: value, dimensions: dimensions}, :engine,
        opts: [action: :record_telemetry, confidential: true]
      )

    NodeRouter.dispatch(event)
    :ok
  end
end
