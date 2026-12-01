defmodule Zaq.System.Actions.ReadSetting do
  @moduledoc "Reads a private persisted setting for the authenticated gateway."

  use Jido.Action,
    name: "read_setting",
    description: "Read a gateway setting and its revision.",
    schema: [key: [type: :string, required: true]],
    output_schema: [
      found: [type: :boolean, required: true],
      value: [type: :string],
      encrypted: [type: :boolean],
      revision: [type: :pos_integer]
    ]

  alias Zaq.System.Config

  @impl Jido.Action
  def run(%{key: key}, %{extension: true}), do: Config.read_gateway_setting(key)
  def run(_params, _context), do: {:error, :permission_denied}
end
