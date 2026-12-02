defmodule Zaq.System.Actions.ReadSetting do
  @moduledoc "Reads a private persisted setting for the authenticated gateway."

  use Jido.Action,
    name: "read_setting",
    description: "Read a gateway setting and its revision.",
    schema: Zoi.object(%{key: Zoi.string()}, unrecognized_keys: :error),
    output_schema:
      Zoi.object(
        %{
          found: Zoi.boolean(),
          value: Zoi.string() |> Zoi.optional(),
          encrypted: Zoi.boolean() |> Zoi.optional(),
          revision: Zoi.integer() |> Zoi.min(1) |> Zoi.optional()
        },
        unrecognized_keys: :error
      )

  alias Zaq.System.Config

  @impl Jido.Action
  def run(%{key: key}, %{extension: true}), do: Config.read_gateway_setting(key)
  def run(_params, _context), do: {:error, :permission_denied}
end
