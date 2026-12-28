defmodule Zaq.Channels.Bridge do
  @moduledoc """
  Behaviour and shared helpers for channel bridge modules.

  Responsibilities:

  - Define required bridge contract callbacks (`to_internal/2`, `send_reply/2`).
  - Provide optional runtime/lifecycle callback contracts used by bridge-specific
    runtimes.
  - Provide shared provider resolution and connection/config lookup helpers.
  - Provide shared incoming routing hooks for Engine admission.

  This module does not implement provider transport logic directly; concrete
  bridge modules own transport-specific behavior.
  """

  alias Zaq.Channels.{CommunicationBridge, DataSourceBridge}
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Engine.Messages.Incoming
  alias Zaq.Event

  @smtp_provider "email:smtp"
  @imap_provider "email:imap"

  @type runtime_target :: map() | {:provider, atom() | String.t()}
  @type provisional_auth_context ::
          {:provisional, atom() | String.t(), {pos_integer(), pid(), reference()}}

  @callback to_internal(map(), map()) :: Incoming.t() | {:error, term()}
  @callback capability_snapshot(map()) :: {:ok, map()} | {:error, term()}

  @callback auth_handshake(map() | provisional_auth_context(), map()) ::
              {:ok, term()} | {:error, term()}
  @callback start_runtime(runtime_target()) :: :ok | {:error, term()}
  @callback start_runtime(runtime_target(), keyword()) :: :ok | {:error, term()}
  @callback stop_runtime(map()) :: :ok | {:error, term()}
  @callback sync_runtime(map() | nil, map()) :: :ok | {:error, term()}
  @callback sync_runtime(nil, map(), keyword()) :: :ok | {:error, term()}
  @callback cleanup_connection(map(), pid() | nil, keyword()) :: {:ok, term()} | {:error, term()}
  @callback sync_provider_runtime(runtime_target()) :: :ok | {:error, term()}
  @callback sync_provider_runtime(runtime_target(), keyword()) :: :ok | {:error, term()}
  @callback build_runtime_specs(map()) :: {:ok, {map() | nil, list()}} | {:error, term()}
  @callback build_runtime_specs(runtime_target(), keyword()) ::
              {:ok, {map() | nil, list()}} | {:error, term()}
  @callback runtime_update_enabled_enabled(map(), map()) :: :ok | {:error, term()}
  @callback runtime_supervisor_module() :: module()
  @callback runtime_bridge_id(runtime_target()) :: String.t()
  @callback test_connection(map(), String.t()) :: {:ok, term()} | {:error, term()}
  @callback before_incoming(map(), map(), keyword(), module()) ::
              {:ok, {map(), map(), keyword()}} | {:error, term()}
  @callback after_incoming(map(), map(), keyword(), term(), module()) :: term()

  @optional_callbacks auth_handshake: 2,
                      start_runtime: 1,
                      start_runtime: 2,
                      stop_runtime: 1,
                      sync_runtime: 2,
                      sync_runtime: 3,
                      cleanup_connection: 3,
                      sync_provider_runtime: 1,
                      sync_provider_runtime: 2,
                      runtime_update_enabled_enabled: 2,
                      build_runtime_specs: 1,
                      build_runtime_specs: 2,
                      runtime_supervisor_module: 0,
                      runtime_bridge_id: 1,
                      before_incoming: 4,
                      after_incoming: 5,
                      test_connection: 2,
                      capability_snapshot: 1

  @webhook_capability_keys [
    :watch_changes_webhook,
    :receive_change_webhook,
    "watch_changes_webhook",
    "receive_change_webhook"
  ]

  def webhook_capability_declared?(resolved) when is_map(resolved) do
    Enum.any?(@webhook_capability_keys, fn key ->
      match?(value when not is_nil(value), Map.get(resolved, key))
    end)
  end

  @communication_required_capabilities [
    :text,
    :image,
    :audio,
    :video,
    :file,
    :streaming,
    :reactions,
    :threads,
    :typing,
    :edit_messages,
    :mode
  ]

  @communication_capability_meta %{
    text: "Text",
    image: "Image",
    audio: "Audio",
    video: "Video",
    file: "File",
    streaming: "Streaming",
    reactions: "Reactions",
    threads: "Threads",
    typing: "Typing",
    edit_messages: "Edit messages",
    mode: "Mode"
  }

  defmacro __using__(_opts) do
    quote do
      alias Zaq.Channels.Bridge, as: ChannelBridge

      defdelegate route_incoming(bridge_module, config, payload, sink_opts),
        to: Zaq.Channels.Bridge

      defdelegate bridge_for(provider), to: Zaq.Channels.Bridge
      defdelegate provider_to_bridge_key(provider), to: Zaq.Channels.Bridge
      defdelegate resolve_bridge(provider), to: Zaq.Channels.Bridge
      defdelegate fetch_connection_details(provider), to: Zaq.Channels.Bridge
      defdelegate fetch_channel_config(provider), to: Zaq.Channels.Bridge
      defdelegate fetch_channel_config_by_id(id), to: Zaq.Channels.Bridge
      defdelegate fetch_connection_details_for_config(config), to: Zaq.Channels.Bridge
      defdelegate fetch_any_channel_config(provider), to: Zaq.Channels.Bridge

      defdelegate dispatch_provider_runtime_sync(bridge, config),
        to: Zaq.Channels.Bridge

      def start_runtime(target), do: ChannelBridge.start_runtime(__MODULE__, target, [])

      def start_runtime({:provider, _} = target, opts),
        do: ChannelBridge.start_runtime(__MODULE__, target, opts)

      # Legacy connector overrides keep their lifecycle semantics. Bridges needing
      # option-aware connector construction can override this additive callback.
      def start_runtime(config, _opts) when is_map(config), do: start_runtime(config)

      def build_runtime_specs({:provider, _}, _opts), do: {:ok, {nil, []}}

      def build_runtime_specs(config, _opts) when is_map(config) do
        if function_exported?(__MODULE__, :build_runtime_specs, 1),
          do: apply(__MODULE__, :build_runtime_specs, [config]),
          else: {:error, :unsupported}
      end

      def stop_runtime(config),
        do: ChannelBridge.stop_runtime_normalized(__MODULE__, config)

      def sync_runtime(nil, %{enabled: true} = config), do: start_runtime(config)
      def sync_runtime(nil, %{enabled: false}), do: :ok
      def sync_runtime(%{enabled: true}, %{enabled: false} = config), do: stop_runtime(config)
      def sync_runtime(%{enabled: false}, %{enabled: true} = config), do: start_runtime(config)

      def sync_runtime(%{enabled: true} = before_config, %{enabled: true} = after_config),
        do: runtime_update_enabled_enabled(before_config, after_config)

      def sync_runtime(_before, _after), do: :ok

      def sync_provider_runtime({:provider, _} = target), do: sync_provider_runtime(target, [])
      def sync_provider_runtime(%{enabled: false} = config), do: stop_runtime(config)
      def sync_provider_runtime(%{enabled: true} = config), do: start_runtime(config)

      def sync_provider_runtime({:provider, _} = target, opts), do: start_runtime(target, opts)

      def sync_provider_runtime(config, _opts) when is_map(config),
        do: sync_provider_runtime(config)

      def runtime_update_enabled_enabled(_before, _after), do: :ok

      def runtime_supervisor_module, do: Zaq.Channels.Supervisor

      def runtime_bridge_id(config), do: ChannelBridge.default_bridge_id(config)

      defoverridable start_runtime: 1,
                     start_runtime: 2,
                     stop_runtime: 1,
                     sync_runtime: 2,
                     sync_provider_runtime: 1,
                     sync_provider_runtime: 2,
                     build_runtime_specs: 2,
                     runtime_update_enabled_enabled: 2,
                     runtime_supervisor_module: 0,
                     runtime_bridge_id: 1
    end
  end

  @spec default_bridge_id(runtime_target()) :: String.t()
  def default_bridge_id({:provider, provider}), do: "provider:#{provider}"

  def default_bridge_id(config),
    do:
      "#{Map.get(config, :provider) || Map.get(config, "provider")}_#{Map.get(config, :id) || Map.get(config, "id")}"

  @doc false
  @spec start_runtime(module(), runtime_target(), keyword()) :: :ok | {:error, term()}
  def start_runtime(bridge, target, opts) do
    with {:ok, specs} <- runtime_specs(bridge, target, opts) do
      start_runtime_specs(bridge, target, specs)
    end
  end

  defp runtime_specs(bridge, target, opts) do
    cond do
      bridge_supports?(bridge, :build_runtime_specs, 2) ->
        bridge.build_runtime_specs(target, opts)

      is_map(target) and bridge_supports?(bridge, :build_runtime_specs, 1) ->
        bridge.build_runtime_specs(target)

      true ->
        {:error, :unsupported}
    end
  end

  defp start_runtime_specs(_bridge, {:provider, _}, {nil, []}), do: :ok

  defp start_runtime_specs(bridge, target, {state_spec, listeners}) do
    case bridge.runtime_supervisor_module().start_runtime(
           bridge.runtime_bridge_id(target),
           state_spec,
           listeners
         ) do
      {:ok, _runtime} -> :ok
      {:error, :already_running} -> restart_existing_runtime(bridge, target)
      {:error, reason} -> {:error, reason}
    end
  end

  defp restart_existing_runtime(_bridge, {:provider, _}), do: :ok
  defp restart_existing_runtime(bridge, config), do: restart_runtime(bridge, config)

  @spec stop_runtime_normalized(module(), map()) :: :ok | {:error, term()}
  def stop_runtime_normalized(bridge_module, config)
      when is_atom(bridge_module) and is_map(config) do
    case bridge_module.runtime_supervisor_module().stop_bridge_runtime(
           config,
           bridge_module.runtime_bridge_id(config)
         ) do
      :ok -> :ok
      {:error, :not_running} -> :ok
      other -> other
    end
  end

  @spec restart_runtime(module(), map()) :: :ok | {:error, term()}
  def restart_runtime(bridge_module, config) when is_atom(bridge_module) and is_map(config) do
    with true <-
           function_exported?(bridge_module, :build_runtime_specs, 1) || {:error, :unsupported},
         :ok <- stop_runtime_normalized(bridge_module, config),
         {:ok, {state_spec, listeners}} <- bridge_module.build_runtime_specs(config) do
      case bridge_module.runtime_supervisor_module().start_runtime(
             bridge_module.runtime_bridge_id(config),
             state_spec,
             listeners
           ) do
        {:ok, _runtime} -> :ok
        {:error, :already_running} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc "Routes inbound payloads through optional hooks and bridge handler."
  @spec route_incoming(module(), map(), map(), keyword()) :: term()
  def route_incoming(bridge_module, config, payload, sink_opts)
      when is_atom(bridge_module) and is_map(config) and is_map(payload) and is_list(sink_opts) do
    with {:ok, {hook_config, hook_payload, hook_sink_opts}} <-
           before_incoming(config, payload, sink_opts, bridge_module),
         true <-
           function_exported?(bridge_module, :handle_from_listener, 3) || {:error, :unsupported},
         result <- bridge_module.handle_from_listener(hook_config, hook_payload, hook_sink_opts) do
      after_incoming(hook_config, hook_payload, hook_sink_opts, result, bridge_module)
    else
      {:error, _reason} = error -> error
      false -> {:error, :unsupported}
      other -> other
    end
  end

  @doc "Default before-incoming hook pass-through."
  @spec before_incoming(map(), map(), keyword(), module()) ::
          {:ok, {map(), map(), keyword()}} | {:error, term()}
  def before_incoming(config, payload, sink_opts, bridge_module)
      when is_map(config) and is_map(payload) and is_list(sink_opts) and is_atom(bridge_module) do
    if function_exported?(bridge_module, :before_incoming, 4) do
      bridge_module.before_incoming(config, payload, sink_opts, __MODULE__)
    else
      {:ok, {config, payload, sink_opts}}
    end
  end

  @doc "Default after-incoming hook pass-through."
  @spec after_incoming(map(), map(), keyword(), term(), module()) :: term()
  def after_incoming(config, payload, sink_opts, result, bridge_module)
      when is_map(config) and is_map(payload) and is_list(sink_opts) and is_atom(bridge_module) do
    if function_exported?(bridge_module, :after_incoming, 5) do
      bridge_module.after_incoming(config, payload, sink_opts, result, __MODULE__)
    else
      result
    end
  end

  @doc "Normalizes event/bridge ack responses to `:ok` or `{:error, reason}`."
  @spec ack_from_event_response(term()) :: :ok | {:error, term()}
  def ack_from_event_response(response)

  def ack_from_event_response(:ok), do: :ok
  def ack_from_event_response({:ok, _ack}), do: :ok
  def ack_from_event_response({:error, _reason} = error), do: error
  def ack_from_event_response(%{ack: ack}), do: ack_from_event_response(ack)
  def ack_from_event_response(%{"ack" => ack}), do: ack_from_event_response(ack)
  def ack_from_event_response(%Event{response: response}), do: ack_from_event_response(response)
  def ack_from_event_response(other), do: {:error, {:invalid_ack, other}}

  @doc "Returns the configured bridge module for provider."
  @spec bridge_for(atom() | String.t()) :: module() | nil
  def bridge_for(provider, opts \\ []) do
    case provider_to_bridge_key(provider) do
      nil -> nil
      key -> Zaq.Config.get(:zaq, :channels, %{}, opts) |> get_in([key, :bridge])
    end
  end

  @doc "Returns the configured provider entry without exposing it across service boundaries."
  @spec provider_config(atom() | String.t(), keyword()) :: map() | nil
  def provider_config(provider, opts \\ []) do
    case provider_to_bridge_key(provider) do
      nil -> nil
      key -> Zaq.Config.get(:zaq, :channels, %{}, opts) |> Map.get(key)
    end
  end

  @doc "Whether this provider authenticates a linked device before connector creation."
  def linked_device?(provider),
    do: match?(%{ingress_mode: :linked_device}, provider_config(provider))

  @doc "Maps provider string keys to configured bridge keys."
  @spec provider_to_bridge_key(String.t()) :: atom() | nil
  def provider_to_bridge_key(@smtp_provider), do: :email
  def provider_to_bridge_key(@imap_provider), do: :email
  def provider_to_bridge_key(:"email:smtp"), do: :email
  def provider_to_bridge_key(:"email:imap"), do: :email
  def provider_to_bridge_key(provider) when is_atom(provider), do: provider

  def provider_to_bridge_key(provider) when is_binary(provider) do
    String.to_existing_atom(provider)
  rescue
    ArgumentError -> nil
  end

  def provider_to_bridge_key(_provider), do: nil

  @doc "Connector-owned incoming eligibility and routing topics, including disabled connectors."
  @spec incoming_routing(map(), keyword()) :: map()
  def incoming_routing(%{provider: provider} = config, opts \\ []) do
    case bridge_for(provider, opts) do
      nil ->
        %{incoming?: false, topics: []}

      bridge ->
        if Code.ensure_loaded?(bridge) and function_exported?(bridge, :incoming_routing, 1),
          do: bridge.incoming_routing(config),
          else: %{incoming?: true, topics: []}
    end
  end

  @doc "Resolves configured bridge for provider."
  @spec resolve_bridge(atom() | String.t()) :: {:ok, module()} | {:error, term()}
  def resolve_bridge(provider, opts \\ []) do
    case bridge_for(provider, opts) do
      nil -> {:error, {:no_bridge, provider}}
      bridge -> {:ok, bridge}
    end
  end

  @doc """
  Runs a provider authentication handshake.

  Configured callers pass `{:configured, provider}`. The bridge receives the
  saved runtime config and the original params.

  Authorized provisional callers pass `{:provisional, provider, owner}`, where
  `owner` is the trusted `{user_id, owner_pid, attempt_ref}` tuple. Providers
  with `ingress_mode: :linked_device` can receive this context before a
  connector has been saved.
  """
  @spec auth_handshake({:configured, atom() | String.t()} | provisional_auth_context(), map()) ::
          {:ok, term()} | {:error, term()}
  def auth_handshake({:configured, provider}, params) when is_map(params) do
    with {:ok, bridge} <- resolve_bridge(provider),
         {:ok, config} <- fetch_channel_config(provider) do
      dispatch_auth_handshake(bridge, provider, :configured, config, params)
    end
  end

  def auth_handshake(
        {:provisional, provider, {user_id, owner_pid, attempt_ref}} = context,
        params
      )
      when is_integer(user_id) and user_id > 0 and is_pid(owner_pid) and
             is_reference(attempt_ref) and is_map(params) do
    with {:ok, bridge} <- resolve_bridge(provider) do
      dispatch_auth_handshake(bridge, provider, :provisional, context, params)
    end
  end

  def auth_handshake(_context, _params), do: {:error, :invalid_request}

  defp dispatch_auth_handshake(bridge, provider, mode, context, params) do
    provider_mode =
      if linked_device?(provider) do
        :provisional
      else
        :configured
      end

    if provider_mode == mode and bridge_supports?(bridge, :auth_handshake, 2) do
      bridge.auth_handshake(context, params)
    else
      {:error, :unsupported}
    end
  end

  @doc "Fetches connection details by provider."
  @spec fetch_connection_details(atom() | String.t()) :: map()
  def fetch_connection_details(:web), do: %{}

  def fetch_connection_details(provider) do
    case ChannelConfig.get_by_provider(to_string(provider)) do
      nil -> %{}
      config -> fetch_connection_details_for_config(config)
    end
  end

  @doc "Fetches connection details from an already selected channel config."
  @spec fetch_connection_details_for_config(map() | nil) :: map()
  def fetch_connection_details_for_config(nil), do: %{}

  def fetch_connection_details_for_config(config) when is_map(config) do
    runtime_config = ChannelConfig.to_runtime_config(config)

    details = %{
      url: Map.get(runtime_config, :url) || Map.get(runtime_config, "url"),
      token: Map.get(runtime_config, :token) || Map.get(runtime_config, "token")
    }

    if linked_device?(Map.get(config, :provider) || Map.get(config, "provider")),
      do: Map.put(details, :id, Map.get(config, :id) || Map.get(config, "id")),
      else: details
  end

  @doc "Fetches an enabled connector by provider; supply its ID if the provider is ambiguous."
  @spec fetch_channel_config(atom() | String.t(), pos_integer() | nil) ::
          {:ok, map()} | {:error, term()}
  def fetch_channel_config(provider, config_id \\ nil) do
    case ChannelConfig.resolve_by_provider(to_string(provider), config_id) do
      {:ok, config} -> {:ok, normalize_channel_config(config)}
      {:error, :not_found} -> {:error, {:channel_not_configured, provider}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Fetches enabled channel config by exact ID."
  @spec fetch_channel_config_by_id(integer() | String.t()) :: {:ok, map()} | {:error, term()}
  def fetch_channel_config_by_id(id) do
    case ChannelConfig.get(id) do
      nil -> {:error, :channel_config_not_found}
      %{archived_at: %DateTime{}} -> {:error, :channel_archived}
      %{enabled: false} -> {:error, :channel_disabled}
      config -> {:ok, config |> ChannelConfig.to_runtime_config() |> normalize_channel_config()}
    end
  end

  @doc "Fetches the sole non-archived connector, including disabled entries; rejects ambiguity."
  @spec fetch_any_channel_config(atom() | String.t()) :: {:ok, map()} | {:error, term()}
  def fetch_any_channel_config(provider) do
    case ChannelConfig.list_by_provider(to_string(provider)) do
      [] -> {:error, {:channel_not_configured, provider}}
      [config] -> {:ok, normalize_channel_config(config)}
      _ -> {:error, :ambiguous_connector}
    end
  end

  defp normalize_channel_config(config) when is_map(config) do
    provider = Map.get(config, :provider) || Map.get(config, "provider")
    provider_atom = provider && provider_to_bridge_key(to_string(provider))
    Map.put(config, :provider_atom, provider_atom)
  end

  @doc "Delegates provider runtime sync to bridge callback or fallback runtime hooks."
  @spec dispatch_provider_runtime_sync(module(), runtime_target(), keyword()) ::
          :ok | {:error, term()}
  def dispatch_provider_runtime_sync(bridge, target, opts \\ [])

  def dispatch_provider_runtime_sync(bridge, {:provider, _} = target, opts) do
    case dispatch_runtime_sync(bridge, target, opts) do
      :ok -> :ok
      _ -> {:error, :provider_infrastructure_start_failed}
    end
  rescue
    _ -> {:error, :provider_infrastructure_start_failed}
  catch
    _, _ -> {:error, :provider_infrastructure_start_failed}
  end

  def dispatch_provider_runtime_sync(bridge, config, opts) when is_map(config),
    do: dispatch_runtime_sync(bridge, config, opts)

  defp dispatch_runtime_sync(bridge, target, opts) do
    cond do
      bridge_supports?(bridge, :sync_provider_runtime, 2) ->
        bridge.sync_provider_runtime(target, opts)

      is_map(target) and bridge_supports?(bridge, :sync_provider_runtime, 1) ->
        bridge.sync_provider_runtime(target)

      match?({:provider, _}, target) and bridge_supports?(bridge, :start_runtime, 2) ->
        bridge.start_runtime(target, opts)

      true ->
        fallback_sync_provider_runtime(target)
    end
  end

  @doc "Returns standardized capabilities; explicit provider scope excludes connector credentials."
  @spec capability_snapshot(atom() | String.t(), map()) :: {:ok, map()} | {:error, term()}
  def capability_snapshot(provider, params \\ %{}) when is_map(params) do
    with {:ok, bridge} <- resolve_bridge(provider),
         {:ok, config} <- fetch_capability_config(provider, params),
         true <- bridge_supports?(bridge, :capability_snapshot, 1) || {:error, :unsupported},
         {:ok, raw_snapshot} <- bridge.capability_snapshot(config) do
      {:ok, normalize_capability_snapshot(raw_snapshot, config)}
    end
  end

  defp fetch_capability_config(provider, %{scope: :provider} = params) do
    if Map.has_key?(params, :config_id) or Map.has_key?(params, "config_id"),
      do: {:error, :invalid_request},
      else: {:ok, synthetic_capability_config(provider)}
  end

  defp fetch_capability_config(provider, params) do
    case capability_config_id(params) do
      nil -> fetch_provider_capability_config(provider)
      id -> fetch_scoped_capability_config(provider, id)
    end
  end

  defp fetch_provider_capability_config(provider) do
    case fetch_any_channel_config(provider) do
      {:ok, config} ->
        {:ok, config}

      {:error, {:channel_not_configured, _}} ->
        {:ok, synthetic_capability_config(provider)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp fetch_scoped_capability_config(provider, id) do
    case ChannelConfig.get(id) do
      %ChannelConfig{provider: scoped_provider, enabled: true} = config ->
        if to_string(scoped_provider) == to_string(provider) do
          {:ok, normalize_channel_config(config)}
        else
          {:error, {:channel_not_configured, provider}}
        end

      _ ->
        {:error, {:channel_not_configured, provider}}
    end
  end

  defp capability_config_id(params) when is_map(params) do
    case Map.get(params, "config_id") || Map.get(params, :config_id) do
      id when is_integer(id) and id > 0 -> id
      id when is_binary(id) -> parse_capability_config_id(id)
      _ -> nil
    end
  end

  defp parse_capability_config_id(id) do
    case Integer.parse(String.trim(id)) do
      {parsed, ""} when parsed > 0 -> parsed
      _ -> nil
    end
  end

  defp synthetic_capability_config(provider) do
    provider_string = to_string(provider)

    %{
      id: nil,
      provider: provider_string,
      kind: synthetic_capability_kind(provider_string),
      url: nil,
      token: nil,
      enabled: false,
      settings: %{}
    }
    |> normalize_channel_config()
  end

  defp synthetic_capability_kind(provider) do
    case channel_definition(provider) do
      %{integration: _} -> "data_source"
      _ -> "communication"
    end
  end

  defp channel_definition(provider) do
    provider_key = provider_to_bridge_key(provider)

    :zaq
    |> Application.get_env(:channels, %{})
    |> Map.get(provider_key, %{})
  end

  @doc "Synchronizes runtime processes when a channel config changes via centralized Bridge resolution."
  @spec sync_config_runtime(map() | nil, map()) :: :ok | {:error, term()}
  def sync_config_runtime(before_config, after_config),
    do: CommunicationBridge.sync_config_runtime(before_config, after_config)

  @doc "Synchronizes runtime processes from canonical DB config for provider."
  @spec sync_provider_runtime(runtime_target() | atom() | String.t(), keyword()) ::
          :ok | {:error, term()}
  def sync_provider_runtime(target, opts \\ []),
    do: CommunicationBridge.sync_provider_runtime(target, opts)

  @doc "Returns required capabilities for a channel kind."
  @spec required_capabilities(:communication | :data_source) :: [atom()]
  def required_capabilities(:communication), do: @communication_required_capabilities
  def required_capabilities(:data_source), do: DataSourceBridge.required_capabilities()

  @doc "Returns capability labels for a channel kind."
  @spec capability_meta(:communication | :data_source) :: map()
  def capability_meta(:communication), do: @communication_capability_meta
  def capability_meta(:data_source), do: DataSourceBridge.capability_meta()

  defp fallback_sync_provider_runtime({:provider, _}), do: :ok

  defp fallback_sync_provider_runtime(config) do
    if config.enabled do
      with_bridge_runtime(config, :start_runtime)
    else
      with_bridge_runtime(config, :stop_runtime)
    end
  end

  defp with_bridge_runtime(%{provider: provider} = config, fun)
       when fun in [:start_runtime, :stop_runtime] do
    with {:ok, bridge} <- resolve_bridge(provider),
         true <- bridge_supports?(bridge, fun, 1) || :unsupported do
      apply(bridge, fun, [config])
    else
      :unsupported -> :ok
    end
  end

  defp bridge_supports?(bridge, fun, arity)
       when is_atom(bridge) and is_atom(fun) and is_integer(arity) do
    Code.ensure_loaded?(bridge) and function_exported?(bridge, fun, arity)
  end

  defp normalize_capability_snapshot(raw_snapshot, config) do
    kind = capability_kind(config)
    required = map_get_list(raw_snapshot, [:required, "required"]) || required_capabilities(kind)
    resolved = map_get_map(raw_snapshot, [:resolved, "resolved"]) || %{}

    labels =
      capability_meta(kind)
      |> Map.merge(map_get_map(raw_snapshot, [:labels, "labels"]) || %{})

    unsupported =
      map_get_list(raw_snapshot, [:unsupported, "unsupported"]) ||
        Enum.reject(required, &capability_resolved?(resolved, &1))

    %{
      kind: kind,
      required: required,
      resolved: resolved,
      unsupported: unsupported,
      labels: labels
    }
  end

  defp capability_kind(%{kind: "data_source"}), do: :data_source
  defp capability_kind(%{"kind" => "data_source"}), do: :data_source
  defp capability_kind(%{kind: "communication"}), do: :communication
  defp capability_kind(%{"kind" => "communication"}), do: :communication
  defp capability_kind(_), do: :communication

  defp capability_resolved?(resolved, key) do
    value = Map.get(resolved, key) || Map.get(resolved, to_string(key))
    not is_nil(value) and value != false
  end

  defp map_get_list(map, keys) when is_map(map) and is_list(keys) do
    Enum.find_value(keys, fn key ->
      case Map.get(map, key) do
        list when is_list(list) -> list
        _ -> nil
      end
    end)
  end

  defp map_get_list(_, _), do: nil

  defp map_get_map(map, keys) when is_map(map) and is_list(keys) do
    Enum.find_value(keys, fn key ->
      case Map.get(map, key) do
        value when is_map(value) -> value
        _ -> nil
      end
    end)
  end

  defp map_get_map(_, _), do: nil
end
