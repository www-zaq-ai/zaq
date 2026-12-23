defmodule Zaq.Channels.JidoChatBridge do
  @moduledoc """
  Bridge for the jido_chat family of adapters (Mattermost, Telegram, WhatsApp, etc.).

  Adapter child specs share listener startup, supervision and status handling.
  Lifecycle actions arrive through the same listener sink and Jido event routing.
  Adapter authentication uses the common Jido contract. Private synchronous
  storage requests use a trusted sink before ordinary listener State routing.

  `from_listener/3` is the `sink_mfa` target for adapter listeners. It forwards
  raw payloads to the per-bridge state process, where normalization and
  Jido.Chat event handling happen atomically.

  `send_reply/2` is called by Channels API for outbound delivery to any
  jido_chat-backed platform.

  `register_handlers/3` is called to attach function handlers per events

  All external module calls are configurable through the central config helper for testability.
  """

  @behaviour Zaq.Channels.Bridge
  @behaviour Zaq.Channels.CommunicationBridge
  use Zaq.Channels.Bridge
  use Zaq.Channels.CommunicationBridge

  require Logger

  alias Jido.Chat
  alias Jido.Chat.Adapter
  alias Jido.Chat.Capabilities
  alias Jido.Chat.Media
  alias Jido.Chat.Thread

  alias Zaq.Events.TrustedContext

  alias Zaq.Channels.{
    Bridge,
    ConnectorRuntime,
    RetrievalChannel,
    Supervisor,
    WebhookUrl
  }

  alias Zaq.ConnectorConfig.Settings
  alias Zaq.Engine.ChannelConfig

  alias Jido.Chat.ReactionEvent
  alias Jido.Chat.Thread
  alias Zaq.Channels.JidoChatBridge.AdapterOptions
  alias Zaq.Channels.JidoChatBridge.DeliveryResult
  alias Zaq.Channels.JidoChatBridge.ListenerStatus
  alias Zaq.Channels.JidoChatBridge.ReactionMapper
  alias Zaq.Channels.JidoChatBridge.State
  alias Zaq.Channels.Materializers.CommunicationMedia
  alias Zaq.Contracts.Record
  alias Zaq.Engine.Messages.{ConversationIdentity, Incoming, Outgoing}
  alias Zaq.Event
  import Zaq.Engine.Messages, only: [is_present_message_id: 1]
  alias Zaq.NodeRouter
  alias Zaq.Types.EncryptedString

  @listener_retry_interval 25
  @listener_retries 200

  @doc "Runs optional adapter logout before disablement, preserving linked-device operator permissions."
  @impl Zaq.Channels.Bridge
  def before_disable(%{provider: provider} = config, actor, opts) do
    case logout_adapter(provider, opts) do
      {:ok, adapter} ->
        case {actor, opts[:skip_permissions]} do
          {%{user_id: id}, true} when is_integer(id) and id > 0 ->
            logout_listener(config, adapter, opts)

          _ ->
            {:error, :unauthorized}
        end

      {:error, :unsupported} ->
        :ok

      {:error, _} = error ->
        error
    end
  end

  defp logout_adapter(provider, opts) do
    with {:ok, adapter} <- adapter_for(provider, opts),
         {:module, _} <- Code.ensure_loaded(adapter),
         true <- function_exported?(adapter, :logout, 1) || {:error, :unsupported} do
      {:ok, adapter}
    end
  end

  defp logout_listener(config, adapter, opts) do
    supervisor = Zaq.Config.get(:zaq, :chat_bridge_supervisor_module, Supervisor, opts)

    case supervisor.lookup_runtime(runtime_bridge_id(config)) do
      {:ok, %{listener_pids: [listener]}} ->
        Adapter.logout(adapter, listener)

      {:error, :not_running} ->
        cleanup_saved_connection(config, adapter)

      {:error, _} = error ->
        error

      _ ->
        {:error, :unsupported}
    end
  catch
    :exit, _ -> {:error, :logout_unavailable}
  end

  defp cleanup_saved_connection(%{settings: settings} = config, adapter) when is_map(settings) do
    with true <- function_exported?(adapter, :cleanup_connection, 2),
         {:ok, storage_opts} <- storage_options(config),
         {:ok, binding} <- profile_binding(config, false) do
      case adapter.cleanup_connection(binding, [sink_mfa: storage_sink(config)] ++ storage_opts) do
        :ok -> :ok
        {:error, reason} when is_atom(reason) -> {:error, reason}
        _ -> {:error, :cleanup_failed}
      end
    else
      false -> {:error, :unsupported}
      {:error, _} = error -> error
    end
  rescue
    _ -> {:error, :cleanup_failed}
  catch
    _, _ -> {:error, :cleanup_failed}
  end

  defp cleanup_saved_connection(_config, _adapter), do: {:error, :not_running}

  @doc "Delegates an authorized account authentication command to the configured adapter."
  @spec authenticate(atom() | String.t(), map(), term(), map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def authenticate(provider, request, owner_id, actor, opts) do
    with {:ok, adapter} <- adapter_for(provider, opts),
         {:ok, storage_opts} <- storage_options(%{provider: provider}) do
      opts =
        if request.op == :begin do
          [
            owner: request[:owner],
            supervisor: Zaq.Channels.BridgeSupervisor,
            attempt_id: Ecto.UUID.generate(),
            context: %TrustedContext{
              actor: actor,
              skip_permissions: opts[:skip_permissions] == true
            },
            sink_mfa: storage_sink(%{provider: provider})
          ] ++ storage_opts
        else
          []
        end

      Adapter.authenticate(adapter, request, {to_string(provider), owner_id}, opts)
    end
  end

  # Engine owns the transaction; translate its result into the adapter handoff.
  @spec persist_authentication(atom() | String.t(), map(), map()) ::
          {:ok, map()} | {:error, term()}
  defp persist_authentication(provider, context, request) do
    response =
      request
      |> Map.put(:provider, to_string(provider))
      |> Event.new(:engine,
        actor: context.actor,
        opts: [
          action: :confirm_linked_device,
          confidential: true,
          linked_device_runtime: true,
          skip_permissions: context.skip_permissions
        ]
      )
      |> NodeRouter.dispatch()
      |> Map.fetch!(:response)

    with {:ok, config} <- response,
         true <- config.provider == to_string(provider),
         credential_id when is_integer(credential_id) <- config.settings["credential_document_id"] do
      {:ok,
       %{
         receipt: %{id: config.id, name: config.name},
         binding: %{channel_config_id: config.id, credential_id: credential_id},
         runtime: config
       }}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_binding}
    end
  end

  @test_message "✅ **Zaq Connection Test**\nThis is an automated test message. If you see this, the channel is configured correctly."

  @doc """
  Public listener payloads route through bridge State; private requests are rejected here.
  """
  def from_listener(_config, %Jido.Chat.Authentication.Request{}, _opts),
    do: {:error, :invalid_pairing_request}

  def from_listener(_config, %Jido.Chat.Storage.Request{}, _opts),
    do: {:error, :invalid_storage_request}

  def from_listener(config, payload, sink_opts) when is_map(payload) do
    bridge_id = sink_opts[:bridge_id] || runtime_bridge_id(config)

    with {:ok, normalized_config} <- ensure_provider_atom(config),
         {:ok, state_pid} <- listener_state(normalized_config, bridge_id, sink_opts) do
      state_module().process_listener_payload(state_pid, normalized_config, payload, sink_opts)
    end
  end

  @doc "Handles trusted adapter requests without entering the serialized bridge State."
  @spec from_listener(map(), reference(), map(), keyword()) :: term()
  def from_listener(
        config,
        runtime_reference,
        %Jido.Chat.Authentication.Request{version: 1} = event,
        _opts
      )
      when is_reference(runtime_reference) do
    pairing_request(config, event)
  end

  def from_listener(_config, _runtime_reference, %Jido.Chat.Authentication.Request{}, _opts),
    do: {:error, :invalid_pairing_request}

  def from_listener(
        config,
        runtime_reference,
        %Jido.Chat.Storage.Request{version: 1} = event,
        _opts
      )
      when is_reference(runtime_reference) do
    storage_request(config, event)
  end

  def from_listener(_config, _runtime_reference, %Jido.Chat.Storage.Request{}, _opts),
    do: {:error, :invalid_storage_request}

  def from_listener(config, runtime_reference, payload, opts)
      when is_reference(runtime_reference),
      do: from_listener(config, payload, opts)

  defp pairing_request(%{provider: provider}, %{
         context: %TrustedContext{actor: %{user_id: id}, skip_permissions: true} = context,
         request: %{op: :persist} = request
       })
       when is_integer(id) and id > 0,
       do: persist_authentication(provider, context, Map.delete(request, :op))

  defp pairing_request(%{provider: provider}, %{
         context: %TrustedContext{actor: %{user_id: id}, skip_permissions: true},
         request: %{op: :start, runtime: runtime}
       })
       when is_integer(id) and id > 0 do
    with %{runtime: %{provider: saved_provider} = config, connection_options: options}
         when is_map(options) <- runtime,
         true <- saved_provider == to_string(provider) do
      config = if is_struct(config), do: Map.from_struct(config), else: config
      sync_runtime(nil, Map.put(config, :authentication_connection_options, options))
    else
      _ -> {:error, :invalid_connector}
    end
  end

  defp pairing_request(_, %{request: %{op: op}}) when op in [:persist, :start],
    do: {:error, :unauthorized}

  defp pairing_request(_, _), do: {:error, :invalid_pairing_request}

  defp storage_request(%{id: id} = config, %{binding: nil, request: %{op: :bind}})
       when is_integer(id) and id > 0 do
    dispatch_storage(config, %{op: :bind, channel_config_id: id})
  end

  defp storage_request(%{provider: _} = config, %{
         binding: %{channel_config_id: id} = binding,
         request: request
       }) do
    if Map.get(config, :id, id) == id and request[:op] != :bind,
      do: dispatch_storage(config, Map.put(request, :binding, binding)),
      else: {:error, :invalid_binding}
  end

  defp storage_request(_, _), do: {:error, :invalid_storage_request}

  defp dispatch_storage(config, request) do
    request
    |> Map.put(:expected_provider, to_string(config.provider))
    |> Event.new(:engine,
      opts: [action: :credential_document, confidential: true, credential_document_runtime: true]
    )
    |> NodeRouter.dispatch(%{
      rpc_call_with_timeout_fn: fn node, module, function, args, _ ->
        :rpc.call(node, module, function, args, 6_000)
      end
    })
    |> Map.fetch!(:response)
  end

  # Explicit listener bridge IDs belong to a runtime already being started by
  # the supervisor. Never recursively start it from an early sink callback.
  defp listener_state(config, bridge_id, opts) do
    if Keyword.has_key?(opts, :bridge_id) do
      await_listener_state(bridge_id, @listener_retries)
    else
      with :ok <- ensure_runtime_started(config, bridge_id, []) do
        supervisor_module().lookup_state_pid(bridge_id)
      end
    end
  end

  defp await_listener_state(bridge_id, retries) do
    case supervisor_module().lookup_state_pid(bridge_id) do
      {:error, :not_running} when retries > 0 ->
        Process.sleep(@listener_retry_interval)
        await_listener_state(bridge_id, retries - 1)

      {:error, :not_running} ->
        {:error, :runtime_unavailable}

      result ->
        result
    end
  end

  @doc """
  Subscribes to replies for a specific thread. Starts a dedicated runtime bridge
  for `{channel_id, thread_id}`.
  """
  @impl true
  def subscribe_thread_reply(config, channel_id, thread_id)
      when is_binary(channel_id) and is_binary(thread_id) do
    bridge_id = thread_bridge_id(channel_id, thread_id)

    with {:ok, provider} <- provider_atom_from_config(config),
         :ok <- ensure_runtime_started(config, bridge_id, channel_ids: [channel_id]),
         {:ok, state_pid} <- supervisor_module().lookup_state_pid(bridge_id) do
      state_module().subscribe_thread(
        state_pid,
        provider,
        channel_id,
        thread_id
      )
    end
  end

  @doc """
  Unsubscribes from replies for a specific thread and stops the dedicated
  runtime bridge.
  """
  @impl true
  def unsubscribe_thread_reply(config, channel_id, thread_id)
      when is_binary(channel_id) and is_binary(thread_id) do
    bridge_id = thread_bridge_id(channel_id, thread_id)

    with {:ok, provider} <- provider_atom_from_config(config),
         {:ok, state_pid} <- supervisor_module().lookup_state_pid(bridge_id),
         :ok <-
           state_module().unsubscribe_thread(
             state_pid,
             provider,
             channel_id,
             thread_id
           ) do
      supervisor_module().stop_bridge_runtime(config, bridge_id)
    end
  end

  @impl true
  def build_runtime_specs({:provider, provider}, opts) do
    case Bridge.provider_config(provider, opts) do
      %{adapter: adapter} = provider_config ->
        with {:ok, specs} <-
               Adapter.provider_child_specs(adapter, adapter_runtime_opts(provider_config)) do
          {:ok, {nil, specs}}
        end

      _ ->
        {:ok, {nil, []}}
    end
  end

  def build_runtime_specs(config, opts), do: super(config, opts)

  @impl true
  def build_runtime_specs(config) do
    bridge_id = runtime_bridge_id(config)

    with {:ok, state_spec} <- state_child_spec(config, bridge_id),
         {:ok, listeners} <- listener_specs(config, bridge_id, []) do
      {:ok, {state_spec, listeners}}
    end
  end

  @impl true
  def runtime_supervisor_module, do: supervisor_module()

  @impl true
  def start_runtime(config) do
    config = ChannelConfig.to_runtime_config(config)

    ensure_runtime_started(config, runtime_bridge_id(config), [])
  end

  @impl true
  def runtime_update_enabled_enabled(
        %{enabled: true} = before_config,
        %{enabled: true} = after_config
      ) do
    before_config = ChannelConfig.to_runtime_config(before_config)
    after_config = ChannelConfig.to_runtime_config(after_config)

    cond do
      runtime_restart_required?(before_config, after_config) ->
        restart_runtime(after_config)

      runtime_refresh_required?(before_config, after_config) ->
        refresh_runtime(after_config)

      true ->
        :ok
    end
  end

  @impl true
  def sync_provider_runtime(%{enabled: false} = config), do: stop_runtime(config)

  def sync_provider_runtime(%{enabled: true} = config),
    do: Bridge.restart_runtime(__MODULE__, ChannelConfig.to_runtime_config(config))

  @impl true
  def sync_runtime(before_config, after_config)

  def sync_runtime(nil, %{enabled: true} = after_config) do
    after_config = ChannelConfig.to_runtime_config(after_config)

    with :ok <- start_runtime(after_config) do
      ensure_ingress_on_enabled(after_config)
    end
  end

  def sync_runtime(%{enabled: false}, %{enabled: true} = after_config) do
    after_config = ChannelConfig.to_runtime_config(after_config)

    with :ok <- start_runtime(after_config) do
      ensure_ingress_on_enabled(after_config)
    end
  end

  def sync_runtime(%{enabled: true} = before_config, %{enabled: false} = after_config) do
    before_config = ChannelConfig.to_runtime_config(before_config)
    after_config = ChannelConfig.to_runtime_config(after_config)

    stop_result = stop_runtime(after_config)

    case teardown_ingress_on_disabled(before_config, after_config) do
      :ok -> stop_result
      {:error, reason} when stop_result == :ok -> {:error, {:ingress_teardown_failed, reason}}
      _ -> stop_result
    end
  end

  def sync_runtime(%{enabled: true} = before_config, %{enabled: true} = after_config) do
    before_config = ChannelConfig.to_runtime_config(before_config)
    after_config = ChannelConfig.to_runtime_config(after_config)

    cond do
      runtime_restart_required?(before_config, after_config) ->
        restart_runtime(after_config)

      runtime_refresh_required?(before_config, after_config) ->
        refresh_runtime(after_config)

      true ->
        :ok
    end
  end

  def sync_runtime(_before, _after), do: :ok

  @doc "Tests adapter connectivity by sending a test message."
  @impl true
  def test_connection(config, channel_id) do
    details = Bridge.fetch_connection_details_for_config(config)

    with {:ok, opts} <- adapter_call_opts(config.provider, details),
         {:ok, adapter} <- adapter_for(config.provider) do
      adapter.send_message(channel_id, @test_message, opts)
    end
  end

  @impl true
  def channel_ingress_status(config) when is_map(config) do
    provider = Map.get(config, :provider) || Map.get(config, "provider")
    ingress_mode = ingress_mode_for(provider)

    case ingress_mode do
      mode when mode in [:websocket, :gateway, :polling, :linked_device] ->
        listener_runtime_status(config, mode)

      :webhook ->
        webhook_ingress_status(config)

      other ->
        {:ok,
         %{status: :unsupported, mode: to_string(other), summary: "Ingress mode is not supported"}}
    end
  end

  @impl true
  def ensure_ingress_subscription(config, params) when is_map(config) and is_map(params) do
    with :ok <- ensure_webhook_mode(config),
         {:ok, adapter} <- adapter_for(config.provider),
         true <-
           function_exported?(adapter, :ensure_ingress_subscription, 2) || {:error, :unsupported} do
      bridge_id = runtime_bridge_id(config)
      opts = ingress_subscription_opts(config, params)
      adapter.ensure_ingress_subscription(bridge_id, opts)
    end
  end

  @impl true
  def list_ingress_subscriptions(config, params) when is_map(config) and is_map(params) do
    with :ok <- ensure_webhook_mode(config),
         {:ok, adapter} <- adapter_for(config.provider),
         true <-
           function_exported?(adapter, :list_ingress_subscriptions, 2) || {:error, :unsupported} do
      bridge_id = runtime_bridge_id(config)
      opts = ingress_subscription_opts(config, params)
      adapter.list_ingress_subscriptions(bridge_id, opts)
    end
  end

  @impl true
  def delete_ingress_subscription(config, params) when is_map(config) and is_map(params) do
    with :ok <- ensure_webhook_mode(config),
         {:ok, adapter} <- adapter_for(config.provider),
         true <-
           function_exported?(adapter, :delete_ingress_subscription, 3) || {:error, :unsupported},
         {:ok, subscription_id} <- resolve_subscription_id(config, params),
         bridge_id <- runtime_bridge_id(config) do
      opts = ingress_subscription_opts(config, params)
      adapter.delete_ingress_subscription(bridge_id, subscription_id, opts)
    else
      {:error, :missing_subscription_id} ->
        {:ok, %{type: :ingress_webhook, deleted: false, reason: :missing_subscription_id}}

      other ->
        other
    end
  end

  @impl true
  def capability_snapshot(config) when is_map(config) do
    with {:ok, adapter} <- adapter_for(config.provider) do
      normalized_capabilities = Capabilities.channel_capabilities(adapter)
      adapter_capabilities = Adapter.capabilities(adapter)
      declared_capabilities = declared_adapter_capabilities(adapter)
      ingress_mode = ingress_mode_for(config.provider)

      resolved =
        Bridge.required_capabilities(:communication)
        |> Enum.reduce(%{}, fn capability, acc ->
          accumulate_capability(
            acc,
            capability,
            normalized_capabilities,
            adapter_capabilities,
            declared_capabilities,
            ingress_mode,
            adapter
          )
        end)

      linked_device_auth? =
        ingress_mode == :linked_device and adapter_capabilities.authenticate == :native

      resolved =
        resolved
        |> Map.put(:logout_on_disable, function_exported?(adapter, :logout, 1))
        |> Map.put(:connection_ui_on_enable, linked_device_auth?)
        |> Map.put(
          :authentication_flow,
          if(linked_device_auth?, do: :linked_device, else: :default)
        )

      {:ok, %{resolved: resolved}}
    end
  end

  @doc """
  Registers Jido.Chat handlers for a bridge runtime.
  """
  def register_handlers(%Chat{} = chat, config, handler_opts \\ %{}) do
    registered_name = chat.user_name
    patterns = response_patterns(config, Map.get(handler_opts, :mention_name, registered_name))

    current_patterns = fn
      %{user_name: ^registered_name} -> patterns
      %{user_name: name} -> %{patterns | mention: bot_mention_pattern(name)}
    end

    handle_message = fn current_chat, thread, incoming ->
      handle_unaddressed_message(config, thread, incoming, current_patterns.(current_chat))
    end

    chat
    |> Chat.on_new_mention(handle_message)
    |> Chat.on_subscribed_message(fn current_chat, thread, incoming ->
      handle_subscribed_message(config, thread, incoming, current_patterns.(current_chat))
    end)
    |> Chat.on_new_message(~r/[\s\S]*/, handle_message)
    |> Chat.on_action("connection_update", fn chat, action ->
      handle_connection_action(chat, action, config)
    end)
    |> Chat.on_reaction(fn _thread, reaction ->
      handle_reaction_event(config, reaction)
    end)
  end

  # Jido owns action classification. Store only a transient handoff for State,
  # which owns source fencing and applies the update before acknowledging ingress.
  defp handle_connection_action(chat, %Chat.ActionEvent{} = action, config) do
    with %{
           category: :connection_lifecycle,
           source: source,
           profile: profile,
           attempt_id: attempt,
           status: status,
           qr: qr,
           presentation:
             %{phase: phase, status: level, summary: summary, mode: mode} = presentation
         } = lifecycle <- action.metadata,
         true <- is_pid(source) and is_reference(attempt) and is_atom(status),
         true <- is_nil(qr) or is_binary(qr),
         true <-
           is_atom(phase) and level in [:ok, :pending, :error] and is_binary(summary) and
             is_binary(mode),
         {:ok, ^profile} <- connection_profile(config),
         {:ok, adapter} <- adapter_for(config.provider),
         true <-
           action.adapter == adapter and action.adapter_name == provider_to_atom(config.provider) do
      presentation =
        Map.take(presentation, [:phase, :status, :summary, :mode, :qr, :attempt_id, :expires_at])

      lifecycle = Map.put(lifecycle, :presentation, presentation)
      %{chat | metadata: Map.put(chat.metadata, :connection_lifecycle, lifecycle)}
    else
      _ -> chat
    end
  end

  @doc """
  Rates a normalized reaction event and posts the engine's follow-up, if any.

  Registered as the `Jido.Chat.on_reaction/2` handler in `register_handlers/3`,
  so both ingress modes converge here through `Jido.Chat`: webhook-mode providers
  via `Chat.handle_webhook_request/4`, listener-mode providers via
  `Chat.route_event/4`. Normalization into a `%Jido.Chat.ReactionEvent{}` belongs
  to the adapter and to jido_chat's own event normalizer — never to this bridge.

  Removals and unmapped emoji are ignored.
  """
  @spec handle_reaction_event(map(), ReactionEvent.t()) :: :ok | {:ok, term()} | {:error, term()}
  def handle_reaction_event(config, %ReactionEvent{} = reaction) do
    provider = provider_to_atom(config.provider) || :unknown
    room_id = reaction_room_id(reaction)

    with true <- reaction.added,
         {:ok, rating} <- ReactionMapper.to_rating(provider, reaction.emoji) do
      # Mapping the provider's emoji to a ZAQ rating is the channel's job; from
      # here the rating is origin-agnostic and travels the same engine action a
      # back-office rating does.
      result =
        dispatch_message_rating(
          {:source,
           %{
             provider: to_string(provider),
             channel_config_id: Map.get(config, :id),
             channel_id: room_id,
             source_scope: message_source_scope(provider, room_id),
             message_id: ConversationIdentity.normalize(reaction.message_id)
           }},
          %{
            channel_user_id: reaction.user && reaction.user.user_id,
            rating: rating
          },
          node_router: node_router_module()
        )

      handle_rating_result(config, reaction, provider, result)
    else
      _ -> :ok
    end
  end

  def handle_reaction_event(_config, _reaction), do: :ok

  defp reaction_room_id(%ReactionEvent{thread: %{external_room_id: id}}) when not is_nil(id),
    do: ConversationIdentity.normalize(id)

  defp reaction_room_id(%ReactionEvent{channel: %{external_id: id}}) when not is_nil(id),
    do: ConversationIdentity.normalize(id)

  defp reaction_room_id(%ReactionEvent{channel_id: id}), do: ConversationIdentity.normalize(id)

  defp handle_rating_result(_config, reaction, provider, {:error, reason}) do
    :telemetry.execute([:zaq, :chat_bridge, :reaction, :failed], %{count: 1}, %{
      provider: provider,
      reason: inspect(reason)
    })

    Logger.error(
      "[JidoChatBridge] Failed to rate message from reaction " <>
        "message=#{inspect(reaction.message_id)} provider=#{provider} " <>
        "reason=#{inspect(reason)}"
    )

    :ok
  end

  # Disabled until the follow-up reply is wired to capture the reason the user
  # sends back — today the prompt is asked and the answer goes nowhere. The
  # engine returns the persisted rating, which never matches this shape, so the
  # clause is inert; it stays to document the deferral at the point where the
  # follow-up would actually be posted.
  defp handle_rating_result(config, reaction, provider, {:ok, %{follow_up_text: text}})
       when is_binary(text) do
    reaction_processed(provider)
    post_reaction_follow_up(config, reaction.thread, text)
  end

  defp handle_rating_result(_config, _reaction, provider, _result) do
    reaction_processed(provider)
    :ok
  end

  defp reaction_processed(provider) do
    :telemetry.execute([:zaq, :chat_bridge, :reaction, :processed], %{count: 1}, %{
      provider: provider
    })
  end

  # A reaction can be rated without a postable thread handle (the engine still
  # records the rating); only the follow-up message needs one.
  defp post_reaction_follow_up(config, %Thread{} = thread, text) do
    details = Bridge.fetch_connection_details_for_config(config)

    with {:ok, opts} <- adapter_call_opts(config.provider, details) do
      Thread.post(thread, text, opts)
    end
  end

  defp post_reaction_follow_up(_config, _thread, _text), do: :ok

  @doc "Processes a normalized incoming message from the listener pipeline."
  def handle_from_listener(config, %Chat.Incoming{} = incoming, _sink_opts) do
    thread = build_thread(incoming, config)

    normalized =
      to_internal(incoming, %{provider: thread.adapter_name, id: config_value(config, :id)})

    patterns = response_patterns(config, Settings.jido_chat_bot_name(config))

    cond do
      thread_reply?(incoming) ->
        handle_subscribed_message(config, thread, incoming, patterns, normalized)

      unclassified_message_without_reply_context?(incoming, normalized) ->
        handle_message_event(config, thread, incoming, normalized)

      true ->
        handle_unaddressed_message(config, thread, incoming, patterns, normalized)
    end
  end

  @doc "Handles request-style webhook payloads through the jido_chat pipeline."
  @impl true
  def handle_webhook(config, payload) when is_map(config) and is_map(payload) do
    bridge_id = runtime_bridge_id(config)

    with :ok <- ensure_runtime_started(config, bridge_id, []),
         {:ok, state_pid} <- supervisor_module().lookup_state_pid(bridge_id),
         {:ok, ingress_result} <-
           state_module().process_webhook_request(state_pid, config, payload) do
      {:ok,
       %{
         provider: config.provider,
         handled: true,
         webhook_response: normalize_webhook_response_payload(ingress_result.response)
       }}
    else
      {:error, reason} -> {:error, reason}
      other -> {:error, {:unexpected_webhook_result, other}}
    end
  end

  @doc """
  Delivers `%Outgoing{}` to the Mattermost (or other jido_chat) platform.

  Called by Channels API after resolving connection details from the DB.
  Also dispatches `:on_reply` Oban jobs when `outgoing.metadata` carries such
  instructions (used by the notification center for reply tracking).
  """
  @spec send_reply(Outgoing.t(), map()) :: {:ok, map()} | {:error, term()}
  @impl true
  def send_reply(%Outgoing{} = outgoing, %{url: _url, token: _token} = details) do
    do_send_reply(outgoing, details)
  end

  def send_reply(%Outgoing{} = outgoing, _connection_details) do
    Logger.warning(
      "[JidoChatBridge] send_reply called without connection details for channel=#{outgoing.channel_id}"
    )

    {:error, :missing_connection_details}
  end

  @impl true
  def delivery_observation(%Outgoing{} = outgoing, response) do
    case adapter_for(outgoing.provider) do
      {:ok, adapter} -> DeliveryResult.delivery_observation(adapter, response)
      _ -> nil
    end
  end

  @impl true
  def upsert_message(
        %{provider: provider, provider_atom: provider_atom},
        request,
        %{
          url: _url,
          token: _token
        } = details
      )
      when is_map(request) do
    message_id = Map.get(request, :message_id)

    with {:ok, opts} <- adapter_call_opts(provider, details),
         {:ok, adapter} <- resolve_adapter_for_provider(provider),
         true <- is_atom(provider_atom) || {:error, {:unsupported_provider, provider}},
         true <- supports_message_updates?(adapter) || {:ok, %{action: :noop, message_id: nil}} do
      thread_id = Map.get(request, :thread_id)
      channel_id = Map.get(request, :channel_id)
      body = Map.get(request, :body)
      request_metadata = Map.get(request, :metadata, request)

      if is_present_message_id(message_id) do
        edit_message(
          adapter,
          channel_id,
          message_id,
          body,
          opts,
          Map.put(request, :metadata, request_metadata)
        )
      else
        create_message(
          provider_atom,
          adapter,
          channel_id,
          thread_id,
          body,
          opts,
          request_metadata
        )
      end
    end
  end

  def upsert_message(
        %{provider: _provider, provider_atom: _provider_atom},
        _request,
        _connection_details
      ),
      do: {:error, :missing_connection_details}

  def upsert_message(%{provider: _provider}, _request, _connection_details),
    do: {:error, :missing_provider_atom}

  def upsert_message(_config, _request, _connection_details),
    do: {:error, :missing_connection_details}

  @doc """
  Fetches a user's canonical profile from the platform API.

  Optional `metadata.additional_identifiers` carries provider-verified native
  aliases into People discovery without replacing the incoming author identifier.
  """
  @spec fetch_profile(String.t(), map()) :: {:ok, map()} | {:error, term()}
  @impl true
  def fetch_profile(author_id, %{url: _url, token: _token, provider: provider} = details)
      when is_binary(author_id) do
    with {:ok, opts} <- adapter_call_opts(provider, details),
         {:ok, adapter} <- resolve_adapter_for_provider(provider),
         true <- function_exported?(adapter, :get_user, 2) || {:error, :unsupported},
         {:ok, user} <- adapter.get_user(author_id, opts) do
      {:ok, canonical_profile(user)}
    end
  end

  def fetch_profile(_author_id, _connection_details), do: {:error, :missing_connection_details}

  # UserInfo's nullish fields mean the adapter has no value. Do not turn those
  # schema defaults into attributes that overwrite facts from the message.
  defp canonical_profile(%Jido.Chat.UserInfo{} = user) do
    %{
      "email" => user.email,
      "display_name" => user.display_name,
      "username" => user.username,
      "phone" => profile_phone(user)
    }
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
    |> put_profile_identifiers(user)
  end

  defp canonical_profile(user) do
    %{
      "email" => Map.get(user, :email) || Map.get(user, "email"),
      "display_name" =>
        Map.get(user, :display_name) || Map.get(user, "display_name") ||
          Map.get(user, :full_name) || Map.get(user, "full_name"),
      "username" => Map.get(user, :username) || Map.get(user, "username"),
      "phone" => profile_phone(user)
    }
    |> put_profile_identifiers(user)
  end

  defp put_profile_identifiers(profile, user) do
    metadata = Map.get(user, :metadata) || Map.get(user, "metadata") || %{}

    case Map.get(metadata, :additional_identifiers, Map.get(metadata, "additional_identifiers")) do
      nil -> profile
      identifiers -> Map.put(profile, "additional_identifiers", identifiers)
    end
  end

  defp profile_phone(user) do
    metadata = Map.get(user, :metadata) || Map.get(user, "metadata") || %{}

    Map.get(user, :phone) || Map.get(user, "phone") ||
      Map.get(metadata, :phone) || Map.get(metadata, "phone")
  end

  @spec send_typing(map() | String.t() | atom(), String.t() | integer(), map()) ::
          :ok | {:error, term()}
  @impl true
  def send_typing(%{provider: provider}, channel_id, details),
    do: send_typing(provider, channel_id, details)

  def send_typing(provider, channel_id, %{url: _url, token: _token} = details) do
    with {:ok, opts} <- adapter_call_opts(provider, details),
         {:ok, adapter} <- resolve_adapter_for_provider(provider),
         true <- function_exported?(adapter, :start_typing, 2) || {:error, :unsupported},
         result <- adapter.start_typing(channel_id, opts) do
      normalize_outbound_result(result)
    end
  end

  def send_typing(_provider, _channel_id, _connection_details),
    do: {:error, :missing_connection_details}

  @spec add_reaction(
          map() | String.t() | atom(),
          String.t() | integer(),
          String.t(),
          String.t(),
          map()
        ) ::
          :ok | {:error, term()}

  @impl true
  def add_reaction(%{provider: provider}, channel_id, message_id, emoji, details),
    do: add_reaction(provider, channel_id, message_id, emoji, details)

  def add_reaction(provider, channel_id, message_id, emoji, %{url: _url, token: _token} = details)
      when is_present_message_id(message_id) and is_binary(emoji) do
    with {:ok, opts} <- adapter_call_opts(provider, details),
         {:ok, adapter} <- resolve_adapter_for_provider(provider),
         true <- function_exported?(adapter, :add_reaction, 4) || {:error, :unsupported},
         result <- adapter.add_reaction(channel_id, message_id, emoji, opts) do
      normalize_outbound_result(result)
    end
  end

  def add_reaction(_provider, _channel_id, _message_id, _emoji, _connection_details),
    do: {:error, :missing_connection_details}

  @spec remove_reaction(
          map() | String.t() | atom(),
          String.t() | integer(),
          String.t(),
          String.t(),
          map()
        ) ::
          :ok | {:error, term()}

  @impl true
  def remove_reaction(%{provider: provider}, channel_id, message_id, emoji, details),
    do: remove_reaction(provider, channel_id, message_id, emoji, details)

  def remove_reaction(
        provider,
        channel_id,
        message_id,
        emoji,
        %{url: _url, token: _token} = details
      )
      when is_present_message_id(message_id) and is_binary(emoji) do
    with {:ok, connection_opts} <- adapter_call_opts(provider, details),
         opts <- maybe_put_user_id(connection_opts, details),
         {:ok, adapter} <- resolve_adapter_for_provider(provider),
         true <- function_exported?(adapter, :remove_reaction, 4) || {:error, :unsupported},
         result <- adapter.remove_reaction(channel_id, message_id, emoji, opts) do
      normalize_outbound_result(result)
    end
  end

  def remove_reaction(_provider, _channel_id, _message_id, _emoji, _connection_details),
    do: {:error, :missing_connection_details}

  @doc "Converts a `Jido.Chat.Incoming` struct to the internal `Incoming` message format."
  @impl Zaq.Channels.CommunicationBridge
  def room_capabilities(config, channel_id),
    do: room_query(config, :room_capabilities, [config, channel_id])

  @impl Zaq.Channels.CommunicationBridge
  def room_members(config, channel_id),
    do: room_query(config, :room_members, [config, channel_id])

  @impl Zaq.Channels.CommunicationBridge
  def fetch_room_message(config, channel_id, message_id),
    do: room_query(config, :fetch_room_message, [config, channel_id, message_id])

  defp room_query(config, callback, args) do
    provider = Map.get(config, :provider) || Map.get(config, "provider")

    with module when not is_nil(module) <-
           Zaq.Channels.JidoChatBridge.Incoming.integration(provider),
         true <- supports_callback?(module, callback, length(args)) do
      apply(module, callback, args)
    else
      _ -> {:error, :unsupported}
    end
  end

  defp supports_callback?(module, callback, arity) do
    Code.ensure_loaded?(module) and function_exported?(module, callback, arity)
  end

  @doc "Converts transport facts to the canonical consumer-neutral Incoming contract."
  @impl true
  def to_internal(%Chat.Incoming{} = incoming, provider_or_config) do
    {provider, channel_config_id} = provider_context(provider_or_config)
    facts = normalized_communication_facts(incoming, provider)

    Incoming.new(%{
      content: incoming.text,
      channel_id: incoming.external_room_id,
      thread_id: incoming.external_thread_id,
      message_id: incoming.external_message_id,
      author_id: incoming.author && incoming.author.user_id,
      author_name:
        incoming.author && (Map.get(incoming.author, :full_name) || incoming.author.user_name),
      provider: provider,
      channel_config_id: channel_config_id,
      routing_context: %{
        channel_config_id: channel_config_id,
        conversation_type: facts[:conversation_type],
        source_scope: facts[:source_scope],
        sender_membership: sender_membership(incoming, provider, facts),
        provider_sent_at: facts[:provider_sent_at]
      },
      attachments:
        media_records(
          incoming.media,
          provider,
          channel_config_id,
          incoming.external_message_id,
          incoming.author && incoming.author.user_id,
          incoming.external_room_id
        ),
      is_dm: (incoming.channel_meta && Map.get(incoming.channel_meta, :is_dm)) == true,
      metadata: incoming.metadata || %{}
    })
  end

  defp normalized_communication_facts(%Chat.Incoming{} = incoming, provider) do
    metadata = incoming.channel_meta

    with true <- is_map(metadata),
         true <- matching_provider?(Map.get(metadata, :adapter_name), provider),
         true <- Map.get(metadata, :external_room_id) == incoming.external_room_id,
         {:ok, adapter} <- adapter_for(provider) do
      Zaq.Channels.JidoChatBridge.Incoming.normalize(incoming, provider, adapter)
    else
      _ -> %{}
    end
  end

  defp message_source_scope(provider, room) do
    Zaq.Channels.JidoChatBridge.Incoming.source_scope(provider, room)
  end

  defp sender_membership(%Chat.Incoming{author: %{user_id: id}}, provider, %{
         conversation_type: :room,
         sender_id: id
       })
       when is_binary(id) and id != "" do
    %{identity_platform: to_string(provider), member_id: id}
  end

  defp sender_membership(_, _, _), do: nil

  defp matching_provider?(nil, _provider), do: false

  defp matching_provider?(claim, provider)
       when (is_atom(claim) or is_binary(claim)) and (is_atom(provider) or is_binary(provider)),
       do: to_string(claim) == to_string(provider)

  defp matching_provider?(_claim, _provider), do: false

  @doc "Fetches media bytes through the configured JidoChat adapter."
  @impl true
  def materialize_record(_config, request, _details) when not is_map(request),
    do: {:error, :invalid_media_request}

  def materialize_record(config, request, details)
      when is_map(config) and is_map(details) do
    reference = Map.get(request, :reference) || Map.get(request, "reference")
    provider = config_value(config, :provider)
    config_opts = config_opts(details)
    max_bytes = max_media_bytes(config_opts)
    size = Map.get(request, :size) || Map.get(request, "size")

    with :ok <- enforce_media_size(size, max_bytes),
         true <- present_reference?(reference) || {:error, :invalid_media_reference},
         {:ok, adapter} <- resolve_adapter_for_provider(provider, config_opts),
         true <- supports_callback?(adapter, :fetch_media, 2) || {:error, :unsupported},
         {:ok, content} when is_binary(content) <-
           adapter.fetch_media(reference, media_opts(details)),
         :ok <- enforce_media_size(byte_size(content), max_bytes) do
      {:ok,
       %{
         record: %Record{
           id: to_string(reference),
           kind: :file,
           content: content,
           name: Map.get(request, :name) || Map.get(request, "name"),
           mime_type: Map.get(request, :mime_type) || Map.get(request, "mime_type"),
           size: byte_size(content),
           attributes: %{
             "source_type" => "communication_media",
             "provider" => to_string(provider),
             "source_id" => to_string(reference),
             "media_kind" => Map.get(request, :media_kind) || Map.get(request, "media_kind")
           }
         }
       }}
    else
      {:ok, _other} -> {:error, :invalid_media_content}
      {:error, _reason} = error -> error
      false -> {:error, :invalid_media_reference}
    end
  end

  def materialize_record(_config, _request, _details), do: {:error, :invalid_media_request}

  @doc """
  Opens or returns the existing DM channel between the bot and a user.

  Requires `bot_user_id`, `url`, `token`, and `provider` in `connection_details`.
  Returns `{:ok, dm_channel_id}` on success.
  """
  @spec open_dm_channel(String.t(), map()) :: {:ok, String.t()} | {:error, term()}
  @impl true
  def open_dm_channel(author_id, %{provider: provider} = details)
      when is_binary(author_id) do
    with {:ok, opts} <- adapter_call_opts(provider, details),
         {:ok, adapter} <- resolve_adapter_for_provider(provider) do
      if function_exported?(adapter, :connection_options, 2) and
           function_exported?(adapter, :open_dm, 2),
         do: adapter.open_dm(author_id, opts),
         else: legacy_open_dm_channel(author_id, details)
    end
  end

  def open_dm_channel(author_id, details), do: legacy_open_dm_channel(author_id, details)

  defp legacy_open_dm_channel(
         author_id,
         %{url: _url, token: _token, bot_user_id: bot_user_id} = details
       )
       when is_binary(author_id) and is_binary(bot_user_id) do
    provider = Map.get(details, :provider, "mattermost")
    opts = AdapterOptions.build(provider, details)

    with {:ok, adapter} <- resolve_adapter_for_provider(provider),
         true <- function_exported?(adapter, :open_dm_channel, 3) || {:error, :unsupported},
         {:ok, channel} <- adapter.open_dm_channel(bot_user_id, author_id, opts),
         channel_id when is_binary(channel_id) <- channel["id"] || {:error, :missing_channel_id} do
      {:ok, channel_id}
    end
  end

  defp legacy_open_dm_channel(_author_id, _details), do: {:error, :missing_connection_details}

  @doc "Resolves ZAQ roles for a message author by username. Returns `{:ok, roles | nil}`."
  def resolve_roles(%{author_name: nil}), do: {:ok, nil}

  def resolve_roles(%{author_name: author_name}) do
    accounts = accounts_module()
    permissions = permissions_module()

    role_ids =
      case accounts.get_user_by_username(author_name) do
        nil -> nil
        user -> permissions.list_accessible_role_ids(user)
      end

    {:ok, role_ids}
  end

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  defp unclassified_message_without_reply_context?(
         %Chat.Incoming{
           external_reply_to_id: nil,
           reply_context: nil,
           channel_meta: channel_meta
         },
         %Incoming{routing_context: %{conversation_type: nil}}
       ) do
    case channel_meta do
      %Chat.ChannelMeta{adapter_name: adapter} -> is_nil(adapter)
      _ -> true
    end
  end

  defp unclassified_message_without_reply_context?(_incoming, _normalized), do: false

  defp handle_subscribed_message(config, thread, incoming, patterns, normalized \\ nil)

  defp handle_subscribed_message(
         _config,
         _thread,
         %Chat.Incoming{metadata: %{history: true}},
         _patterns,
         _normalized
       ),
       do: :ok

  defp handle_subscribed_message(
         config,
         thread,
         %Chat.Incoming{} = incoming,
         patterns,
         normalized
       ) do
    post = %{
      root_id: incoming.external_thread_id,
      user_id: incoming.author && incoming.author.user_id,
      message: incoming.text
    }

    hooks_module().dispatch_sync(:reply_received, post, %{})

    cond do
      incoming.channel_meta.adapter_name == :mattermost and not thread_reply?(incoming) ->
        capture_unaddressed_message(config, thread, incoming, normalized)

      incoming.channel_meta.is_dm and not reply_to_bot?(incoming, config) ->
        capture_unaddressed_message(config, thread, incoming, normalized)

      true ->
        handle_unaddressed_message(config, thread, incoming, patterns, normalized)
    end
  end

  defp handle_unaddressed_message(
         config,
         thread,
         %Chat.Incoming{} = incoming,
         patterns,
         normalized \\ nil
       ) do
    cond do
      incoming.author && incoming.author.is_me ->
        :ok

      incoming.channel_meta.is_dm ->
        handle_message_event(config, thread, incoming, normalized)

      message_eligible?(config, thread, incoming, patterns) ->
        handle_message_event(config, thread, incoming, normalized)

      true ->
        capture_unaddressed_message(config, thread, incoming, normalized)
    end
  end

  # One decision keeps overlapping patterns from repeating response processing.
  defp message_eligible?(config, thread, incoming, patterns) do
    text = incoming.text || ""

    reply_to_bot?(incoming, config) or
      textual_mention?(patterns.mention, text) or
      non_dm_thread_reply_for_bot?(config, thread, incoming) or
      (not thread_reply?(incoming) and
         (incoming.was_mentioned or structured_bot_mention?(config, incoming) or
            Enum.any?(patterns.configured, &Regex.match?(&1, text))))
  end

  defp capture_unaddressed_message(config, thread, %Chat.Incoming{} = incoming, normalized) do
    msg =
      normalized ||
        to_internal(incoming, %{
          provider: thread.adapter_name,
          id: Map.get(config, :id) || Map.get(config, "id")
        })

    receive_message(msg,
      channel_config_id: Map.get(config, :id) || Map.get(config, "id"),
      node_router: node_router_module()
    )
  end

  # Chat's supplied mention name can differ from the configured bot name.
  defp response_patterns(config, bot_name) do
    %{
      mention: bot_mention_pattern(bot_name),
      configured: Enum.map(normalized_message_patterns(config), &Regex.compile!/1)
    }
  end

  defp bot_mention_pattern(bot_name) when is_binary(bot_name) do
    if String.trim(bot_name) != "" do
      ~r/(^|\s)@#{Regex.escape(bot_name)}\b/i
    end
  end

  defp bot_mention_pattern(_), do: nil

  defp textual_mention?(pattern, text) do
    not is_nil(pattern) and is_binary(text) and Regex.match?(pattern, text)
  end

  defp reply_to_bot?(
         %Chat.Incoming{
           author: %Chat.Author{user_id: sender_id},
           channel_meta: %{adapter_name: adapter_name},
           external_reply_to_id: target_id,
           reply_context: %Chat.ReplyContext{
             external_message_id: context_id,
             author: %Chat.Author{user_id: author_id}
           }
         },
         config
       )
       when not is_nil(adapter_name) do
    with {:ok, ^adapter_name} <- provider_atom_from_config(config),
         bot_id when is_binary(bot_id) <-
           normalize_reply_id(Settings.jido_chat_bot_user_id(config)),
         sender_id when is_binary(sender_id) <- normalize_reply_id(sender_id),
         target_id when is_binary(target_id) <- normalize_reply_id(target_id),
         ^target_id <- normalize_reply_id(context_id),
         ^bot_id <- normalize_reply_id(author_id) do
      true
    else
      _ -> false
    end
  end

  defp reply_to_bot?(_incoming, _config), do: false

  # Accept provider ID representations without coercing arbitrary values or repairing IDs.
  defp normalize_reply_id(id) when is_integer(id), do: Integer.to_string(id)

  defp normalize_reply_id(id) when is_binary(id) and id != "" do
    if String.valid?(id) and String.trim(id) == id, do: id
  end

  defp normalize_reply_id(_id), do: nil

  defp non_dm_thread_reply_for_bot?(config, thread, %Chat.Incoming{} = incoming) do
    not incoming.channel_meta.is_dm and thread_reply?(incoming) and
      (explicit_bot_mention?(config, incoming) or thread_root_authored_by_bot?(config, thread))
  end

  defp explicit_bot_mention?(config, %Chat.Incoming{} = incoming) do
    bot_name = Settings.jido_chat_bot_name(config)
    bot_user_id = Settings.jido_chat_bot_user_id(config)

    structured_bot_mention?(config, incoming) or
      textual_mention?(bot_mention_pattern(bot_name), incoming.text) or
      (incoming.was_mentioned and is_nil(bot_name) and is_nil(bot_user_id))
  end

  defp structured_bot_mention?(config, %Chat.Incoming{} = incoming) do
    bot_user_id = Settings.jido_chat_bot_user_id(config)
    bot_name = Settings.jido_chat_bot_name(config)

    Enum.any?(incoming.mentions, fn mention ->
      mention.is_self or
        (present_reference?(bot_user_id) and mention.user_id == bot_user_id) or
        (is_binary(bot_name) and bot_name != "" and mention.username == bot_name)
    end)
  end

  defp thread_root_authored_by_bot?(config, %Thread{} = thread) do
    bot_user_id = Settings.jido_chat_bot_user_id(config)
    root_id = thread.external_thread_id

    with true <- is_binary(bot_user_id) and bot_user_id != "",
         true <- is_binary(root_id) and root_id != "",
         adapter when is_atom(adapter) <- thread.adapter,
         true <- function_exported?(adapter, :fetch_message, 3),
         {:ok, root_message} <-
           adapter.fetch_message(
             thread.external_room_id,
             root_id,
             AdapterOptions.build(config_value(config, :provider), config)
           ),
         author_id when not is_nil(author_id) <- message_author_id(root_message) do
      to_string(author_id) == bot_user_id
    else
      _ -> false
    end
  end

  defp message_author_id(%{author: %{user_id: user_id}}), do: user_id
  defp message_author_id(%{"author" => %{"user_id" => user_id}}), do: user_id
  defp message_author_id(%{user_id: user_id}), do: user_id
  defp message_author_id(%{"user_id" => user_id}), do: user_id
  defp message_author_id(%{raw: raw}) when is_map(raw), do: message_author_id(raw)
  defp message_author_id(%{"raw" => raw}) when is_map(raw), do: message_author_id(raw)
  defp message_author_id(_message), do: nil

  defp handle_message_event(
         _config,
         _thread,
         %Chat.Incoming{author: %{is_me: true}},
         _normalized
       ),
       do: :ok

  defp handle_message_event(config, thread, %Chat.Incoming{} = incoming, normalized) do
    if Settings.jido_chat_room_reply_policy(config) == :mention_required and
         not incoming.channel_meta.is_dm and not incoming.was_mentioned do
      capture_unaddressed_message(config, thread, incoming, normalized)
    else
      route_message_event(config, thread, incoming, normalized)
    end
  end

  # History may be delivered even when synchronization was disabled. It must
  # never enter the live request pipeline and produce unsolicited replies.
  defp route_message_event(
         _config,
         _thread,
         %Chat.Incoming{metadata: %{history: true}},
         _normalized
       ),
       do: :ok

  defp route_message_event(config, thread, incoming, normalized) do
    bot_id = normalize_reply_id(Settings.jido_chat_bot_user_id(config))

    if is_binary(bot_id) and
         normalize_reply_id(incoming.author && incoming.author.user_id) == bot_id do
      :ok
    else
      msg =
        normalized ||
          to_internal(incoming, %{
            provider: thread.adapter_name,
            id: Map.get(config, :id) || Map.get(config, "id")
          })

      with {:ok, role_ids} <- resolve_roles(msg),
           :ok <-
             normalize_pipeline_result(
               route_incoming_message(
                 msg,
                 [role_ids: role_ids],
                 actor_from_incoming(msg),
                 channel_config_id: Map.get(config, :id) || Map.get(config, "id"),
                 retrieval_channel_id:
                   RetrievalChannel.id_by_config_and_channel(config, msg.channel_id),
                 node_router: node_router_module()
               )
             ) do
        :telemetry.execute([:zaq, :chat_bridge, :message, :processed], %{count: 1}, %{
          provider: msg.provider
        })

        :ok
      else
        {:error, reason} ->
          :telemetry.execute([:zaq, :chat_bridge, :message, :failed], %{count: 1}, %{
            provider: msg.provider,
            reason: inspect(reason)
          })

          Logger.error(
            "[JidoChatBridge] Failed to process message " <>
              "channel=#{msg.channel_id} provider=#{msg.provider} reason=#{inspect(reason)}"
          )

          {:error, reason}
      end
    end
  end

  defp build_thread(%Chat.Incoming{} = incoming, config) do
    thread_id = incoming.external_thread_id || incoming.external_room_id

    adapter_name =
      case incoming.channel_meta do
        %{adapter_name: name} when not is_nil(name) -> name
        _ -> Map.get(config, :provider, :mattermost)
      end

    adapter =
      adapter_name
      |> adapter_for()
      |> case do
        {:ok, mod} -> mod
        _ -> nil
      end

    Thread.new(%{
      id: "#{incoming.external_room_id}:#{thread_id}",
      adapter_name: provider_to_atom(adapter_name),
      adapter: adapter,
      external_room_id: incoming.external_room_id,
      external_thread_id: incoming.external_thread_id,
      metadata: %{url: config.url, token: config.token}
    })
  end

  @doc "Returns `{:ok, adapter_module}` for a provider atom/string, or `{:error, :unsupported_provider}`."
  def adapter_for(provider, opts \\ []) do
    provider_key = if is_atom(provider), do: provider, else: provider_to_atom(provider)

    case provider_key do
      nil ->
        {:error, :unsupported_provider}

      key ->
        case Zaq.Config.get(:zaq, :channels, %{}, opts) |> get_in([key, :adapter]) do
          nil -> {:error, :unsupported_provider}
          adapter -> {:ok, adapter}
        end
    end
  end

  defp handler_opts(_config), do: %{}

  @doc "Builds the `{state_spec, listener_specs}` tuple for starting a bridge runtime."
  def runtime_specs(config, bridge_id, runtime_opts \\ []) do
    state_spec =
      case state_child_spec(config, bridge_id) do
        {:ok, spec} -> spec
        {:error, _reason} -> nil
      end

    listeners =
      case listener_specs(config, bridge_id, runtime_opts) do
        {:ok, specs} -> specs
        {:error, _} -> []
      end

    {state_spec, listeners}
  end

  defp thread_bridge_id(channel_id, thread_id), do: "#{channel_id}_#{thread_id}"

  defp ensure_runtime_started(config, bridge_id, runtime_opts) do
    with {:ok, config} <- ConnectorRuntime.current_config(config) do
      refresh_or_start_runtime(config, bridge_id, runtime_opts)
    end
  end

  defp refresh_or_start_runtime(config, bridge_id, runtime_opts) do
    case supervisor_module().lookup_state_pid(bridge_id) do
      {:ok, state_pid} ->
        case state_module().refresh_config(state_pid, config) do
          :ok -> :ok
          {:error, _reason} -> restart_runtime_for_bridge_id(config, bridge_id, runtime_opts)
        end

      {:error, :not_running} ->
        start_runtime_for_bridge_id(config, bridge_id, runtime_opts)
    end
  end

  defp start_runtime_for_bridge_id(config, bridge_id, runtime_opts) do
    with {:ok, state_spec} <- state_child_spec(config, bridge_id),
         {:ok, listeners} <- listener_specs(config, bridge_id, runtime_opts),
         {:ok, _runtime} <-
           supervisor_module().start_runtime(
             bridge_id,
             state_spec,
             listeners
           ) do
      :ok
    else
      {:error, :already_running} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp restart_runtime_for_bridge_id(config, bridge_id, runtime_opts) do
    case supervisor_module().stop_bridge_runtime(config, bridge_id) do
      :ok -> start_runtime_for_bridge_id(config, bridge_id, runtime_opts)
      {:error, :not_running} -> start_runtime_for_bridge_id(config, bridge_id, runtime_opts)
      {:error, reason} -> {:error, reason}
    end
  end

  defp refresh_runtime(config) do
    case supervisor_module().lookup_state_pid(runtime_bridge_id(config)) do
      {:ok, state_pid} -> state_module().refresh_config(state_pid, config)
      {:error, :not_running} -> start_runtime(config)
    end
  end

  defp state_module do
    Application.get_env(:zaq, __MODULE__, [])
    |> Keyword.get(:state_module, State)
  end

  defp restart_runtime(config) do
    Bridge.restart_runtime(__MODULE__, config)
  end

  defp state_child_spec(config, bridge_id) do
    with {:ok, provider} <- provider_atom_from_config(config) do
      {:ok,
       %{
         id: {State, bridge_id},
         start:
           {State, :start_link,
            [
              [
                bridge_id: bridge_id,
                config: config,
                provider: provider,
                handler_opts: handler_opts(config)
              ]
            ]},
         restart: :permanent,
         type: :worker
       }}
    end
  end

  defp listener_specs(config, bridge_id, runtime_opts) do
    with {:ok, adapter} <- adapter_for(config.provider),
         true <- ingress_starts_listener?(ingress_mode_for(config.provider)),
         {:ok, specs} <-
           build_listener_specs(adapter, config, bridge_id, runtime_opts) do
      # Existing listeners stay stopped after terminal failures such as invalid
      # credentials. Linked-device adapters own their transport recovery policy.
      if ingress_mode_for(config.provider) == :linked_device do
        {:ok, specs}
      else
        {:ok, Enum.map(specs, &Elixir.Supervisor.child_spec(&1, restart: :temporary))}
      end
    else
      false -> {:ok, []}
      {:error, reason} -> {:error, reason}
    end
  end

  defp build_listener_specs(adapter, config, bridge_id, runtime_opts) do
    opts = listener_opts(config, bridge_id, runtime_opts)

    with {:ok, opts} <- prepare_listener_opts(config, opts, adapter) do
      adapter.listener_child_specs(bridge_id, opts)
    end
  end

  defp prepare_listener_opts(config, opts, adapter) do
    opts =
      opts
      |> Keyword.put(:adapter_options, adapter_options(config.provider))
      |> Keyword.put(:connection_options, Map.get(config, :authentication_connection_options))

    with {:ok, storage_opts} <- storage_options(config) do
      Adapter.prepare_connection(adapter, Keyword.merge(opts, storage_opts))
    end
  end

  defp storage_options(config) do
    case Settings.storage_mode(config) do
      {:ok, nil} -> {:ok, []}
      {:ok, mode} -> {:ok, [storage_mode: mode]}
      {:error, _} = error -> error
    end
  end

  defp adapter_runtime_opts(provider_config),
    do: [adapter_options: Map.get(provider_config, :adapter_options, [])]

  defp adapter_options(provider),
    do: (Bridge.provider_config(provider) || %{}) |> Map.get(:adapter_options, [])

  defp listener_opts(config, bridge_id, runtime_opts) do
    channel_ids =
      Keyword.get_lazy(runtime_opts, :channel_ids, fn -> load_active_channel_ids(config) end)

    ingress_mode = ingress_mode_for(config.provider)

    default_ingress = %{"mode" => Atom.to_string(ingress_mode)}
    configured_ingress = Settings.jido_chat_setting(config, "ingress", %{})

    ingress =
      if is_map(configured_ingress),
        do: Map.merge(default_ingress, configured_ingress),
        else: default_ingress

    AdapterOptions.build(config.provider, config) ++
      [
        bot_user_id: Settings.jido_chat_bot_user_id(config),
        bot_name: Settings.jido_chat_bot_name(config),
        channel_ids: channel_ids,
        bridge_id: bridge_id,
        ingress: ingress,
        sink_mfa: sink_mfa_for(config),
        sink_opts: [transport: ingress_mode, bridge_id: bridge_id]
      ]
  end

  # Private requests receive only connector scope, not runtime credentials.
  @spec storage_sink(map()) :: tuple()
  defp storage_sink(config),
    do: {__MODULE__, :from_listener, [Map.take(config, [:id, :provider]), make_ref()]}

  defp sink_mfa_for(config) do
    if ingress_mode_for(config.provider) == :linked_device,
      do: {__MODULE__, :from_listener, [config, make_ref()]},
      else: {__MODULE__, :from_listener, [config]}
  end

  # The lifecycle handler compares the adapter's opaque identity, not provider state.
  @spec connection_profile(map()) :: {:ok, term()} | {:error, term()}
  defp connection_profile(%{id: id, provider: provider} = config)
       when is_integer(id) and id > 0 do
    with {:ok, adapter} <- adapter_for(provider),
         true <-
           (Code.ensure_loaded?(adapter) and function_exported?(adapter, :connection_identity, 1)) ||
             {:error, :unsupported},
         :ok <- Settings.validate_storage_mode(config),
         {:ok, binding} <- profile_binding(config) do
      Adapter.connection_identity(adapter, binding)
    end
  end

  defp connection_profile(_), do: {:error, :invalid_connector}

  @doc "Resolves adapter-owned delivery options for the selected connector."
  @impl Zaq.Channels.Bridge
  def resolve_connection_details(config, details) do
    details =
      if config.provider in [:whatsapp, "whatsapp"] do
        Map.drop(details, [
          :profile,
          :storage,
          :storage_root,
          :conn,
          :connection,
          :storage_mode,
          :volatile_namespaces,
          :sink_mfa
        ])
      else
        details
      end

    with {:ok, adapter} <- adapter_for(config.provider),
         true <-
           Code.ensure_loaded?(adapter) and function_exported?(adapter, :connection_options, 2),
         {:ok, storage_opts} <- storage_options(config),
         {:ok, binding} <- profile_binding(config),
         {:ok, opts} <-
           Adapter.connection_options(
             adapter,
             binding,
             Keyword.merge([sink_mfa: storage_sink(config)] ++ Map.to_list(details), storage_opts)
           ) do
      Map.merge(details, Map.new(opts))
    else
      _ -> details
    end
  end

  defp profile_binding(config, provision? \\ true) do
    settings = Map.get(config, :settings) || %{}
    credential_id = settings["credential_document_id"] || settings[:credential_document_id]

    cond do
      is_integer(credential_id) ->
        {:ok, %{channel_config_id: config.id, credential_id: credential_id}}

      provision? ->
        dispatch_storage(config, %{op: :bind, channel_config_id: config.id})

      true ->
        {:error, :invalid_binding}
    end
  end

  defp ingress_mode_for(provider) do
    provider_key = provider_to_atom(provider)

    Application.get_env(:zaq, :channels, %{})
    |> get_in([provider_key, :ingress_mode])
    |> Kernel.||(:websocket)
  end

  defp ingress_starts_listener?(mode),
    do: mode in [:websocket, :gateway, :polling, :linked_device]

  defp listener_runtime_status(config, mode) do
    bridge_id = runtime_bridge_id(config)

    case supervisor_module().lookup_runtime(bridge_id) do
      {:ok, %{listener_pids: listener_pids, state_pid: state_pid}} ->
        alive_listener_count = Enum.count(listener_pids, &Process.alive?/1)
        state_alive = is_pid(state_pid) and Process.alive?(state_pid)
        recorded_status = listener_recorded_status(state_pid)

        auth_status =
          if mode == :linked_device,
            do: nil,
            else: ListenerStatus.query_listener_pids(listener_pids)

        {:ok,
         listener_status_payload(recorded_status, auth_status, mode, %{
           bridge_id: bridge_id,
           state_pid: inspect(state_pid),
           state_alive: state_alive,
           listeners_total: length(listener_pids),
           listeners_alive: alive_listener_count
         })}

      {:error, :not_running} when mode == :linked_device ->
        {:ok, listener_status_payload(nil, nil, mode, %{})}

      {:error, :not_running} ->
        {:ok,
         %{
           status: :error,
           mode: Atom.to_string(mode),
           summary: "Ingress runtime is not running",
           reason: :not_running,
           details: %{bridge_id: bridge_id}
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Reports host-observed runtime loss when no adapter status is available."
  @spec stopped_listener_status(String.t()) :: map()
  def stopped_listener_status(mode) do
    ListenerStatus.from_exit_reason(:not_running)
    |> Map.merge(%{mode: mode, phase: :disconnected, qr: nil, attempt_id: nil, expires_at: nil})
  end

  defp listener_status_payload(%{mode: "linked_device"} = recorded, _, :linked_device, _),
    do: recorded

  defp listener_status_payload(_, _, :linked_device, _),
    do: stopped_listener_status("linked_device")

  defp listener_status_payload(%{status: status} = recorded_status, _auth_status, mode, details)
       when status in [:error, "error"] do
    recorded_status
    |> Map.put_new(:mode, Atom.to_string(mode))
    |> Map.update(:details, Map.take(details, [:bridge_id]), fn recorded_details ->
      recorded_details
      |> status_details_map()
      |> Map.put_new(:bridge_id, details.bridge_id)
    end)
  end

  defp listener_status_payload(
         %{"status" => status} = recorded_status,
         _auth_status,
         mode,
         details
       )
       when status in [:error, "error"] do
    recorded_status
    |> Map.put_new(:mode, Atom.to_string(mode))
    |> Map.update(:details, Map.take(details, [:bridge_id]), fn recorded_details ->
      recorded_details
      |> status_details_map()
      |> Map.put_new(:bridge_id, details.bridge_id)
    end)
  end

  defp listener_status_payload(_recorded_status, auth_status, mode, details)
       when is_map(auth_status) do
    auth_status
    |> Map.put_new(:mode, Atom.to_string(mode))
    |> Map.update(:details, Map.take(details, [:bridge_id]), fn recorded_details ->
      recorded_details
      |> status_details_map()
      |> Map.put_new(:bridge_id, details.bridge_id)
    end)
  end

  defp listener_status_payload(recorded_status, _auth_status, mode, details)
       when is_map(recorded_status) do
    recorded_status
    |> Map.put_new(:mode, Atom.to_string(mode))
    |> Map.update(:details, Map.take(details, [:bridge_id]), fn recorded_details ->
      recorded_details
      |> status_details_map()
      |> Map.put_new(:bridge_id, details.bridge_id)
    end)
  end

  defp listener_status_payload(
         _recorded_status,
         _auth_status,
         mode,
         %{state_alive: false, listeners_alive: 0} = details
       ) do
    %{
      status: :error,
      mode: Atom.to_string(mode),
      summary: "Ingress runtime exists but no process is alive",
      reason: :runtime_not_alive,
      details: Map.take(details, [:bridge_id])
    }
  end

  defp listener_status_payload(_recorded_status, _auth_status, mode, details) do
    %{
      status: :pending,
      mode: Atom.to_string(mode),
      summary: "Ingress listener is connecting and authenticating",
      details: details
    }
  end

  defp listener_recorded_status(state_pid) when is_pid(state_pid) do
    state_module().ingress_status(state_pid)
  catch
    :exit, _ -> nil
  end

  defp listener_recorded_status(_state_pid), do: nil

  defp status_details_map(details) when is_map(details), do: details
  defp status_details_map(details), do: %{details: details}

  defp webhook_ingress_status(config) do
    case list_ingress_subscriptions(config, %{}) do
      {:ok, subscriptions} when is_list(subscriptions) and subscriptions != [] ->
        {:ok,
         %{
           status: :ok,
           mode: "webhook",
           summary: "Webhook ingress subscription is configured",
           details: %{subscriptions: subscriptions, count: length(subscriptions)}
         }}

      {:ok, []} ->
        {:ok,
         %{
           status: :warning,
           mode: "webhook",
           summary: "Webhook ingress subscription is not configured",
           reason: :not_configured,
           details: %{subscriptions: [], count: 0}
         }}

      {:error, :unsupported} ->
        {:ok,
         %{
           status: :unsupported,
           mode: "webhook",
           summary: "Adapter does not support webhook ingress subscription listing"
         }}

      {:error, reason} ->
        {:ok,
         %{
           status: :error,
           mode: "webhook",
           summary: "Webhook ingress status check failed",
           reason: reason
         }}

      other ->
        {:ok,
         %{
           status: :error,
           mode: "webhook",
           summary: "Webhook ingress status returned unexpected payload",
           reason: {:unexpected_result, other}
         }}
    end
  end

  defp ingress_subscription_opts(config, params) do
    bridge_id = runtime_bridge_id(config)
    ingress = normalized_ingress(config)
    token = normalized_subscription_token(config)

    AdapterOptions.build(config.provider, %{url: config.url, token: token}) ++
      [
        bridge_id: bridge_id,
        bridge_config: %{credentials: %{token: token}},
        settings: %{"ingress" => ingress},
        ingress: ingress,
        target_url:
          Map.get(params, :target_url) || Map.get(params, "target_url") ||
            webhook_target_url(config)
      ]
  end

  defp normalized_subscription_token(config) do
    token = Map.get(config, :token) || Map.get(config, "token")
    EncryptedString.decrypt!(token) || token
  end

  defp webhook_target_url(config) do
    case Map.get(config, :id) || Map.get(config, "id") do
      id when is_integer(id) and id > 0 ->
        WebhookUrl.build(:conversation, config.provider, id)

      _ ->
        WebhookUrl.build(:conversation, config.provider)
    end
  end

  defp resolve_subscription_id(config, params) do
    explicit = Map.get(params, :subscription_id) || Map.get(params, "subscription_id")

    if is_binary(explicit) and explicit != "" do
      {:ok, explicit}
    else
      with {:ok, subscriptions} <- list_ingress_subscriptions(config, params),
           %{} = subscription <- List.first(subscriptions),
           id when is_binary(id) and id != "" <-
             Map.get(subscription, :subscription_id) || Map.get(subscription, "subscription_id") do
        {:ok, id}
      else
        {:error, reason} -> {:error, reason}
        _ -> {:error, :missing_subscription_id}
      end
    end
  end

  defp ensure_webhook_mode(config) do
    if ingress_mode_for(config.provider) == :webhook, do: :ok, else: {:error, :unsupported}
  end

  defp ensure_ingress_on_enabled(config) do
    if ingress_mode_for(config.provider) == :webhook do
      case ensure_ingress_subscription(config, %{}) do
        {:ok, _result} -> :ok
        {:error, reason} -> {:error, {:ingress_ensure_failed, reason}}
      end
    else
      :ok
    end
  end

  defp teardown_ingress_on_disabled(before_config, after_config) do
    if ingress_mode_for(before_config.provider) == :webhook do
      case delete_ingress_subscription(after_config, %{}) do
        {:ok, _result} -> :ok
        {:error, reason} -> {:error, reason}
      end
    else
      :ok
    end
  end

  defp accumulate_capability(
         acc,
         capability,
         normalized_capabilities,
         adapter_capabilities,
         declared_capabilities,
         ingress_mode,
         adapter
       ) do
    case capability_value(
           capability,
           normalized_capabilities,
           adapter_capabilities,
           declared_capabilities,
           ingress_mode,
           adapter
         ) do
      nil -> acc
      value -> Map.put(acc, capability, value)
    end
  end

  defp capability_value(
         :mode,
         _normalized_capabilities,
         _adapter_capabilities,
         _declared_capabilities,
         ingress_mode,
         _adapter
       ),
       do: ingress_mode |> Atom.to_string()

  defp capability_value(
         :edit_messages,
         _normalized_capabilities,
         adapter_capabilities,
         declared_capabilities,
         _ingress_mode,
         adapter
       ) do
    if function_exported?(adapter, :edit_message, 4) do
      true
    else
      # `edit_messages` is a ZAQ BO diagnostic capability, not part of
      # `Jido.Chat.Capabilities`; keep this local bridge drift explicit.
      raw_capability_value(:edit_messages, declared_capabilities) ||
        raw_capability_value(:edit_message, declared_capabilities) ||
        raw_capability_value(:edit_message, adapter_capabilities)
    end
  end

  defp capability_value(
         capability,
         normalized_capabilities,
         adapter_capabilities,
         _declared_capabilities,
         _ingress_mode,
         _adapter
       ) do
    if capability in normalized_capabilities do
      public_capability_value(capability, adapter_capabilities) || true
    end
  end

  defp public_capability_value(capability, adapter_capabilities) do
    capability
    |> public_capability_keys()
    |> Enum.map(&raw_capability_value(&1, adapter_capabilities))
    |> best_capability_value()
  end

  defp public_capability_keys(:file), do: [:file, :send_file, :post_message]
  defp public_capability_keys(:image), do: [:image, :send_file, :post_message]
  defp public_capability_keys(:audio), do: [:audio, :send_file, :post_message]
  defp public_capability_keys(:video), do: [:video, :send_file, :post_message]
  defp public_capability_keys(:streaming), do: [:streaming, :stream]
  defp public_capability_keys(:reactions), do: [:reactions, :add_reaction, :remove_reaction]
  defp public_capability_keys(:threads), do: [:threads, :open_thread, :list_threads]
  defp public_capability_keys(:typing), do: [:typing, :start_typing]
  defp public_capability_keys(capability), do: [capability]

  defp best_capability_value(values) do
    cond do
      :native in values -> :native
      :fallback in values -> :fallback
      true in values -> true
      true -> nil
    end
  end

  defp raw_capability_value(capability, raw_capabilities) when is_map(raw_capabilities) do
    raw_capabilities
    |> Map.get(capability, Map.get(raw_capabilities, to_string(capability)))
    |> normalize_raw_capability_value()
  end

  defp raw_capability_value(_capability, _raw_capabilities), do: nil

  defp normalize_raw_capability_value(value) when value in [true, :native, :fallback], do: value

  defp normalize_raw_capability_value(value)
       when value in [false, nil, :unsupported, "unsupported"],
       do: nil

  defp normalize_raw_capability_value(value), do: value

  defp declared_adapter_capabilities(adapter) do
    if function_exported?(adapter, :capabilities, 0) do
      adapter.capabilities()
    else
      Adapter.capabilities(adapter)
    end
  end

  defp load_active_channel_ids(config) do
    case RetrievalChannel.list_active_by_config(config.id) |> Enum.map(& &1.channel_id) do
      [] -> :all
      ids -> ids
    end
  end

  defp runtime_restart_required?(before_config, after_config) do
    startup_fingerprint(before_config) != startup_fingerprint(after_config) or
      listener_fingerprint(before_config) != listener_fingerprint(after_config)
  end

  defp runtime_refresh_required?(before_config, after_config) do
    refresh_fingerprint(before_config) != refresh_fingerprint(after_config)
  end

  defp startup_fingerprint(config) do
    %{
      provider: Map.get(config, :provider) || Map.get(config, "provider"),
      url: Map.get(config, :url) || Map.get(config, "url"),
      token: Map.get(config, :token) || Map.get(config, "token"),
      storage_mode: Settings.storage_mode(config)
    }
  end

  defp listener_fingerprint(config) do
    %{
      bot_name: Settings.jido_chat_bot_name(config),
      bot_user_id: Settings.jido_chat_bot_user_id(config),
      ingress: normalized_ingress(config)
    }
  end

  defp refresh_fingerprint(config) do
    %{
      bot_name: Settings.jido_chat_bot_name(config),
      room_reply_policy: Settings.jido_chat_room_reply_policy(config),
      message_patterns: normalized_message_patterns(config)
    }
  end

  defp normalized_ingress(config) do
    case Settings.jido_chat_setting(config, "ingress", %{}) do
      ingress when is_map(ingress) -> ingress
      _ -> %{}
    end
  end

  defp normalized_message_patterns(config) do
    config
    |> Settings.jido_chat_setting("message_patterns", [])
    |> Enum.filter(&is_binary/1)
  end

  def provider_to_atom(provider) when is_atom(provider), do: provider

  def provider_to_atom(provider) when is_binary(provider) do
    String.to_existing_atom(provider)
  rescue
    ArgumentError -> nil
  end

  def provider_atom_from_config(config) when is_map(config) do
    case Map.get(config, :provider_atom) do
      provider when is_atom(provider) and not is_nil(provider) ->
        {:ok, provider}

      _ ->
        provider = Map.get(config, :provider) || Map.get(config, "provider")

        case resolve_provider_atom(provider) do
          {:ok, provider_atom} -> {:ok, provider_atom}
          :error -> {:error, :missing_provider_atom}
        end
    end
  end

  defp ensure_provider_atom(config) when is_map(config) do
    case provider_atom_from_config(config) do
      {:ok, provider_atom} -> {:ok, Map.put(config, :provider_atom, provider_atom)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp resolve_provider_atom(provider) when is_atom(provider), do: {:ok, provider}

  defp resolve_provider_atom(provider) when is_binary(provider) do
    channels = Application.get_env(:zaq, :channels, %{})

    Enum.find(Map.keys(channels), fn key -> Atom.to_string(key) == provider end)
    |> case do
      nil -> :error
      key -> {:ok, key}
    end
  end

  defp resolve_provider_atom(_provider), do: :error

  defp normalize_pipeline_result(result)

  defp normalize_pipeline_result(:ok), do: :ok
  defp normalize_pipeline_result(%Outgoing{}), do: :ok
  defp normalize_pipeline_result({:ok, _}), do: :ok
  defp normalize_pipeline_result({:error, _} = error), do: error

  defp provider_context(config) when is_map(config) do
    provider = config_value(config, :provider)
    config_id = config_value(config, :id)
    {provider, config_id && to_string(config_id)}
  end

  defp provider_context(provider), do: {provider, nil}

  defp media_records(media, provider, channel_config_id, message_id, author_id, channel_id)
       when is_list(media) do
    media
    |> Enum.with_index(1)
    |> Enum.map(fn {item, index} ->
      item
      |> Media.normalize()
      |> media_record(provider, channel_config_id, message_id, author_id, channel_id, index)
    end)
  end

  defp media_records(_media, _provider, _channel_config_id, _message_id, _author_id, _channel_id),
    do: []

  defp media_record(
         %Media{} = media,
         provider,
         channel_config_id,
         message_id,
         author_id,
         channel_id,
         index
       ) do
    source_id = media_source_id(media, message_id, index)

    attributes =
      %{
        "source_type" => "communication_media",
        "provider" => to_string(provider),
        "source_id" => source_id,
        "media_kind" => to_string(media.kind)
      }
      |> maybe_put_channel_config_id(channel_config_id)
      |> maybe_put_source_scope(author_id, channel_id, message_id)

    attrs = %{
      "name" => media.filename || "attachment-#{index}",
      "mime_type" => media.media_type,
      "media_kind" => to_string(media.kind),
      "size" => media.size_bytes,
      "channel_config_id" => channel_config_id,
      "source_author_id" => author_id,
      "source_channel_id" => channel_id,
      "source_message_id" => message_id
    }

    {:ok, handle} = CommunicationMedia.issue(provider, source_id, attrs)

    %Record{
      id: source_id,
      kind: :file,
      name: media.filename || "attachment-#{index}",
      mime_type: media.media_type,
      size: media.size_bytes,
      attributes:
        Map.put(
          attributes,
          "materialization_source",
          CommunicationMedia.source_metadata(provider, source_id, attrs)
        ),
      materialization_handle: handle
    }
  end

  defp media_source_id(%Media{metadata: metadata, url: url}, message_id, index) do
    metadata = if is_map(metadata), do: metadata, else: %{}

    source_id =
      metadata[:file_id] || metadata["file_id"] || metadata[:id] || metadata["id"] || url ||
        "#{message_id || "message"}:media:#{index}"

    to_string(source_id)
  end

  defp maybe_put_channel_config_id(attributes, nil), do: attributes

  defp maybe_put_channel_config_id(attributes, channel_config_id),
    do: Map.put(attributes, "channel_config_id", to_string(channel_config_id))

  defp maybe_put_source_scope(attributes, author_id, channel_id, message_id) do
    attributes
    |> maybe_put_source_scope_value("source_author_id", author_id)
    |> maybe_put_source_scope_value("source_channel_id", channel_id)
    |> maybe_put_source_scope_value("source_message_id", message_id)
  end

  defp maybe_put_source_scope_value(attributes, _key, value) when value in [nil, ""],
    do: attributes

  defp maybe_put_source_scope_value(attributes, key, value),
    do: Map.put(attributes, key, to_string(value))

  defp enforce_media_size(size, max_bytes) when is_integer(size) and size > max_bytes,
    do: {:error, :media_too_large}

  defp enforce_media_size(size, _max_bytes) when is_integer(size) and size >= 0, do: :ok
  defp enforce_media_size(_size, _max_bytes), do: {:error, :unknown_media_size}

  defp max_media_bytes(opts) do
    case Zaq.Config.get(:zaq, :message_trace_artifact_max_bytes, 100 * 1024 * 1024, opts) do
      max_bytes when is_integer(max_bytes) and max_bytes > 0 -> max_bytes
      _ -> 100 * 1024 * 1024
    end
  end

  defp media_opts(details) do
    Enum.reduce(details, [], fn
      {key, _value}, opts when key in [:config, :config_opts] -> opts
      {key, value}, opts when is_atom(key) and not is_nil(value) -> Keyword.put(opts, key, value)
      _, opts -> opts
    end)
  end

  defp config_opts(%{config_opts: opts}) when is_list(opts), do: opts
  defp config_opts(%{"config_opts" => opts}) when is_list(opts), do: opts
  defp config_opts(%{config: config}) when is_atom(config), do: [config: config]
  defp config_opts(%{"config" => config}) when is_atom(config), do: [config: config]
  defp config_opts(_details), do: []

  defp config_value(config, key), do: Map.get(config, key) || Map.get(config, Atom.to_string(key))

  defp present_reference?(value), do: (is_binary(value) and value != "") or is_integer(value)

  # person is resolved by Engine before routing to the final destination.
  defp actor_from_incoming(%Incoming{} = incoming) do
    %{
      id: incoming.author_id,
      name: incoming.author_name,
      provider: incoming.provider
    }
  end

  defp hooks_module do
    Zaq.Config.get(:zaq, :pipeline_hooks_module, Zaq.Hooks)
  end

  def runtime_chat_module do
    Zaq.Config.get(:zaq, :chat_bridge_chat_module, Chat)
  end

  defp accounts_module do
    Zaq.Config.get(:zaq, :chat_bridge_accounts_module, Zaq.Accounts)
  end

  defp permissions_module do
    Zaq.Config.get(:zaq, :chat_bridge_permissions_module, Zaq.Accounts.Permissions)
  end

  defp node_router_module do
    Zaq.Config.get(:zaq, :chat_bridge_node_router_module, NodeRouter)
  end

  defp supervisor_module do
    Zaq.Config.get(:zaq, :chat_bridge_supervisor_module, Supervisor)
  end

  defp oban_module do
    Zaq.Config.get(:zaq, :chat_bridge_oban_module, Oban)
  end

  defp resolve_adapter_for_provider(provider, opts \\ []) do
    case adapter_for(provider, opts) do
      {:ok, adapter} -> {:ok, adapter}
      {:error, _} -> {:error, {:unsupported_provider, provider}}
    end
  end

  defp normalize_outbound_result(:ok), do: :ok
  defp normalize_outbound_result({:ok, _}), do: :ok
  defp normalize_outbound_result({:error, _} = err), do: err
  defp normalize_outbound_result(other), do: {:error, {:unexpected_response, other}}

  defp maybe_put_user_id(opts, %{user_id: user_id}) when is_binary(user_id),
    do: Keyword.put(opts, :user_id, user_id)

  defp maybe_put_user_id(opts, _), do: opts

  @doc "Returns the string key used to index a thread in the bridge state."
  def thread_key(provider, channel_id, thread_id) do
    provider_name = if is_atom(provider), do: Atom.to_string(provider), else: provider
    "#{provider_name}:#{channel_id}:#{thread_id}"
  end

  @doc "Sends a reply outbound via the provider adapter. Called by the bridge state process."
  def do_send_reply(%Outgoing{} = outgoing, %{url: _url, token: _token} = details) do
    case adapter_for(outgoing.provider) do
      {:ok, adapter_module} ->
        with {:ok, opts} <- adapter_call_opts(outgoing.provider, details) do
          handle_send_with_adapter(outgoing, adapter_module, opts)
        end

      {:error, _reason} ->
        {:error, {:unsupported_provider, outgoing.provider}}
    end
  end

  defp handle_send_with_adapter(%Outgoing{} = outgoing, adapter_module, opts) do
    metadata = outgoing.metadata || %{}

    with {:use_update, message_id} <- send_mode(outgoing, adapter_module),
         {:ok, receipt} <-
           edit_message(
             adapter_module,
             outgoing.channel_id,
             message_id,
             outgoing.body,
             opts,
             %{request_id: metadata[:request_id], metadata: metadata}
           ) do
      {:ok, Map.put(receipt, :confirmation, :confirmed)}
    else
      :create -> create_and_dispatch_reply(outgoing, adapter_module, opts)
      {:error, reason} -> {:error, reason}
    end
  end

  defp send_mode(%Outgoing{} = outgoing, adapter_module) do
    case metadata_message_id(outgoing.metadata) do
      message_id when is_present_message_id(message_id) ->
        if supports_message_updates?(adapter_module), do: {:use_update, message_id}, else: :create

      _ ->
        :create
    end
  end

  defp create_and_dispatch_reply(%Outgoing{} = outgoing, adapter_module, opts) do
    metadata = outgoing.metadata || %{}

    with {:ok, %{message_id: post_id}} <-
           create_message(
             outgoing.provider,
             adapter_module,
             outgoing.channel_id,
             outgoing.thread_id,
             outgoing.body,
             opts,
             metadata
           ) do
      canonical_id = ConversationIdentity.normalize(post_id)
      dispatch_on_reply(outgoing.metadata, canonical_id)
      {:ok, %{confirmation: :confirmed, action: :created, message_id: canonical_id}}
    end
  end

  defp thread_reply?(%Chat.Incoming{external_thread_id: id}) when is_binary(id) and id != "",
    do: true

  defp thread_reply?(_), do: false

  def webhook_request_from_payload(payload, provider) do
    parsed_query = payload |> payload_value(["query", :query]) |> normalize_query()

    %{
      adapter_name: provider,
      method: payload_value(payload, ["method", :method], "POST"),
      path: payload_value(payload, ["path", :path]),
      headers: payload_value(payload, ["headers", :headers], %{}),
      payload: payload_value(payload, ["payload", :payload, "params", :params], %{}),
      query: parsed_query,
      raw: payload_value(payload, ["raw", :raw, "raw_body", :raw_body]),
      metadata: %{}
    }
  end

  defp normalize_query(query) when is_map(query), do: query

  defp normalize_query(query) when is_binary(query) and query != "",
    do: URI.decode_query(query)

  defp normalize_query(_query), do: %{}

  defp payload_value(payload, keys, default \\ nil) when is_map(payload) and is_list(keys) do
    Enum.find_value(keys, default, &Map.get(payload, &1))
  end

  def normalize_webhook_response_payload(%{status: status, headers: headers, body: body}) do
    %{
      status: status || 200,
      headers: headers || %{},
      body: body
    }
  end

  def normalize_webhook_response_payload(_), do: %{status: 200, headers: %{}, body: ""}

  # Dispatches an Oban on_reply job if the metadata requests it.
  # Used by the notification center for reply tracking.
  defp dispatch_on_reply(%{"on_reply" => %{"module" => mod_str, "args" => args}}, post_id) do
    module = String.to_existing_atom(mod_str)
    full_args = if post_id, do: Map.put(args, "post_id", post_id), else: args

    case module.new(full_args) |> oban_module().insert() do
      {:ok, job} ->
        Logger.info("[JidoChatBridge] on_reply job #{job.id} enqueued for #{inspect(mod_str)}")

      {:error, changeset} ->
        Logger.warning(
          "[JidoChatBridge] failed to enqueue on_reply for #{inspect(mod_str)}: #{inspect(changeset.errors)}"
        )
    end
  rescue
    e ->
      Logger.warning(
        "[JidoChatBridge] on_reply dispatch failed for #{inspect(mod_str)}: #{Exception.message(e)}"
      )
  end

  defp dispatch_on_reply(_metadata, _post_id), do: :ok

  defp create_message(
         provider,
         adapter_module,
         channel_id,
         thread_id,
         body,
         opts,
         metadata
       ) do
    effective_thread_id = thread_id || channel_id

    thread =
      Thread.new(%{
        id: "#{channel_id}:#{effective_thread_id}",
        adapter_name: provider_to_atom(provider),
        adapter: adapter_module,
        external_room_id: channel_id,
        external_thread_id: thread_id,
        metadata: Map.new(opts)
      })

    post_body = build_post_body(body, metadata)

    case Chat.Thread.post(thread, post_body, format_delivery_opts(opts, metadata)) do
      {:ok, post} ->
        {:ok,
         %{
           action: :created,
           message_id: post.id
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp edit_message(adapter_module, channel_id, message_id, body, connection_opts, request) do
    metadata = Map.get(request, :metadata, %{})

    opts =
      connection_opts
      |> Keyword.put(:update_intent, Map.get(request, :update_intent))
      |> maybe_put_format_from_metadata(metadata)

    result = adapter_module.edit_message(channel_id, message_id, body, opts)

    case DeliveryResult.normalize_edit(adapter_module, result) do
      :ok ->
        {:ok, %{action: :updated, message_id: ConversationIdentity.normalize(message_id)}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp supports_message_updates?(adapter_module) do
    function_exported?(adapter_module, :edit_message, 4)
  end

  defp metadata_message_id(metadata) when is_map(metadata) do
    Map.get(metadata, :message_id) || Map.get(metadata, "message_id")
  end

  defp metadata_message_id(_), do: nil

  defp adapter_call_opts(provider, details) do
    opts = details |> Map.drop([:provider]) |> Map.to_list()

    case adapter_for(provider) do
      {:ok, adapter} -> Adapter.connection_options(adapter, nil, opts)
      {:error, _} -> {:ok, opts}
    end
  end

  defp format_delivery_opts(opts, metadata) do
    opts
    |> maybe_put_format_from_metadata(metadata)
  end

  defp build_post_body(body, metadata) when is_binary(body) do
    %{text: body, formatted: body, metadata: post_metadata(metadata)}
  end

  defp build_post_body(body, _metadata), do: body

  defp post_metadata(metadata) when is_map(metadata) do
    case Map.get(metadata, :format) || Map.get(metadata, "format") do
      format when format in [:html, :plain_text, :markdown] -> %{format: format}
      _ -> %{}
    end
  end

  defp post_metadata(_metadata), do: %{}

  defp maybe_put_format_from_metadata(opts, metadata) when is_map(metadata) do
    case Map.get(metadata, :format) || Map.get(metadata, "format") do
      format when format in [:html, :plain_text, :markdown] -> Keyword.put(opts, :format, format)
      _ -> opts
    end
  end

  defp maybe_put_format_from_metadata(opts, _metadata), do: opts
end
