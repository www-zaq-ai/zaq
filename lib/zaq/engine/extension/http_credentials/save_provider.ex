defmodule Zaq.Engine.Extension.HttpCredentials.SaveProvider do
  @moduledoc "Creates or updates a gateway-managed custom Authorization provider."

  alias Zaq.Engine.Extension.HttpCredentials
  alias Zaq.Engine.Extension.HttpCredentials.Schema

  use Jido.Action,
    name: "save_http_provider",
    description: "Create or update a gateway-managed custom Authorization provider.",
    schema:
      Schema.object(%{
        id: Schema.id() |> Zoi.optional(),
        name: Schema.name(),
        authorization_scheme: Schema.scheme(),
        host_patterns: Schema.hosts(),
        enabled: Zoi.boolean()
      }),
    output_schema:
      Schema.outcome(Schema.provider(), [
        :not_found,
        :name_taken,
        :invalid_configuration,
        :persistence_failed
      ])

  @impl Jido.Action
  def run(params, %{extension: true}), do: HttpCredentials.save_provider(params)
  def run(_params, _context), do: {:error, :permission_denied}
end
