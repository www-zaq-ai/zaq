defmodule Zaq.System.Actions.ReadHttpAllowedMethods do
  @moduledoc "Reads the effective outbound HTTP method allowlist."

  use Jido.Action,
    name: "read_http_allowed_methods",
    description: "Read the effective global outbound HTTP method allowlist.",
    schema: Zoi.object(%{}, unrecognized_keys: :error),
    output_schema: Zoi.object(%{methods: Zoi.list(Zoi.string())}, unrecognized_keys: :error)

  alias Zaq.System, as: Settings

  @impl Jido.Action
  def run(%{}, _context) do
    {:ok, %{methods: Settings.get_outbound_http_policy().allowed_methods}}
  end
end
