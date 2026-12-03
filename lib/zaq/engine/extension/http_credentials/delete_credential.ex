defmodule Zaq.Engine.Extension.HttpCredentials.DeleteCredential do
  @moduledoc "Deletes a gateway-managed HTTP credential and invalidates its reference."

  alias Zaq.Engine.Connect
  alias Zaq.Engine.Extension.HttpCredentials.Contract

  use Jido.Action,
    name: "delete_http_credential",
    description: "Delete a gateway-managed HTTP credential.",
    schema: Contract.object(%{id: Contract.id(), provider_id: Contract.id()}),
    output_schema: Contract.deletion([])

  @impl Jido.Action
  def run(%{id: id, provider_id: provider_id}, %{extension: true}) do
    with {:ok, _provider_ref, opts} <- Contract.credential_options(provider_id) do
      Connect.delete_credential(id, opts)
    end
    |> Contract.result(fn _ -> %{deleted: true} end)
  end

  def run(_params, _context), do: {:error, :permission_denied}
end
