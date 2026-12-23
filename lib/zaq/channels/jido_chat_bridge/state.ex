defmodule Zaq.Channels.JidoChatBridge.State do
  @moduledoc """
  Runtime state holder for one `JidoChatBridge` instance (`bridge_id`).

  This process owns the authoritative `%Jido.Chat{}` struct for the bridge and
  applies all incoming mutations sequentially through the GenServer message queue.

  Why this process exists:

  - `Jido.Chat` is stateful (handlers, subscriptions, dedupe, thread/channel state).
  - Multiple ingress sources can hit the same bridge concurrently.
  - A read/modify/write flow outside a single owner process risks races and
    divergent chat state.

  By funneling operations through this process, ZAQ keeps exactly one evolving
  `Jido.Chat` version per `bridge_id`, with deterministic ordering.

  Responsibilities:

  - Transform listener payloads and process them through `Jido.Chat`.
  - Keep subscriptions and runtime chat state in sync.
  - Refresh config while preserving runtime state that must survive reloads.
  - Delegate outbound bridge actions while keeping runtime ownership local.
  """

  use GenServer

  alias Jido.Chat
  alias Jido.Chat.Adapter
  alias Jido.Chat.EventEnvelope
  alias Zaq.Channels.JidoChatBridge
  alias Zaq.Channels.JidoChatBridge.ListenerStatus
  alias Zaq.ConnectorConfig.Settings

  @type state :: %{
          bridge_id: String.t(),
          config: map(),
          chat: Chat.t(),
          ingress_status: map() | nil,
          listener_monitors: %{reference() => pid()}
        }

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  # based on the `sink_opts` we might be using GenServer.call
  # Refering back to slack implementation: https://github.com/agentjido/jido_chat_slack/blob/f072de707c08540a08398436db5d7c668e778514/lib/jido/chat/slack/socket_mode_worker.ex#L162
  def process_listener_payload(pid, config, payload, sink_opts) do
    GenServer.call(pid, {:process_listener_payload, config, payload, sink_opts})
  end

  def subscribe_thread(pid, provider, channel_id, thread_id) do
    GenServer.call(pid, {:subscribe_thread, provider, channel_id, thread_id})
  end

  def unsubscribe_thread(pid, provider, channel_id, thread_id) do
    GenServer.call(pid, {:unsubscribe_thread, provider, channel_id, thread_id})
  end

  def send_reply(pid, outgoing, connection_details) do
    GenServer.call(pid, {:send_reply, outgoing, connection_details}, :infinity)
  end

  def process_webhook_request(pid, config, payload) do
    GenServer.call(pid, {:process_webhook_request, config, payload}, :infinity)
  end

  def refresh_config(pid, config) do
    GenServer.call(pid, {:refresh_config, config})
  end

  def record_ingress_status(pid, status) when is_map(status) do
    GenServer.cast(pid, {:record_ingress_status, status})
  end

  def ingress_status(pid) do
    GenServer.call(pid, :ingress_status)
  end

  def monitor_listeners(pid, listener_pids) when is_list(listener_pids) do
    GenServer.cast(pid, {:monitor_listeners, listener_pids})
  end

  def send_typing(pid, provider, channel_id, connection_details) do
    GenServer.call(pid, {:send_typing, provider, channel_id, connection_details}, :infinity)
  end

  def add_reaction(pid, provider, channel_id, message_id, emoji, connection_details) do
    GenServer.call(
      pid,
      {:add_reaction, provider, channel_id, message_id, emoji, connection_details},
      :infinity
    )
  end

  def remove_reaction(pid, provider, channel_id, message_id, emoji, connection_details) do
    GenServer.call(
      pid,
      {:remove_reaction, provider, channel_id, message_id, emoji, connection_details},
      :infinity
    )
  end

  @impl GenServer
  def init(opts) do
    bridge_id = Keyword.fetch!(opts, :bridge_id)
    config = Keyword.fetch!(opts, :config)
    provider = Keyword.fetch!(opts, :provider)
    handler_opts = Keyword.get(opts, :handler_opts, %{})

    {:ok,
     %{
       bridge_id: bridge_id,
       config: config,
       chat: build_chat(config, provider, handler_opts),
       ingress_status: nil,
       lifecycle_source: nil,
       lifecycle_monitor: nil,
       lifecycle_attempt: nil,
       lifecycle_profile: nil,
       # Most jido_chat adapters have a single listener today. Keep the monitor
       # map because the adapter contract returns a list of listener child specs;
       # this can be collapsed to one monitor if that contract is narrowed later.
       listener_monitors: %{}
     }}
  end

  @impl GenServer
  def handle_call(
        {:process_listener_payload, config, %EventEnvelope{} = envelope, _sink_opts},
        _from,
        state
      ) do
    adapter_name = envelope.adapter_name || JidoChatBridge.provider_to_atom(config.provider)

    with :ok <- validate_envelope_adapter(state, adapter_name, envelope.payload),
         {:ok, %{chat: chat}} <- chat_module().route_event(state.chat, adapter_name, envelope, []) do
      {lifecycle, metadata} = Map.pop(chat.metadata, :connection_lifecycle)
      state = %{state | chat: %{chat | metadata: metadata}}
      {:reply, :ok, apply_lifecycle(state, lifecycle)}
    else
      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  def handle_call({:process_listener_payload, config, payload, sink_opts}, _from, state) do
    transport = sink_opts[:transport] || :websocket

    with {:ok, adapter} <- bridge_module().adapter_for(config.provider),
         {:ok, incoming} <- Adapter.transform_incoming(adapter, payload),
         incoming <- with_transport(incoming, transport),
         thread_id <-
           bridge_module().thread_key(
             incoming.channel_meta.adapter_name,
             incoming.external_room_id,
             incoming.external_thread_id || incoming.external_room_id
           ) do
      Chat.process_message(
        state.chat,
        incoming.channel_meta.adapter_name,
        thread_id,
        incoming,
        []
      )

      status = if state.lifecycle_source, do: state.ingress_status, else: ok_ingress_status()
      {:reply, :ok, %{state | ingress_status: status}}
    else
      _ ->
        {:reply, :ok, state}
    end
  end

  def handle_call(:ingress_status, _from, state) do
    {:reply, state.ingress_status, state}
  end

  def handle_call({:subscribe_thread, provider, channel_id, thread_id}, _from, state) do
    key = bridge_module().thread_key(provider, channel_id, thread_id)
    {:reply, :ok, %{state | chat: Chat.subscribe(state.chat, key)}}
  end

  def handle_call({:unsubscribe_thread, provider, channel_id, thread_id}, _from, state) do
    key = bridge_module().thread_key(provider, channel_id, thread_id)
    {:reply, :ok, %{state | chat: Chat.unsubscribe(state.chat, key)}}
  end

  def handle_call({:send_reply, outgoing, connection_details}, _from, state) do
    {:reply, bridge_module().do_send_reply(outgoing, connection_details), state}
  end

  def handle_call({:process_webhook_request, config, payload}, _from, state) do
    provider = bridge_module().provider_to_atom(config.provider)

    result =
      with provider when is_atom(provider) <- provider,
           {:ok, adapter} <- bridge_module().adapter_for(config.provider),
           request <- bridge_module().webhook_request_from_payload(payload, provider),
           {:ok, %Chat{} = chat, event, response} <-
             chat_module().handle_webhook_request(
               state.chat,
               provider,
               request,
               adapters: %{provider => adapter}
             ) do
        {:ok, %{chat: chat, event: event, response: response}}
      else
        nil -> {:error, :unsupported_provider}
        {:error, reason} -> {:error, reason}
        other -> {:error, {:unexpected_webhook_result, other}}
      end

    next_state =
      case result do
        {:ok, %{chat: chat}} -> %{state | chat: chat}
        _ -> state
      end

    {:reply, result, next_state}
  end

  def handle_call({:send_typing, provider, channel_id, connection_details}, _from, state) do
    {:reply, bridge_module().send_typing(provider, channel_id, connection_details), state}
  end

  def handle_call(
        {:add_reaction, provider, channel_id, message_id, emoji, connection_details},
        _from,
        state
      ) do
    {:reply,
     bridge_module().add_reaction(provider, channel_id, message_id, emoji, connection_details),
     state}
  end

  def handle_call(
        {:remove_reaction, provider, channel_id, message_id, emoji, connection_details},
        _from,
        state
      ) do
    {:reply,
     bridge_module().remove_reaction(provider, channel_id, message_id, emoji, connection_details),
     state}
  end

  def handle_call({:refresh_config, config}, _from, state) do
    case bridge_module().provider_atom_from_config(config) do
      {:ok, provider} ->
        chat = build_chat(config, provider, %{})

        # Preserve runtime state while replacing handlers/adapters from latest config.
        chat = %{
          chat
          | state: state.chat.state,
            subscriptions: state.chat.subscriptions,
            dedupe: state.chat.dedupe,
            dedupe_order: state.chat.dedupe_order,
            thread_state: state.chat.thread_state,
            channel_state: state.chat.channel_state
        }

        status = if state.lifecycle_source, do: state.ingress_status
        {:reply, :ok, %{state | config: config, chat: chat, ingress_status: status}}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @impl GenServer
  def handle_cast({:record_ingress_status, status}, state) when is_map(status) do
    {:noreply, %{state | ingress_status: put_status_timestamp(status)}}
  end

  def handle_cast({:monitor_listeners, listener_pids}, state) when is_list(listener_pids) do
    already_monitored = MapSet.new(Map.values(state.listener_monitors))

    listener_monitors =
      Enum.reduce(listener_pids, state.listener_monitors, fn listener_pid, monitors ->
        cond do
          not is_pid(listener_pid) -> monitors
          MapSet.member?(already_monitored, listener_pid) -> monitors
          true -> Map.put(monitors, Process.monitor(listener_pid), listener_pid)
        end
      end)

    {:noreply, %{state | listener_monitors: listener_monitors}}
  end

  @impl GenServer
  def handle_info(
        {:DOWN, ref, :process, source, _reason},
        %{lifecycle_monitor: ref, lifecycle_source: source} = state
      ) do
    status = JidoChatBridge.stopped_listener_status(state.ingress_status.mode)

    {:noreply, %{state | lifecycle_monitor: nil, ingress_status: put_status_timestamp(status)}}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Map.pop(state.listener_monitors, ref) do
      {nil, _monitors} ->
        {:noreply, state}

      {_listener_pid, monitors} ->
        next_state = %{state | listener_monitors: monitors}

        status =
          if state.lifecycle_source,
            do: nil,
            else: ListenerStatus.from_exit_reason(reason)

        case status do
          nil -> {:noreply, next_state}
          status -> {:noreply, %{next_state | ingress_status: put_status_timestamp(status)}}
        end
    end
  end

  # Jido normalizes payload identity to the routing target. Reject mismatched
  # provenance before that normalization can erase it.
  defp validate_envelope_adapter(state, adapter_name, payload) do
    expected = JidoChatBridge.provider_to_atom(state.config.provider)

    payload_matches =
      not is_map(payload) or Map.get(payload, :adapter_name) in [nil, expected]

    if adapter_name == expected and payload_matches,
      do: :ok,
      else: {:error, :invalid_adapter}
  end

  defp apply_lifecycle(state, nil), do: state

  defp apply_lifecycle(state, %{source: source} = payload) do
    current = state.lifecycle_source

    accepted =
      is_pid(source) and Process.alive?(source) and
        (is_nil(state.lifecycle_profile) or payload.profile == state.lifecycle_profile) and
        current_lifecycle?(current, source, state.lifecycle_attempt, payload)

    if accepted do
      monitor = monitor_lifecycle_source(state, source)

      %{
        state
        | lifecycle_source: source,
          lifecycle_monitor: monitor,
          lifecycle_profile: payload.profile,
          lifecycle_attempt: payload.attempt_id,
          ingress_status: payload.presentation
      }
    else
      state
    end
  end

  # Linked-device adapters own their connection generations. Their source PID
  # is the worker and changes on restart, unlike the original listener
  # PID list supplied by the generic supervisor. Older listener exits must not
  # overwrite a newer generation's lifecycle status.
  defp monitor_lifecycle_source(%{lifecycle_source: source, lifecycle_monitor: ref}, source),
    do: ref

  defp monitor_lifecycle_source(state, source) do
    if state.lifecycle_monitor, do: Process.demonitor(state.lifecycle_monitor, [:flush])
    Process.monitor(source)
  end

  defp ok_ingress_status do
    %{status: :ok, summary: "Ingress listener received a usable event"}
  end

  defp current_lifecycle?(nil, _, _, _), do: true

  defp current_lifecycle?(source, source, attempt, payload),
    do: attempt == payload.attempt_id or payload[:event] == :connecting

  defp current_lifecycle?(previous, _, _, _), do: not Process.alive?(previous)

  @impl GenServer
  def format_status(status), do: Map.update!(status, :state, &Map.take(&1, [:bridge_id]))

  defp put_status_timestamp(status), do: Map.put(status, :updated_at, DateTime.utc_now())

  defp with_transport(incoming, transport) do
    metadata = Map.put(incoming.metadata || %{}, :transport, transport)
    %{incoming | metadata: metadata}
  end

  defp build_chat(config, provider, handler_opts) do
    bot_name = Settings.jido_chat_bot_name(config)

    {:ok, adapter} = bridge_module().adapter_for(config.provider)

    chat =
      Chat.new(
        user_name: bot_name || "zaq",
        adapters: %{provider => adapter}
      )

    bridge_module().register_handlers(
      chat,
      config,
      Map.put(handler_opts, :mention_name, bot_name)
    )
  end

  defp bridge_module do
    Application.get_env(:zaq, Zaq.Channels.JidoChatBridge, [])
    |> Keyword.get(:bridge_module, JidoChatBridge)
  end

  defp chat_module do
    bridge_module().runtime_chat_module()
  end
end
