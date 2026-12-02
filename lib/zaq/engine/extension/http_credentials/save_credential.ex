defmodule Zaq.Engine.Extension.HttpCredentials.SaveCredential do
  @moduledoc "Stores a gateway-supplied token as an encrypted HTTP credential."

  alias Zaq.Engine.Extension.HttpCredentials
  alias Zaq.Engine.Extension.HttpCredentials.Schema

  use Jido.Action,
    name: "save_http_credential",
    description: "Create a gateway-managed HTTP credential or replace its token.",
    schema:
      Schema.object(%{
        id: Schema.id() |> Zoi.optional(),
        provider_id: Schema.id(),
        name: Schema.name(),
        token: Schema.token()
      }),
    output_schema:
      Schema.outcome(Schema.credential(), [
        :not_found,
        :name_taken,
        :invalid_configuration,
        :encryption_failed,
        :persistence_failed
      ])

  @impl Jido.Action
  def run(params, %{extension: true, event_opts: opts}) do
    if opts[:confidential] == true,
      do: HttpCredentials.save_credential(params),
      else: {:error, :permission_denied}
  end

  def run(_params, _context), do: {:error, :permission_denied}
end
