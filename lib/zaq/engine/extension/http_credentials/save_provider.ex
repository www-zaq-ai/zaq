defmodule Zaq.Engine.Extension.HttpCredentials.SaveProvider do
  @moduledoc "Creates or updates a gateway-managed custom Authorization provider."

  alias Zaq.Engine.Extension.HttpCredentials.Contract
  alias Zaq.System, as: Settings

  use Jido.Action,
    name: "save_http_provider",
    description: "Create or update a gateway-managed custom Authorization provider.",
    schema:
      Contract.object(%{
        id: Contract.id() |> Zoi.optional(),
        name: Contract.name(),
        authorization_scheme: Contract.scheme(),
        host_patterns: Contract.hosts(),
        enabled: Zoi.boolean()
      }),
    output_schema:
      Contract.outcome(Contract.provider(), [
        :not_found,
        :name_taken,
        :invalid_configuration,
        :persistence_failed
      ])

  @impl Jido.Action
  def run(params, %{extension: true}) do
    attrs = Contract.provider_attributes(params)
    opts = Contract.provider_options()

    case params do
      %{id: id} -> Settings.update_http_credential_provider(id, attrs, opts)
      _ -> Settings.create_http_credential_provider(attrs, opts)
    end
    |> Contract.result(&Contract.provider_info/1)
  end

  def run(_params, _context), do: {:error, :permission_denied}
end
