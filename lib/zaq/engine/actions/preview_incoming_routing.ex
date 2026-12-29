defmodule Zaq.Engine.Actions.PreviewIncomingRouting do
  @moduledoc "Runs an authorized read-only incoming routing preview for Back Office."

  use Jido.Action,
    name: "preview_incoming_routing",
    description: "Explain routing decisions on supplied synthetic facts",
    schema: Zoi.object(%{event: Zoi.struct(Zaq.Event)}),
    output_schema: Zoi.object(%{result: Zoi.any()})

  alias Zaq.Engine.RoutingRuleSettings

  @impl Jido.Action
  def run(%{event: event}, _context), do: {:ok, %{result: RoutingRuleSettings.preview(event)}}
end
