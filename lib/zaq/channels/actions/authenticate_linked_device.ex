defmodule Zaq.Channels.Actions.AuthenticateLinkedDevice do
  @moduledoc "Authorizes linked-device sign-in and coordinates adapter confirmation and activation."

  use Jido.Action,
    name: "authenticate_linked_device",
    description: "Prepare, observe, confirm, retry, or cancel a linked-device sign-in",
    schema: Zoi.object(%{request: Zoi.any()}),
    output_schema: Zoi.object(%{result: Zoi.any()})

  alias Jido.Chat.Authentication.Request
  alias Zaq.Accounts.BOActor
  alias Zaq.Channels.{Bridge, CommunicationBridge}
  alias Zaq.Engine.ChannelConfig
  alias Zaq.{Event, NodeRouter}

  @impl true
  def run(
        %{request: request},
        %{
          actor: %{user_id: id, provider: "bo"} = actor,
          confidential: true,
          owner: owner,
          attempt: attempt
        } = context
      )
      when is_integer(id) and id > 0 and is_pid(owner) and is_reference(attempt) do
    case BOActor.current_user(actor) do
      {:ok, %{role: %{name: "super_admin"}}} ->
        runtime_opts = Map.get(context, :runtime_opts, [])
        {:ok, %{result: authenticate(request, {id, owner, attempt}, runtime_opts)}}

      _ ->
        {:error, :unauthorized}
    end
  end

  def run(_, _), do: {:error, :unauthorized}

  @doc "Handles private adapter callbacks using the original pairing context."
  def handoff(
        %{provider: provider, attempt_id: attempt},
        %Request{
          version: 1,
          context: %{provider: provider, owner: {id, pid, ref}},
          request: request
        }
      )
      when is_integer(id) and id > 0 and is_pid(pid) and is_reference(ref) do
    device = %{provider: to_string(provider), attempt_id: attempt}
    confirm(request, device, %{provider: "bo", user_id: id})
  end

  def handoff(_, _), do: {:error, :unauthorized}

  defp confirm(%{op: :persist} = request, device, actor),
    do: dispatch_confirmation(request, device, actor)

  defp confirm(
         %{
           op: :start,
           runtime: %{connection_options: options, binding: binding, runtime: runtime}
         },
         %{provider: provider} = device,
         actor
       )
       when is_map(options) do
    request = %{op: :start, binding: binding, runtime: runtime}

    with {:ok, %ChannelConfig{provider: ^provider} = config} <-
           dispatch_confirmation(request, device, actor) do
      CommunicationBridge.sync_config_runtime(nil, config, connection_options: options)
    end
  end

  defp confirm(_, _, _), do: {:error, :invalid_request}

  defp dispatch_confirmation(request, device, actor) do
    request
    |> Event.new(:engine,
      actor: actor,
      opts: [action: :confirm_linked_device, confidential: true, device_context: device]
    )
    |> NodeRouter.dispatch()
    |> Map.fetch!(:response)
  end

  defp authenticate(%{op: :begin, provider: provider} = request, owner, runtime_opts)
       when is_binary(provider) and map_size(request) == 2 and is_list(runtime_opts) do
    Bridge.auth_handshake({:provisional, provider, owner}, %{
      op: :begin,
      runtime_opts: runtime_opts
    })
  end

  defp authenticate(
         %{op: :confirm, provider: provider, session: session, account_id: account} = request,
         owner,
         _runtime_opts
       )
       when is_binary(provider) and is_pid(session) and is_binary(account) and account != "" and
              map_size(request) == 4 do
    Bridge.auth_handshake({:provisional, provider, owner}, Map.delete(request, :provider))
  end

  defp authenticate(
         %{op: op, provider: provider, session: session} = request,
         owner,
         _runtime_opts
       )
       when op in [:status, :retry, :cancel] and is_binary(provider) and is_pid(session) and
              map_size(request) == 3 do
    Bridge.auth_handshake({:provisional, provider, owner}, %{op: op, session: session})
  end

  defp authenticate(_request, _owner, _runtime_opts), do: {:error, :invalid_request}
end
