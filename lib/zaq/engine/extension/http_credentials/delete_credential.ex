defmodule Zaq.Engine.Extension.HttpCredentials.DeleteCredential do
  @moduledoc "Deletes a gateway-managed HTTP credential and invalidates its reference."

  alias Zaq.Engine.Extension.HttpCredentials
  alias Zaq.Engine.Extension.HttpCredentials.Schema

  use Jido.Action,
    name: "delete_http_credential",
    description: "Delete a gateway-managed HTTP credential.",
    schema: Schema.object(%{id: Schema.id(), provider_id: Schema.id()}),
    output_schema: Schema.deletion([])

  @impl Jido.Action
  def run(%{id: id, provider_id: provider_id}, %{extension: true}),
    do: HttpCredentials.delete_credential(provider_id, id)

  def run(_params, _context), do: {:error, :permission_denied}
end
