defmodule Zaq.Channels.Actions.AuthenticateLinkedDevice do
  @moduledoc "Authorizes linked-device sign-in and handles adapter credential requests."

  use Jido.Action,
    name: "authenticate_linked_device",
    description: "Prepare, observe, confirm, retry, or cancel a linked-device sign-in",
    schema: Zoi.object(%{request: Zoi.any()}),
    output_schema: Zoi.object(%{result: Zoi.any()})

  alias Jido.Chat.Authentication.Request
  alias Jido.Chat.Storage.Request, as: StorageRequest
  alias Zaq.Accounts.BOActor
  alias Zaq.Channels.{Bridge, CommunicationBridge}
  alias Zaq.Engine.ChannelConfig
  alias Zaq.{Event, NodeRouter}

  @runtime %{kind: :system, subject: "channel-runtime"}
  @credential_access [access_scopes: ["linked_device"]]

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

  defp confirm(
         %{
           op: :persist,
           attempt_id: attempt,
           account: %{external_id: account} = identity,
           credentials: records
         },
         %{provider: provider, attempt_id: attempt},
         %{user_id: owner} = actor
       )
       when is_map(records) and is_binary(account) and account != "" do
    with true <- Bridge.linked_device?(provider),
         {:ok, ^attempt} <- Ecto.UUID.cast(attempt),
         [value] <- Map.values(records) do
      attrs = credential_attrs(provider, attempt, account)
      request = %{attrs: attrs, owner_id: owner, global: %{api_key: value}}

      connector = %{
        op: :persist,
        provider: provider,
        attempt_id: attempt,
        account: Map.take(identity, [:external_id, :display_name])
      }

      with {:ok, binding} <- dispatch_key(request, actor, :connect_create_credential),
           {:ok, %{id: id}} <- save_connector(connector, actor) do
        {:ok, %{receipt: %{id: id}, binding: binding, runtime: id}}
      end
    else
      records when is_list(records) -> {:error, :save_failed}
      _ -> {:error, :unauthorized}
    end
  end

  defp confirm(
         %{op: :start, runtime: %{runtime: id, binding: binding, connection_options: options}},
         %{provider: provider, attempt_id: attempt} = device,
         %{user_id: owner} = actor
       )
       when is_integer(id) and is_integer(binding) and is_map(options) do
    with {:ok, %{kind: "retrieval", settings: settings}} <-
           Bridge.fetch_channel_config(provider, id),
         %{"pairing_attempt_id" => ^attempt, "paired_by" => ^owner, "account_id" => account}
         when is_binary(account) <- settings,
         {:ok, ^binding} <- lookup_binding(credential_attrs(provider, attempt, account)),
         {:ok, config} <- save_connector(Map.merge(device, %{op: :start, id: id}), actor) do
      CommunicationBridge.sync_config_runtime(nil, config, connection_options: options)
    else
      {:error, _} = error -> error
      _ -> {:error, :unauthorized}
    end
  end

  defp confirm(%{op: :persist}, _, _), do: {:error, :unauthorized}
  defp confirm(_, _, _), do: {:error, :invalid_request}

  defp save_connector(request, actor) do
    request
    |> Event.new(:bo,
      actor: actor,
      opts: [action: :save_linked_device_connector, confidential: true]
    )
    |> NodeRouter.dispatch()
    |> Map.fetch!(:response)
  end

  @doc "Resolves the binding for an authorized archive, including a disabled connector."
  def prepare_cleanup(%{kind: "retrieval"} = config, %{provider: "bo", user_id: user_id}) do
    cleanup = Map.put(config, :archive_actor, %{provider: "bo", user_id: user_id})

    with {:ok, id} <- credential_id(cleanup) do
      {:ok, Map.put(cleanup, :device_binding, id)}
    end
  end

  def prepare_cleanup(_, _), do: {:error, :unauthorized}

  @doc "Handles confidential credential binding, retrieval, updates and clearing for the adapter."
  def storage(config, %StorageRequest{version: 1, binding: nil, request: %{op: :bind}}),
    do: credential_id(config)

  def storage(config, %StorageRequest{version: 1, binding: id, request: %{op: :clear}})
      when is_integer(id) do
    case credential_id(config) do
      {:ok, ^id} -> clear_grant(id)
      {:error, _} = error -> error
      _ -> {:error, :unauthorized}
    end
  end

  def storage(config, %StorageRequest{
        version: 1,
        binding: id,
        request: %{op: op, namespace: "creds", key: key} = operation
      })
      when op in [:get, :put] and is_map(config) and is_integer(id) and is_binary(key) do
    with ^id <- Map.get(config, :device_binding, id),
         {:ok, attrs} <- saved_credential_attrs(config) do
      access_grant(operation, %{credential_id: id, filters: attrs})
    else
      {:error, _} = error -> error
      _ -> {:error, :unauthorized}
    end
  end

  def storage(_, _), do: {:error, :unauthorized}

  defp access_grant(%{op: :get}, request) do
    request = Map.put(request, :projection, :authentication)

    case dispatch_key(request, @runtime, :connect_fetch_credential) do
      {:ok, %{authentication: %{api_key: value}}} -> {:ok, value}
      {:error, :unauthorized} = error -> error
      _ -> {:error, :storage_unavailable}
    end
  end

  defp access_grant(%{op: :put, value: value}, %{credential_id: id} = request)
       when is_binary(value) do
    request = Map.put(request, :global, %{api_key: value})

    case dispatch_key(request, @runtime, :system_config_connect_update_credential) do
      {:ok, %{credential_id: ^id, status: "active"}} -> :ok
      {:error, :unauthorized} = error -> error
      _ -> {:error, :storage_unavailable}
    end
  end

  defp access_grant(_, _), do: {:error, :invalid_storage_request}

  defp credential_id(config) do
    with {:ok, attrs} <- binding_attrs(config),
         {:ok, id} <- lookup_binding(attrs),
         ^id <- Map.get(config, :device_binding, id) do
      {:ok, id}
    else
      {:error, _} = error -> error
      _ -> {:error, :unauthorized}
    end
  end

  defp lookup_binding(attrs) do
    case dispatch_key(%{filters: attrs}, @runtime, :connect_list_credentials) do
      [%{id: id}] -> {:ok, id}
      {:error, _} = error -> error
      _ -> {:error, :unauthorized}
    end
  end

  defp clear_grant(id) do
    filters = %{credential_id: id, resource_type: "connect_credential", owner_type: "org"}
    request = %{filters: filters, projection: :summary}

    with [%{id: grant_id, credential_id: ^id, owner_id: nil}] <-
           dispatch_key(request, @runtime, :connect_list_grants),
         {:ok, %{credential_id: ^id, status: "absent"}} <-
           dispatch_key(
             %{credential_id: id, grant_id: grant_id},
             @runtime,
             :system_config_connect_delete_grant
           ) do
      :ok
    else
      [] -> :ok
      _ -> {:error, :storage_unavailable}
    end
  end

  defp binding_attrs(%{archive_actor: actor, provider: provider} = config) do
    with true <- Bridge.linked_device?(provider),
         {:ok, %{role: %{name: "super_admin"}}} <- BOActor.current_user(actor) do
      connector_attrs(config)
    else
      _ -> {:error, :unauthorized}
    end
  end

  defp binding_attrs(config), do: saved_credential_attrs(config)

  defp saved_credential_attrs(%{id: id, provider: provider}) when is_integer(id) do
    with true <- Bridge.linked_device?(provider),
         {:ok, %{kind: "retrieval"} = config} <- Bridge.fetch_channel_config(provider, id) do
      connector_attrs(config)
    else
      _ -> {:error, :unauthorized}
    end
  end

  defp saved_credential_attrs(%{provider: provider, attempt_id: attempt})
       when is_binary(attempt) do
    case Enum.find(
           ChannelConfig.list_by_provider(to_string(provider)),
           &(&1.settings["pairing_attempt_id"] == attempt)
         ) do
      nil -> {:error, :unauthorized}
      config -> saved_credential_attrs(config)
    end
  end

  defp saved_credential_attrs(_), do: {:error, :unauthorized}

  defp connector_attrs(%{settings: %{"files_pending" => true}}), do: {:error, :files_pending}

  defp connector_attrs(%{
         provider: provider,
         settings: %{"pairing_attempt_id" => attempt, "account_id" => account}
       })
       when is_binary(attempt) and is_binary(account) and account != "",
       do: {:ok, credential_attrs(to_string(provider), attempt, account)}

  defp connector_attrs(_), do: {:error, :unauthorized}

  defp credential_attrs(provider, attempt, account) do
    %{
      provider: provider,
      name: "linked_device:#{provider}:#{attempt}",
      metadata: %{"subject" => "channel:#{account}"}
    }
  end

  defp dispatch_key(request, actor, action) do
    request
    |> Event.new(:engine,
      actor: actor,
      opts: [action: action, confidential: true, credential_access: @credential_access]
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
