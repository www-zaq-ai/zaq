defmodule Zaq.TestSupport.RoutingTimeoutConfig do
  @moduledoc false

  def get(:zaq, :incoming_routing_condition_timeout_ms, _default), do: 2_000
end
