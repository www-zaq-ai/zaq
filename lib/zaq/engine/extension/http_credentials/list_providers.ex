defmodule Zaq.Engine.Extension.HttpCredentials.ListProviders do
  @moduledoc "Lists or looks up providers created by the authenticated gateway."

  alias Zaq.Engine.Extension.HttpCredentials
  alias Zaq.Engine.Extension.HttpCredentials.Schema

  use Jido.Action,
    name: "list_http_providers",
    description: "List gateway-managed HTTP providers, or filter by ID.",
    schema:
      Schema.object(%{id: Schema.id() |> Zoi.optional(), after_id: Schema.id() |> Zoi.optional()}),
    output_schema: Schema.page(Schema.provider())

  @impl Jido.Action
  def run(params, %{extension: true}), do: HttpCredentials.list_providers(params)
  def run(_params, _context), do: {:error, :permission_denied}
end
