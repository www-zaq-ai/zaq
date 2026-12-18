defmodule Zaq.Engine.Extension.HttpCredentials.ListCredentials do
  @moduledoc "Returns only secret-free metadata for gateway-managed HTTP credentials."

  alias Zaq.Engine.Connect
  alias Zaq.Engine.Extension.HttpCredentials.Contract

  use Jido.Action,
    name: "list_http_credentials",
    description: "List gateway-managed HTTP credentials for a provider, or filter by ID.",
    schema:
      Contract.object(%{
        provider_id: Contract.id(),
        id: Contract.id() |> Zoi.optional(),
        after_id: Contract.id() |> Zoi.optional()
      }),
    output_schema: Contract.outcome(Contract.page(Contract.credential()), [:not_found])

  @impl Jido.Action
  def run(%{provider_id: provider_id} = params, %{extension: true}) do
    case Contract.credential_options(provider_id) do
      {:ok, _provider_ref, opts} ->
        opts
        |> Contract.list_options(params)
        |> Connect.list_credentials()
        |> Contract.page_result(&Contract.credential_info(&1, provider_id))

      {:error, :not_found} ->
        {:ok, %{error: :not_found}}
    end
  end

  def run(_params, _context), do: {:error, :permission_denied}
end
