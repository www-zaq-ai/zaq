defmodule Zaq.Engine.Extension.HttpCredentials.SaveCredential do
  @moduledoc "Stores a gateway-supplied token as an encrypted HTTP credential."

  alias Zaq.Engine.Connect
  alias Zaq.Engine.Extension.HttpCredentials.Contract

  use Jido.Action,
    name: "save_http_credential",
    description: "Create a gateway-managed HTTP credential or replace its token.",
    schema:
      Contract.object(%{
        id: Contract.id() |> Zoi.optional(),
        provider_id: Contract.id(),
        name: Contract.name(),
        token: Contract.token()
      }),
    output_schema:
      Contract.outcome(Contract.credential(), [
        :not_found,
        :name_taken,
        :invalid_configuration,
        :encryption_failed,
        :persistence_failed
      ])

  @impl Jido.Action
  def run(params, %{extension: true, event_opts: event_opts}) do
    if event_opts[:confidential] == true do
      save(params)
    else
      {:error, :permission_denied}
    end
  end

  def run(_params, _context), do: {:error, :permission_denied}

  defp save(%{provider_id: provider_id, name: name, token: token} = params) do
    with {:ok, provider_ref, opts} <- Contract.credential_options(provider_id) do
      attrs = %{name: name, api_key: token}

      case params do
        %{id: id} ->
          Connect.update_credential(id, attrs, opts)

        _ ->
          attrs
          |> Map.merge(%{provider: provider_ref, auth_kind: "api_key", request_format: "raw"})
          |> Connect.create_credential(opts)
      end
    end
    |> Contract.result(&Contract.credential_info(&1, provider_id))
  end
end
