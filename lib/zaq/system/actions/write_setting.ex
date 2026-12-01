defmodule Zaq.System.Actions.WriteSetting do
  @moduledoc "Conditionally writes a private persisted setting for the authenticated gateway."

  use Jido.Action,
    name: "write_setting",
    description: "Set a gateway setting at its expected revision with an explicit storage mode.",
    schema: [
      key: [type: :string, required: true],
      value: [type: :string, required: true],
      encrypted: [type: :boolean, required: true],
      expected_revision: [type: :non_neg_integer, required: true]
    ],
    output_schema: [revision: [type: :pos_integer, required: true]]

  alias Zaq.System.Config

  @impl Jido.Action
  def run(%{key: key, value: value, encrypted: encrypted, expected_revision: revision}, %{
        extension: true
      }) do
    with {:ok, revision} <- Config.write_gateway_setting(key, value, encrypted, revision) do
      {:ok, %{revision: revision}}
    end
  end

  def run(_params, _context), do: {:error, :permission_denied}
end
