defmodule Zaq.Engine.Extension.HttpCredentials.DeleteProvider do
  @moduledoc "Removes an unused provider created by the authenticated gateway."

  alias Zaq.Engine.Extension.HttpCredentials
  alias Zaq.Engine.Extension.HttpCredentials.Schema

  use Jido.Action,
    name: "delete_http_provider",
    description: "Delete a gateway-managed HTTP provider that has no credentials.",
    schema: Schema.object(%{id: Schema.id()}),
    output_schema: Schema.deletion([:provider_in_use])

  @impl Jido.Action
  def run(%{id: id}, %{extension: true}), do: HttpCredentials.delete_provider(id)
  def run(_params, _context), do: {:error, :permission_denied}
end
