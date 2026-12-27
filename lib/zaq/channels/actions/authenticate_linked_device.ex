defmodule Zaq.Channels.Actions.AuthenticateLinkedDevice do
  @moduledoc "Authorizes provisional linked-device authentication for a BO operator."

  use Jido.Action,
    name: "authenticate_linked_device",
    description: "Prepare, observe, retry, or cancel a linked-device sign-in",
    schema: Zoi.object(%{request: Zoi.any()}),
    output_schema: Zoi.object(%{result: Zoi.any()})

  alias Zaq.Accounts.BOActor
  alias Zaq.Channels.CommunicationBridge

  @impl true
  def run(
        %{request: request},
        %{
          actor: %{user_id: id, provider: "bo"} = actor,
          confidential: true,
          owner: owner,
          attempt: attempt
        }
      )
      when is_integer(id) and id > 0 and is_pid(owner) and is_reference(attempt) do
    case BOActor.current_user(actor) do
      {:ok, %{role: %{name: "super_admin"}}} ->
        {:ok, %{result: authenticate(request, {id, owner, attempt})}}

      _ ->
        {:error, :unauthorized}
    end
  end

  def run(_, _), do: {:error, :unauthorized}

  defp authenticate(%{op: :begin, provider: provider} = request, owner)
       when is_binary(provider) and map_size(request) == 2 do
    CommunicationBridge.authenticate(provider, %{op: :begin}, owner)
  end

  defp authenticate(%{op: op, provider: provider, session: session} = request, owner)
       when op in [:status, :retry, :cancel] and is_binary(provider) and is_pid(session) and
              map_size(request) == 3 do
    CommunicationBridge.authenticate(provider, %{op: op, session: session}, owner)
  end

  defp authenticate(_request, _owner), do: {:error, :invalid_request}
end
