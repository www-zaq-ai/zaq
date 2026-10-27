defmodule Zaq.Channels.CommunicationBridge do
  @moduledoc """
  Communication-domain bridge routing and delegation helpers.

  Responsibilities:

  - Resolve provider -> bridge mappings through `Zaq.Channels.Bridge`.
  - Delegate provider interaction operations (typing/reactions/thread watches).
  - Delegate delivery-error interpretation to the selected communication bridge,
    with conservative fallback for unrecognized or unavailable classifications.
  - Coordinate runtime sync delegation (`sync_config_runtime/2`,
     `sync_provider_runtime/1,2`) with fallback behavior when optional callbacks
    are not implemented by a bridge.
  - Route provider-scoped runtime startup before connector startup, forwarding
    trusted initialization options unchanged.
  - Build and dispatch events through `Zaq.NodeRouter` for channel-originated
    activity: Engine routing events for incoming messages, and message ratings
    once a channel has mapped its provider vocabulary to a ZAQ rating.
  - Enforce conversation-agent eligibility for selection helpers.

  This module is stateless and does not own bridge runtime process internals;
  runtime process construction and transport behavior belong to each bridge.
  """
  @behaviour Zaq.SignIn

  alias Zaq.Channels.Bridge
  alias Zaq.Engine.Messages.{ConversationIdentity, Incoming}
  alias Zaq.Engine.Messages.Incoming.RoutingContext
  alias Zaq.Engine.Messages.Outgoing
  alias Zaq.Event
  alias Zaq.NodeRouter
  alias Zaq.SignIn

  @impl true
  def sign_in(command, %{provider: provider, owner_id: owner, actor: actor}, opts) do
    with {:ok, request} <- authentication_request(command),
         {:ok, status} <- authenticate(provider, request, owner, actor, opts) do
      authentication_view(status)
    else
      {:error, :pairing_expired} ->
        SignIn.view(command_ref(command), %{
          status: "expired",
          observe: false,
          retry: :restart,
          dismiss: :cancel,
          summary: "Connection window ended; retry to continue"
        })

      {:error, :save_failed} ->
        save_failed_view(command)

      {:error, :identity_changed} ->
        SignIn.view(command_ref(command), %{
          status: "failed",
          observe: false,
          retry: :resume,
          dismiss: :cancel,
          summary: "The linked account changed. Retry and confirm the account again."
        })

      error ->
        error
    end
  end

  defp authentication_request({:begin, %{resume: ref}}), do: {:ok, %{op: :retry, session: ref}}

  defp authentication_request({:begin, params}) when is_map(params),
    do: {:ok, %{op: :begin, owner: params[:owner]}}

  defp authentication_request({:observe, ref}), do: {:ok, %{op: :status, session: ref}}

  defp authentication_request({:confirm, ref, account}),
    do: {:ok, %{op: :confirm, session: ref, account_id: account}}

  defp authentication_request({:cancel, ref}), do: {:ok, %{op: :cancel, session: ref}}
  defp authentication_request(_), do: {:error, :unsupported}

  defp save_failed_view({:confirm, ref, account_id}),
    do:
      SignIn.view(ref, %{
        status: "confirm",
        confirmation: %{external_id: account_id},
        observe: false,
        retry: :resume,
        dismiss: :cancel,
        summary: "Could not save this account. Confirm to retry."
      })

  defp save_failed_view(_), do: {:error, :save_failed}

  defp command_ref({:begin, params}) when is_map(params), do: params[:resume]
  defp command_ref({_, ref}), do: ref
  defp command_ref({_, ref, _}), do: ref

  defp authentication_view(%{phase: phase, session: ref} = status) do
    state = %{
      pending: "pending",
      challenge: "pending",
      authenticated: "confirm",
      saved: "active",
      failed: "failed",
      cancelled: "cancelled"
    }

    completion =
      if phase == :saved,
        do:
          Map.merge(status.receipt, %{
            kind: :connector,
            runtime_pending: status[:runtime_pending] == true
          })

    SignIn.view(ref, %{
      status: Map.get(state, phase, "failed"),
      challenge: status[:challenge],
      confirmation: status[:account],
      completion: completion,
      observe: phase in [:pending, :challenge, :failed],
      interval_ms: 2_000,
      retry: :resume,
      dismiss: :cancel,
      summary: status[:summary]
    })
  end

  defp authentication_view(_), do: {:error, :invalid_response}

  @doc "Projects an already-authorized saved connector observation into the shared sign-in view."
  def connection_sign_in(id, {:ok, %{phase: phase} = status}) do
    challenge =
      if phase == :pairing and is_binary(status[:qr]), do: %{type: :qr, value: status.qr}

    SignIn.view({:connector, id}, %{
      status: if(phase == :pairing, do: "pending", else: to_string(phase)),
      challenge: challenge,
      summary: status[:summary],
      observe: phase in [:pending, :pairing, :expired, :failed, :disconnected],
      interval_ms: 2_000,
      retry: :resume,
      dismiss: :detach
    })
  end

  def connection_sign_in(_, error), do: error

  @doc "Runs the provider's optional pre-disable hook while its connection is still available."
  @spec before_disable(map(), map(), keyword()) :: :ok | {:error, term()}
  def before_disable(%{provider: provider} = config, actor, opts \\ []) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider, opts),
         {:module, _} <- Code.ensure_loaded(bridge) do
      if function_exported?(bridge, :before_disable, 3),
        do: bridge.before_disable(config, actor, opts),
        else: :ok
    end
  end

  @spec authenticate(atom() | String.t(), map(), term(), map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  defp authenticate(provider, request, owner_id, actor, opts) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider, opts),
         true <- function_exported?(bridge, :authenticate, 5) || {:error, :unsupported} do
      bridge.authenticate(provider, request, owner_id, actor, opts)
    end
  end

  import Zaq.Engine.Messages, only: [is_present_message_id: 1]

  # `{:ok, receipt}` carries channel-assigned threading pointers (the delivered
  # message's id/anchor) back to the caller; bridges without receipts return `:ok`,
  # which `Zaq.Channels.Api` normalizes to `{:ok, %{}}`.
  @callback send_reply(term(), map()) :: :ok | {:ok, receipt :: map()} | {:error, term()}
  @doc """
  Purely projects a bridge error into `outcome`, allowlisted `reason` and optional
  bounded `provider_code` facts. Returns nil for unrecognized responses. This
  callback must not send, persist, or return raw provider payloads.
  """
  @callback delivery_observation(Outgoing.t(), term()) :: map() | nil
  @callback upsert_message(map() | atom() | String.t(), map(), map()) ::
              {:ok, map()} | {:error, term()}
  @callback send_typing(map() | atom() | String.t(), String.t(), map()) :: :ok | {:error, term()}

  @callback add_reaction(
              map() | atom() | String.t(),
              String.t(),
              String.t() | integer(),
              String.t(),
              map()
            ) :: :ok | {:error, term()}

  @callback remove_reaction(
              map() | atom() | String.t(),
              String.t(),
              String.t() | integer(),
              String.t(),
              map()
            ) :: :ok | {:error, term()}

  @callback subscribe_thread_reply(map(), String.t(), String.t()) :: :ok | {:error, term()}
  @callback unsubscribe_thread_reply(map(), String.t(), String.t()) :: :ok | {:error, term()}
  @callback conversation_key(Incoming.t()) :: String.t() | nil
  @callback outbound_conversation_key(String.t() | nil, String.t() | nil) :: String.t() | nil
  @callback open_dm_channel(String.t(), map()) :: {:ok, String.t()} | {:error, term()}
  @callback fetch_profile(String.t(), map()) :: {:ok, map()} | {:error, term()}
  @callback list_mailboxes(map(), map()) :: {:ok, [String.t()]} | {:error, term()}
  @callback handle_webhook(map(), map()) :: {:ok, term()} | {:error, term()}
  @callback channel_ingress_status(map()) :: {:ok, map()} | {:error, term()}
  @callback ensure_ingress_subscription(map(), map()) :: {:ok, map()} | {:error, term()}
  @callback list_ingress_subscriptions(map(), map()) :: {:ok, [map()]} | {:error, term()}
  @callback delete_ingress_subscription(map(), map()) :: {:ok, map()} | {:error, term()}
  @callback materialize_record(map(), map(), map()) :: {:ok, map()} | {:error, term()}
  @callback room_capabilities(map(), String.t()) :: {:ok, map()} | {:error, term()}
  @callback room_members(map(), String.t()) :: {:ok, map()} | {:error, term()}
  @callback fetch_room_message(map(), String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  @callback incoming_routing(map()) :: %{incoming?: boolean(), topics: [String.t()]}

  @optional_callbacks delivery_observation: 2,
                      send_typing: 3,
                      upsert_message: 3,
                      add_reaction: 5,
                      remove_reaction: 5,
                      subscribe_thread_reply: 3,
                      unsubscribe_thread_reply: 3,
                      handle_webhook: 2,
                      channel_ingress_status: 1,
                      ensure_ingress_subscription: 2,
                      list_ingress_subscriptions: 2,
                      delete_ingress_subscription: 2,
                      open_dm_channel: 2,
                      fetch_profile: 2,
                      list_mailboxes: 2,
                      conversation_key: 1,
                      outbound_conversation_key: 2,
                      materialize_record: 3,
                      room_capabilities: 2,
                      room_members: 2,
                      fetch_room_message: 3,
                      incoming_routing: 1

  defmacro __using__(_opts) do
    quote do
      defdelegate route_incoming_message(msg, pipeline_opts, actor, opts \\ []),
        to: Zaq.Channels.CommunicationBridge

      defdelegate receive_message(msg, opts \\ []),
        to: Zaq.Channels.CommunicationBridge

      defdelegate dispatch_message_rating(message_ref, rater_attrs, opts \\ []),
        to: Zaq.Channels.CommunicationBridge
    end
  end

  @doc "Delegates error interpretation to the selected communication bridge without affecting delivery."
  def delivery_observation(bridge, outgoing, response)
      when is_tuple(response) and tuple_size(response) in [2, 3] and elem(response, 0) == :error do
    observation =
      if bridge_supports?(bridge, :delivery_observation, 2),
        do: bridge.delivery_observation(outgoing, response)

    observation || common_delivery_observation(response)
  rescue
    _ -> common_delivery_observation(response)
  catch
    _kind, _ -> common_delivery_observation(response)
  end

  def delivery_observation(_bridge, _outgoing, _response), do: nil

  defp common_delivery_observation({:error, :timeout}),
    do: %{outcome: :unconfirmed, reason: :timeout}

  defp common_delivery_observation({:error, :missing_connection_details}),
    do: %{outcome: :failed, reason: :missing_configuration}

  defp common_delivery_observation({:error, {:unsupported_provider, _}}),
    do: %{outcome: :failed, reason: :unsupported_provider}

  defp common_delivery_observation(_response), do: %{outcome: :unconfirmed, reason: :unknown}

  @doc "Routes a verified materialization payload back to its source bridge."
  @spec materialize_record(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def materialize_record(request, opts \\ [])

  def materialize_record(request, opts) when is_map(request) do
    with :ok <- verified_materialization(opts),
         {:ok, provider} <- request_provider(request),
         {:ok, bridge} <- configured_bridge(provider, opts),
         {:ok, config} <- fetch_materialization_config(provider, request),
         true <- bridge_supports?(bridge, :materialize_record, 3) || {:error, :unsupported} do
      details =
        config
        |> materialization_connection_details(provider)
        |> Map.put(:config_opts, opts)

      bridge.materialize_record(config, request, details)
    end
  end

  defp fetch_materialization_config(provider, request) do
    case request_channel_config_id(request) do
      nil ->
        Bridge.fetch_channel_config(provider)

      id ->
        with {:ok, config} <- Bridge.fetch_channel_config_by_id(id),
             :ok <- ensure_materialization_provider(config, provider) do
          {:ok, config}
        end
    end
  end

  defp materialization_connection_details(config, provider) do
    if Map.get(config, :id) || Map.get(config, "id") do
      Bridge.fetch_connection_details_for_config(config)
    else
      Bridge.fetch_connection_details(provider)
    end
  end

  defp request_channel_config_id(request) do
    case Map.get(request, :channel_config_id) || Map.get(request, "channel_config_id") do
      value when value in [nil, ""] -> nil
      value -> value
    end
  end

  defp ensure_materialization_provider(config, provider) do
    config_provider = Map.get(config, :provider) || Map.get(config, "provider")

    if to_string(config_provider) == to_string(provider),
      do: :ok,
      else: {:error, :invalid_email_attachment_provider}
  end

  defp verified_materialization(opts) do
    if Keyword.get(opts, :materialization_verified) == true,
      do: :ok,
      else: {:error, :unverified_materialization_request}
  end

  defp configured_bridge(provider, opts) do
    case Bridge.bridge_for(provider, opts) do
      nil -> {:error, {:no_bridge, provider}}
      bridge -> {:ok, bridge}
    end
  end

  @doc "Sends typing indicator through the provider bridge."
  @spec send_typing(atom() | String.t(), String.t() | integer()) :: :ok | {:error, term()}
  def send_typing(provider, channel_id) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- Bridge.fetch_channel_config(provider),
         true <- bridge_supports?(bridge, :send_typing, 3) || :ok do
      bridge.send_typing(config, channel_id, Bridge.fetch_connection_details(provider))
    end
  end

  @doc "Returns the configured bridge's room query capabilities."
  def room_capabilities(config, channel_id, opts \\ []) do
    room_query(config, :room_capabilities, [config, channel_id], opts)
  end

  @doc "Returns a complete provider-normalized room membership snapshot."
  def room_members(config, channel_id, opts \\ []) do
    room_query(config, :room_members, [config, channel_id], opts)
  end

  @doc "Reads one provider message after verifying its exact room and identifier."
  def fetch_room_message(config, channel_id, message_id, opts \\ []) do
    room_query(config, :fetch_room_message, [config, channel_id, message_id], opts)
  end

  defp room_query(config, callback, args, opts) do
    provider = Map.get(config, :provider) || Map.get(config, "provider")

    with {:ok, bridge} <- Bridge.resolve_bridge(provider, opts),
         true <- bridge_supports?(bridge, callback, length(args)) do
      apply(bridge, callback, args)
    else
      _ -> {:error, :unsupported}
    end
  end

  @doc "Adds a reaction through the provider bridge."
  @spec add_reaction(atom() | String.t(), String.t() | integer(), String.t(), String.t()) ::
          :ok | {:error, term()}
  def add_reaction(provider, channel_id, message_id, emoji)
      when is_present_message_id(message_id) and is_binary(emoji) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- Bridge.fetch_channel_config(provider) do
      bridge.add_reaction(
        config,
        channel_id,
        message_id,
        emoji,
        Bridge.fetch_connection_details(provider)
      )
    end
  end

  @doc "Removes a reaction through the provider bridge."
  @spec remove_reaction(
          atom() | String.t(),
          String.t() | integer(),
          String.t() | integer(),
          String.t(),
          map()
        ) ::
          :ok | {:error, term()}
  def remove_reaction(provider, channel_id, message_id, emoji, opts \\ %{})

  def remove_reaction(provider, channel_id, message_id, emoji, opts)
      when is_present_message_id(message_id) and is_binary(emoji) and is_map(opts) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- Bridge.fetch_channel_config(provider) do
      bridge.remove_reaction(
        config,
        channel_id,
        message_id,
        emoji,
        Map.merge(Bridge.fetch_connection_details(provider), opts)
      )
    end
  end

  @doc "Subscribes to thread replies via provider bridge."
  @spec subscribe_thread_reply(atom() | String.t(), String.t(), String.t()) ::
          :ok | {:error, term()}
  def subscribe_thread_reply(provider, channel_id, thread_id)
      when is_binary(channel_id) and is_binary(thread_id) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- Bridge.fetch_channel_config(provider) do
      bridge.subscribe_thread_reply(config, channel_id, thread_id)
    end
  end

  @doc "Unsubscribes from thread replies via provider bridge."
  @spec unsubscribe_thread_reply(atom() | String.t(), String.t(), String.t()) ::
          :ok | {:error, term()}
  def unsubscribe_thread_reply(provider, channel_id, thread_id)
      when is_binary(channel_id) and is_binary(thread_id) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- Bridge.fetch_channel_config(provider) do
      bridge.unsubscribe_thread_reply(config, channel_id, thread_id)
    end
  end

  @doc "Synchronizes runtime processes when a channel config changes via Bridge resolution."
  @spec sync_config_runtime(map() | nil, map()) :: :ok | {:error, term()}
  def sync_config_runtime(before_config, %{provider: provider} = after_config) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider) do
      if bridge_supports?(bridge, :sync_runtime, 2) do
        bridge.sync_runtime(before_config, after_config)
      else
        fallback_sync_config_runtime(before_config, after_config)
      end
    end
  end

  @doc "Synchronizes an explicit runtime target; bare providers retain legacy connector lookup."
  @spec sync_provider_runtime(Bridge.runtime_target() | atom() | String.t(), keyword()) ::
          :ok | {:error, term()}
  def sync_provider_runtime(target, opts \\ [])

  def sync_provider_runtime(%{id: id, provider: provider, enabled: enabled} = config, opts)
      when is_integer(id) and id > 0 and is_binary(provider) and is_boolean(enabled) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider, opts) do
      Bridge.dispatch_provider_runtime_sync(bridge, config, opts)
    end
  end

  def sync_provider_runtime(config, _opts) when is_map(config),
    do: {:error, :invalid_runtime_config}

  def sync_provider_runtime({:provider, provider} = target, opts)
      when is_atom(provider) or is_binary(provider) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider, opts) do
      Bridge.dispatch_provider_runtime_sync(bridge, target, opts)
    end
  end

  def sync_provider_runtime(provider, opts) when is_atom(provider) or is_binary(provider) do
    with {:ok, config} <- Bridge.fetch_any_channel_config(provider),
         {:ok, bridge} <- Bridge.resolve_bridge(provider, opts) do
      Bridge.dispatch_provider_runtime_sync(bridge, config, opts)
    end
  end

  def sync_provider_runtime(_target, _opts), do: {:error, :invalid_runtime_config}

  @doc "Runs bridge-specific connection test for a channel config."
  @spec test_connection(map(), String.t()) :: {:ok, term()} | {:error, term()}
  def test_connection(%{provider: provider} = config, channel_id) when is_binary(channel_id) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         true <- bridge_supports?(bridge, :test_connection, 2) || {:error, :unsupported} do
      bridge.test_connection(config, channel_id)
    end
  end

  @doc "Handles a provider webhook delivery through the configured communication bridge."
  @spec handle_webhook(atom() | String.t(), map()) :: {:ok, term()} | {:error, term()}
  def handle_webhook(provider, payload) when is_map(payload) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         true <- bridge_supports?(bridge, :handle_webhook, 2) || {:error, :unsupported} do
      case Bridge.fetch_channel_config(provider) do
        {:ok, config} ->
          bridge.handle_webhook(config, payload)

        {:error, {:channel_not_configured, _}} ->
          {:ok,
           %{
             provider: to_string(provider),
             handled: false,
             dropped: true,
             drop_reason: :channel_disabled
           }}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc "Dispatches a webhook to the exact enabled connector selected by the callback URL."
  @spec handle_webhook(atom() | String.t(), map(), pos_integer()) ::
          {:ok, term()} | {:error, term()}
  def handle_webhook(provider, payload, config_id)
      when is_map(payload) and is_integer(config_id) and config_id > 0 do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- Bridge.fetch_channel_config(provider, config_id),
         true <- bridge_supports?(bridge, :handle_webhook, 2) || {:error, :unsupported} do
      bridge.handle_webhook(config, payload)
    end
  end

  @doc """
  Ensures provider ingress subscription through the configured communication bridge.

  This operation requires an enabled channel config (`fetch_channel_config/1`).
  """
  @spec ensure_ingress_subscription(atom() | String.t(), map()) :: {:ok, map()} | {:error, term()}
  def ensure_ingress_subscription(provider, params \\ %{}) when is_map(params) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- Bridge.fetch_channel_config(provider),
         true <-
           bridge_supports?(bridge, :ensure_ingress_subscription, 2) || {:error, :unsupported} do
      bridge.ensure_ingress_subscription(config, params)
    end
  end

  @doc """
  Lists provider ingress subscriptions through the configured communication bridge.

  This operation accepts any provider config, including disabled ones
  (`fetch_any_channel_config/1`), so operators can inspect subscriptions during
  disable/teardown workflows.
  """
  @spec list_ingress_subscriptions(atom() | String.t(), map()) ::
          {:ok, [map()]} | {:error, term()}
  def list_ingress_subscriptions(provider, params \\ %{}) when is_map(params) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- Bridge.fetch_any_channel_config(provider),
         true <-
           bridge_supports?(bridge, :list_ingress_subscriptions, 2) || {:error, :unsupported} do
      bridge.list_ingress_subscriptions(config, params)
    end
  end

  @doc """
  Deletes provider ingress subscription through the configured communication bridge.

  A supplied configuration map is used directly without Repo access. Legacy
  provider-only calls resolve any provider config (`fetch_any_channel_config/1`),
  including disabled ones, so teardown can still run after disablement.
  """
  @spec delete_ingress_subscription(map() | atom() | String.t(), map()) ::
          {:ok, map()} | {:error, term()}
  def delete_ingress_subscription(config_or_provider, params \\ %{})

  def delete_ingress_subscription(%{provider: provider} = config, params) when is_map(params) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         true <-
           bridge_supports?(bridge, :delete_ingress_subscription, 2) || {:error, :unsupported} do
      bridge.delete_ingress_subscription(config, params)
    end
  end

  def delete_ingress_subscription(provider, params) when is_map(params) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- Bridge.fetch_any_channel_config(provider),
         true <-
           bridge_supports?(bridge, :delete_ingress_subscription, 2) || {:error, :unsupported} do
      bridge.delete_ingress_subscription(config, params)
    end
  end

  defp fallback_sync_config_runtime(nil, %{enabled: true} = config),
    do: with_bridge_runtime(config, :start_runtime)

  defp fallback_sync_config_runtime(nil, %{enabled: false}), do: :ok

  defp fallback_sync_config_runtime(%{enabled: true}, %{enabled: false} = config),
    do: with_bridge_runtime(config, :stop_runtime)

  defp fallback_sync_config_runtime(%{enabled: false}, %{enabled: true} = config),
    do: with_bridge_runtime(config, :start_runtime)

  defp fallback_sync_config_runtime(_before, _after), do: :ok

  defp with_bridge_runtime(%{provider: provider} = config, fun)
       when fun in [:start_runtime, :stop_runtime] do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         true <- bridge_supports?(bridge, fun, 1) || :unsupported do
      apply(bridge, fun, [config])
    else
      :unsupported -> :ok
    end
  end

  # ── Conversation identity ────────────────────────────────────────────
  #
  # Identity (channel type + grouping key) is computed here in the channels
  # layer and carried on the data. Engine modules consume the stamped values
  # and never derive channel identity themselves.

  @doc """
  Canonical conversation channel type for a provider.

  Conversations are grouped under one channel type per transport family:
  inbound and outbound email share `"email:imap"`, the back office web UI is
  `"bo"`, and non-provider values fall back to `"api"`.
  """
  @spec conversation_channel_type(term(), keyword()) :: String.t()
  def conversation_channel_type(provider, opts \\ [])

  def conversation_channel_type(provider, opts) when is_atom(provider) and not is_nil(provider),
    do: conversation_channel_type(Atom.to_string(provider), opts)

  def conversation_channel_type(provider, _opts) when is_binary(provider) do
    case provider do
      "email" -> "email:imap"
      "email:smtp" -> "email:imap"
      "web" -> "bo"
      other -> other
    end
  end

  def conversation_channel_type(_provider, _opts), do: "api"

  @doc """
  Conversation grouping key for an incoming message, resolved by the channel's
  bridge when it defines one.

  Dispatches to the optional `conversation_key/1` bridge callback. Returns `nil`
  when the channel has no bridge-specific grouping — callers own the generic
  fallback (typically the author id). Resolves the bridge from application
  config only; the persist path must never hit `ChannelConfig`.
  """
  @spec conversation_key(Incoming.t(), String.t(), keyword()) :: String.t() | nil
  def conversation_key(incoming, channel_type, opts \\ [])

  def conversation_key(%Incoming{} = incoming, channel_type, opts) do
    case identity_bridge(channel_type, :conversation_key, 1, opts) do
      nil -> nil
      bridge -> bridge.conversation_key(incoming)
    end
  end

  @doc """
  Conversation grouping key for an outbound-first send on `platform`, resolved
  by the platform's bridge when it defines one.

  Platforms without the callback resolve to `nil`, meaning the send carries no
  conversation-inherited threading.
  """
  @spec outbound_conversation_key(term(), String.t() | nil, String.t() | nil, keyword()) ::
          String.t() | nil
  def outbound_conversation_key(platform, topic, subject, opts \\ []) do
    case identity_bridge(platform, :outbound_conversation_key, 2, opts) do
      nil -> nil
      bridge -> bridge.outbound_conversation_key(topic, subject)
    end
  end

  @doc """
  Conversation identity for an outbound-first send on `platform`.

  Returned as a map so the engine can consume it whole over the
  `:conversation_identity` event; `conversation_key` is `nil` when the
  platform defines no outbound grouping.
  """
  @spec outbound_conversation_identity(term(), String.t() | nil, String.t() | nil, keyword()) ::
          %{channel_type: String.t(), conversation_key: String.t() | nil}
  def outbound_conversation_identity(platform, topic, subject, opts \\ []) do
    %{
      channel_type: conversation_channel_type(platform, opts),
      conversation_key: outbound_conversation_key(platform, topic, subject, opts)
    }
  end

  @doc """
  Stamps the channel-computed conversation identity onto the incoming envelope
  as `metadata["conversation"]` (`%{"channel_type" => ..., "key" => ...}`).

  Called at the channel chokepoints (`route_incoming_message/5` and
  the `:conversation_identity` event) so
  every message reaching engine persistence already carries its identity.
  """
  @spec put_conversation_identity(Incoming.t(), keyword()) :: Incoming.t()
  def put_conversation_identity(%Incoming{} = msg, opts \\ []) do
    channel_type = conversation_channel_type(msg.provider, opts)
    key = conversation_key(msg, channel_type, opts)

    identity = %{
      "channel_type" => channel_type,
      "key" => key,
      "scoped" => is_nil(key) and channel_type not in ["api", "bo", "email:imap"],
      "channel_config_id" => msg.routing_context.channel_config_id,
      "channel_id" => ConversationIdentity.normalize(msg.channel_id),
      "thread_id" => ConversationIdentity.normalize(msg.thread_id),
      "participant_id" => ConversationIdentity.normalize(msg.author_id)
    }

    %{msg | metadata: Map.put(msg.metadata || %{}, "conversation", identity)}
  end

  defp identity_bridge(provider, fun, arity, opts) do
    case Bridge.bridge_for(provider, opts) do
      nil -> nil
      bridge -> if bridge_supports?(bridge, fun, arity), do: bridge, else: nil
    end
  end

  @doc """
  Builds and either dispatches or only fires the canonical Engine routing event.

  `acknowledge_response: true` preserves acknowledgement-only consumers: any
  non-error Event response is acknowledged when it carries no Outgoing. Explicit
  Engine errors still propagate. The default rejects unexpected response shapes.
  """
  @spec route_incoming_message(Incoming.t(), keyword(), map(), keyword()) ::
          Outgoing.t() | :ok | {:error, term()}
  def route_incoming_message(%Incoming{} = msg, pipeline_opts, actor, opts \\ [])
      when is_list(pipeline_opts) and is_map(actor) and is_list(opts) do
    node_router_module = Keyword.get(opts, :node_router, NodeRouter)

    msg =
      msg
      |> put_routing_context(opts)
      |> put_conversation_identity()

    msg
    |> build_incoming_routing_event(pipeline_opts, actor, opts)
    |> dispatch_incoming_routing_event(node_router_module, opts)
  end

  @doc "Delivers a normalized message to Engine without requesting an automated response."
  @spec receive_message(Incoming.t(), keyword()) :: :ok | {:error, term()}
  def receive_message(%Incoming{} = msg, opts \\ []) when is_list(opts) do
    node_router = Keyword.get(opts, :node_router, NodeRouter)

    event =
      msg
      |> put_routing_context(opts)
      |> Event.new(:engine,
        type: :sync,
        name: :incoming_message_received,
        opts: [action: :receive_incoming_message]
      )

    case node_router.dispatch(event) do
      %Event{response: {:ok, _}} -> :ok
      %Event{response: {:error, reason}} -> {:error, reason}
      _ -> {:error, :incoming_message_failed}
    end
  end

  @doc "Builds the canonical Engine request for channel-originated incoming routing."
  @spec build_incoming_routing_event(Incoming.t(), keyword(), map(), keyword()) :: Event.t()
  def build_incoming_routing_event(%Incoming{} = msg, pipeline_opts, actor, opts \\ [])
      when is_list(pipeline_opts) and is_map(actor) and is_list(opts) do
    event_opts =
      [action: :route_incoming_message, pipeline_opts: pipeline_opts]
      |> maybe_put_event_opt(:identity_opts, Keyword.get(opts, :identity_opts))
      |> maybe_put_event_opt(:identity_resolver, Keyword.get(opts, :identity_resolver))
      |> maybe_put_event_opt(:node_router, Keyword.get(opts, :node_router))
      |> maybe_put_event_opt(:agent_hop_type, Keyword.get(opts, :agent_hop_type))

    Event.new(msg, :engine,
      type: :sync,
      name: :incoming_message_routing_requested,
      opts: event_opts,
      actor: actor
    )
  end

  defp dispatch_incoming_routing_event(%Event{} = event, node_router_module, opts) do
    case node_router_module.dispatch(event) do
      %Event{response: {:error, _} = error} ->
        error

      %Event{next_hop: nil, assigns: %{"incoming_message_routing" => %{"mode" => "none"}}} ->
        no_answer_receipt(opts)

      %Event{response: %Outgoing{} = outgoing} ->
        outgoing

      %Event{response: {:ok, %Outgoing{} = outgoing}} ->
        outgoing

      %Event{response: {:ok, :duplicate_incoming}} ->
        no_answer_receipt(opts)

      %Event{request: %Outgoing{} = outgoing, response: :ok} ->
        outgoing

      %Event{response: response} ->
        acknowledge_routing_response(response, opts)

      response ->
        {:error, {:unexpected_response, response}}
    end
  end

  defp no_answer_receipt(opts) do
    if Keyword.get(opts, :include_routing_disposition, false), do: {:ok, :no_answer}, else: :ok
  end

  defp acknowledge_routing_response(response, _opts) when response in [:ok, nil], do: :ok

  defp acknowledge_routing_response(response, opts) do
    if Keyword.get(opts, :acknowledge_response, false) == true,
      do: :ok,
      else: {:error, {:unexpected_response, response}}
  end

  @doc """
  Dispatches a channel-originated message rating to the engine.

  `rater_attrs` is the origin-agnostic payload the engine's `:rate_message`
  action takes — the same map the back-office builds. Channels are responsible
  for mapping their provider's reaction vocabulary to a ZAQ rating *before*
  calling this; the engine never learns the rating came from a reaction.

  `message_ref` is `{:id, uuid}` when the caller already holds the message's
  primary key, or `{:source, reference}` for a Channels-normalized provider,
  connector, channel, source scope and external message identity.

  Returns the engine's response verbatim.
  """
  @spec dispatch_message_rating(
          {:id, String.t()} | {:source, map()},
          map(),
          keyword()
        ) :: {:ok, term()} | {:error, term()}
  def dispatch_message_rating(message_ref, rater_attrs, opts \\ [])
      when is_map(rater_attrs) and is_list(opts) do
    node_router_module = Keyword.get(opts, :node_router, NodeRouter)

    %{message_ref: message_ref, rater_attrs: rater_attrs}
    |> Event.new(:engine, opts: [action: :rate_message])
    |> node_router_module.dispatch()
    |> Map.fetch!(:response)
  end

  defp put_routing_context(%Incoming{} = msg, opts) do
    context =
      msg.routing_context
      |> Map.from_struct()
      # Connector provenance must be stamped from the bridge's configured
      # instance, never inherited from untrusted incoming metadata.
      |> Map.put(:channel_config_id, Keyword.get(opts, :channel_config_id))
      |> maybe_put_routing_context(
        :retrieval_channel_id,
        Keyword.get(opts, :retrieval_channel_id)
      )
      |> maybe_put_routing_context(:topic_id, Keyword.get(opts, :topic_id))
      |> RoutingContext.normalize()

    %{msg | routing_context: context}
  end

  defp maybe_put_routing_context(context, _key, nil), do: context
  defp maybe_put_routing_context(context, key, value), do: Map.put(context, key, value)

  defp maybe_put_event_opt(opts, _key, nil), do: opts
  defp maybe_put_event_opt(opts, key, value), do: Keyword.put(opts, key, value)

  defp bridge_supports?(bridge, fun, arity)
       when is_atom(bridge) and is_atom(fun) and is_integer(arity) do
    Code.ensure_loaded?(bridge) and function_exported?(bridge, fun, arity)
  end

  defp request_provider(request) do
    case Map.get(request, :provider) || Map.get(request, "provider") do
      provider when is_binary(provider) and provider != "" -> {:ok, provider}
      provider when is_atom(provider) and not is_nil(provider) -> {:ok, provider}
      _ -> {:error, {:invalid_materialization_request, :missing_provider}}
    end
  end
end
