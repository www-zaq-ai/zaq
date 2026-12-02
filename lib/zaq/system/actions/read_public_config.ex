defmodule Zaq.System.Actions.ReadPublicConfig do
  @moduledoc "Reads public application configuration using the caller's trusted allowlist."

  use Jido.Action,
    name: "read_public_config",
    description: "Read a public ZAQ configuration value.",
    schema: Zoi.object(%{key: Zoi.string()}, unrecognized_keys: :error),
    output_schema: Zoi.object(%{value: Zoi.string()}, unrecognized_keys: :error)

  @impl Jido.Action
  def run(%{key: key}, %{read_public_config: read}) when is_function(read, 1) do
    with {:ok, value} <- read.(key), do: {:ok, %{value: value}}
  end

  def run(_params, _context), do: {:error, :permission_denied}
end
