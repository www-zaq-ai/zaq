defmodule Zaq.Engine.Extension.HttpCredentials.ListProviders do
  @moduledoc "Lists or looks up providers created by the authenticated gateway."

  alias Zaq.Engine.Extension.HttpCredentials.Contract
  alias Zaq.System, as: Settings

  use Jido.Action,
    name: "list_http_providers",
    description: "List gateway-managed HTTP providers, or filter by ID.",
    schema:
      Contract.object(%{
        id: Contract.id() |> Zoi.optional(),
        after_id: Contract.id() |> Zoi.optional()
      }),
    output_schema: Contract.page(Contract.provider())

  @impl Jido.Action
  def run(params, %{extension: true}) do
    Contract.provider_options()
    |> Contract.list_options(params)
    |> Settings.list_http_credential_providers()
    |> Contract.page_result(&Contract.provider_info/1)
  end

  def run(_params, _context), do: {:error, :permission_denied}
end
