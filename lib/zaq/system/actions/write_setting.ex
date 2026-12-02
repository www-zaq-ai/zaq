defmodule Zaq.System.Actions.WriteSetting do
  @moduledoc "Conditionally writes a private persisted setting for the authenticated gateway."

  use Jido.Action,
    name: "write_setting",
    description: "Set a gateway setting at its expected revision with an explicit storage mode.",
    schema:
      Zoi.object(
        %{
          key: Zoi.string(),
          value: Zoi.string(),
          encrypted: Zoi.boolean(),
          expected_revision: Zoi.integer() |> Zoi.min(0)
        },
        unrecognized_keys: :error
      ),
    output_schema: Zoi.object(%{revision: Zoi.integer() |> Zoi.min(1)}, unrecognized_keys: :error)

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
