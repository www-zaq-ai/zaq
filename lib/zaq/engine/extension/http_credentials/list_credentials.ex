defmodule Zaq.Engine.Extension.HttpCredentials.ListCredentials do
  @moduledoc "Returns only secret-free metadata for gateway-managed HTTP credentials."

  alias Zaq.Engine.Extension.HttpCredentials
  alias Zaq.Engine.Extension.HttpCredentials.Schema

  use Jido.Action,
    name: "list_http_credentials",
    description: "List gateway-managed HTTP credentials for a provider, or filter by ID.",
    schema:
      Schema.object(%{
        provider_id: Schema.id(),
        id: Schema.id() |> Zoi.optional(),
        after_id: Schema.id() |> Zoi.optional()
      }),
    output_schema: Schema.outcome(Schema.page(Schema.credential()), [:not_found])

  @impl Jido.Action
  def run(params, %{extension: true}), do: HttpCredentials.list_credentials(params)
  def run(_params, _context), do: {:error, :permission_denied}
end
