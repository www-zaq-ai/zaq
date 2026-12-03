defmodule Zaq.Engine.Extension.HttpCredentials.DeleteProvider do
  @moduledoc "Removes an unused provider created by the authenticated gateway."

  alias Zaq.Engine.Extension.HttpCredentials.Contract
  alias Zaq.System, as: Settings

  use Jido.Action,
    name: "delete_http_provider",
    description: "Delete a gateway-managed HTTP provider that has no credentials.",
    schema: Contract.object(%{id: Contract.id()}),
    output_schema: Contract.deletion([:provider_in_use])

  @impl Jido.Action
  def run(%{id: id}, %{extension: true}) do
    case Settings.delete_http_credential_provider(id, Contract.provider_options()) do
      {:error, %Ecto.Changeset{errors: [id: _]}} -> {:ok, %{error: :provider_in_use}}
      result -> Contract.result(result, fn _ -> %{deleted: true} end)
    end
  end

  def run(_params, _context), do: {:error, :permission_denied}
end
