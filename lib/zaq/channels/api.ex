defmodule Zaq.Channels.Api do
  @moduledoc """
  Channels role boundary for `Zaq.NodeRouter.dispatch/1` events.

  Responsibilities:

  - Handle channels-scoped event actions (`:web_ingress`, `:deliver_outgoing`, `:send_typing`,
    `:fetch_profile`, `:open_dm_channel`, runtime sync, bridge availability,
    connection testing, and generic `:invoke`).
  - Re-broadcast `{:broadcast, topic, message}` events over `Zaq.PubSub` (the
    `:broadcast` action) so engine-side producers (e.g. workflow run/step
    updates) reach BO LiveView subscribers without owning PubSub directly.
  - Execute validated HTTP requests through `Zaq.Channels.HttpClient` (the
    `:http_request` action), so agents never open a socket or hold a
    credential themselves.
  - Resolve provider bridge modules through `Zaq.Channels.Bridge`.
  - Delegate transport-specific behavior to bridge callbacks.
  - Derive public tool-step snapshots from canonical invocation facts on final
    delivery copies, after Engine finalization has consumed private evidence.

  Does not own provider runtime orchestration logic; that lives in
  `Zaq.Channels.CommunicationBridge` and bridge modules.
  """

  @behaviour Zaq.InternalBoundaries

  alias Zaq.Channels.{
    Bridge,
    CommunicationBridge,
    ConnectorRuntime,
    DataSourceBridge,
    WebBridge
  }

  alias Zaq.Accounts.BOActor
  alias Zaq.Channels.DeliveryConfirmation
  alias Zaq.Channels.HttpClient
  alias Zaq.Channels.Materializers.CommunicationMedia
  alias Zaq.Channels.MessageFormatter
  alias Zaq.Channels.Web.{Command, Context, Message}
  alias Zaq.ConnectorConfig.Settings
  alias Zaq.Contracts.Record
  alias Zaq.Contracts.ToolStep
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Engine.Messages.{Incoming, Outgoing}
  alias Zaq.Engine.Messages.Incoming.RoutingContext
  import Zaq.Engine.Messages, only: [is_present_message_id: 1]
  alias Zaq.Event
  alias Zaq.Events.Helper
  alias Zaq.Events.TrustedContext
  alias Zaq.HttpRequest
  alias Zaq.InternalBoundaries
  alias Zaq.NodeRouter

  @supported_update_intents [:status, :reasoning, :tool_call, :stream_delta]

  @impl true
  def handle_event(%Event{} = event, :channel_installation, _context) do
    response =
      if Keyword.get(event.opts, :confidential) == true,
        do: channel_installation(event.request, event.opts),
        else: {:error, :confidential_event_required}

    %{event | response: response}
  end

  def handle_event(
        %Event{request: %{payload: payload, context: %Context{} = web_context}} = event,
        :web_ingress,
        _context
      )
      when is_struct(payload, Message) or is_struct(payload, Command) do
    web_bridge = Keyword.get(event.opts, :web_bridge_module, WebBridge)

    response =
      with true <- event.actor == web_context.actor || {:error, :unauthorized},
           :ok <- authorize_history_transport(payload, web_context, event.opts),
           true <-
             (Code.ensure_loaded?(web_bridge) and
                function_exported?(web_bridge, :from_listener, 3)) ||
               {:error, :unsupported} do
        sink_opts = Keyword.put(event.opts, :context, web_context)
        config = Keyword.get(event.opts, :web_config, %{provider: "web"})
        web_bridge.from_listener(config, payload, sink_opts)
      end

    %{event | response: response}
  end

  def handle_event(%Event{} = event, :web_ingress, _context),
    do: %{event | response: {:error, :invalid_web_ingress}}

  def handle_event(
        %Event{request: %{provider: provider}} = event,
        :channel_connection_mode,
        _context
      ) do
    mode =
      case Bridge.provider_config(provider) do
        %{ingress_mode: mode} -> mode
        _ -> nil
      end

    %{event | response: {:ok, mode}}
  end

  def handle_event(
        %Event{
          request: %{channel_config_id: config_id, channel_id: channel_id, message_id: message_id}
        } = event,
        :channel_room_message,
        _context
      ) do
    response =
      with true <- Keyword.get(event.opts, :confidential) == true,
           %{user_id: user_id} when is_integer(user_id) <- event.actor,
           %{role: %{name: "super_admin"}} <- Zaq.Accounts.get_user(user_id),
           %ChannelConfig{enabled: true, archived_at: nil} = config <-
             ChannelConfig.get(config_id) do
        communication_bridge_module(event).fetch_room_message(
          config,
          channel_id,
          message_id,
          event.opts
        )
      else
        _ -> {:error, :unavailable}
      end

    %{event | response: response}
  end

  def handle_event(
        %Event{request: %{channel_config_id: config_id, channel_id: channel_id}} = event,
        :channel_room_capabilities,
        _context
      ) do
    response =
      with %ChannelConfig{enabled: true, archived_at: nil} = config <-
             ChannelConfig.get(config_id),
           {:ok, capabilities} <-
             communication_bridge_module(event).room_capabilities(
               config,
               channel_id,
               event.opts
             ) do
        {:ok, capabilities}
      else
        _ -> {:ok, %{members: false}}
      end

    %{event | response: response}
  end

  def handle_event(
        %Event{request: %{channel_config_id: config_id, channel_id: channel_id}} = event,
        :channel_room_members,
        _context
      ) do
    result =
      case ChannelConfig.get(config_id) do
        %ChannelConfig{enabled: true, archived_at: nil} = config ->
          bridge = communication_bridge_module(event)

          case bridge.room_capabilities(config, channel_id, event.opts) do
            {:ok, %{members: true}} ->
              bridge.room_members(config, channel_id, event.opts)

            {:ok, %{members: false}} ->
              {:error, :unsupported}

            {:error, _} = error ->
              error
          end

        _ ->
          {:error, :unsupported}
      end

    %{event | response: result}
  end

  # Only Engine's authorized history projection may supply these stored facts.
  # Unlike materialization this issues lazy capabilities without provider I/O.
  def handle_event(
        %Event{request: %{attachments: attachments}} = event,
        :hydrate_attachments,
        _context
      )
      when is_list(attachments) and length(attachments) <= 1000 do
    response =
      if Keyword.get(event.opts, :confidential) == true do
        context = %{actor: event.actor}
        {:ok, Enum.map(attachments, &CommunicationMedia.hydrate(&1, context))}
      else
        {:error, :confidential_event_required}
      end

    %{event | response: response}
  end

  def handle_event(%Event{} = event, :hydrate_attachments, _context),
    do: %{event | response: {:error, :invalid_attachment_batch}}

  def handle_event(%Event{request: request} = event, :materialize_record, _context)
      when is_map(request) do
    communication_bridge = communication_bridge_module(event)
    opts = Keyword.put(event.opts, :actor, event.actor)
    %{event | response: communication_bridge.materialize_record(request, opts)}
  end

  def handle_event(%Event{} = event, :deliver_outgoing, _context) do
    bridge_module = bridge_module(event)

    with {:ok, outgoing} <- outgoing_from_event(event),
         {:ok, bridge} <- resolve_bridge(bridge_module, outgoing.provider),
         {:ok, connection_details} <- delivery_connection(bridge_module, outgoing, event.opts) do
      formatted_outgoing =
        outgoing
        |> publish_tool_steps()
        |> maybe_attach_status_message_id()
        |> MessageFormatter.format_outgoing()

      response =
        formatted_outgoing
        |> bridge.send_reply(connection_details)
        |> normalize_delivery_response()

      observation = CommunicationBridge.delivery_observation(bridge, outgoing, response)

      %{
        event
        | response: DeliveryConfirmation.record(response, outgoing, observation, event.opts)
      }
    else
      {:error, reason} ->
        response = report_outgoing_failure(event, {:error, reason})
        %{event | response: response}
    end
  rescue
    exception ->
      report_outgoing_failure(event, {:error, :delivery_outcome_unknown})
      reraise exception, __STACKTRACE__
  catch
    kind, reason ->
      report_outgoing_failure(event, {:error, :delivery_outcome_unknown})
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  def handle_event(
        %Event{request: %{provider: provider, channel_id: channel_id} = request} = event,
        :send_typing,
        _context
      ) do
    bridge_module = bridge_module(event)

    with {:ok, bridge} <- resolve_bridge(bridge_module, provider),
         true <- supports_callback?(bridge, :send_typing, 3) || {:error, :unsupported},
         {:ok, config, details} <- identity_connection(bridge_module, provider, request) do
      %{event | response: bridge.send_typing(config, channel_id, details)}
    else
      {:error, reason} -> %{event | response: {:error, reason}}
    end
  end

  def handle_event(
        %Event{} = event,
        :upsert_message,
        _context
      ) do
    bridge_module = bridge_module(event)

    with {:ok, outgoing} <- upsert_outgoing_from_event(event),
         :ok <- validate_upsert_outgoing(outgoing),
         :ok <- validate_update_intent(upsert_update_intent(outgoing)),
         {:ok, bridge} <- resolve_bridge(bridge_module, outgoing.provider),
         true <- supports_callback?(bridge, :upsert_message, 3) || {:error, :unsupported},
         {:ok, config, details} <- upsert_connection(bridge_module, outgoing) do
      formatted_outgoing =
        outgoing
        |> maybe_attach_status_message_id()
        |> MessageFormatter.format_outgoing()

      response =
        bridge.upsert_message(config, outgoing_to_upsert_request(formatted_outgoing), details)

      %{event | response: response}
    else
      {:error, reason} -> %{event | response: {:error, reason}}
    end
  end

  def handle_event(
        %Event{request: %{provider: provider, author_id: author_id} = request} = event,
        :fetch_profile,
        _context
      ) do
    bridge_module = bridge_module(event)

    with {:ok, bridge} <- resolve_bridge(bridge_module, provider),
         true <- supports_callback?(bridge, :fetch_profile, 2) || {:error, :unsupported},
         {:ok, config, details} <- identity_connection(bridge_module, provider, request) do
      details = Map.merge(details, %{provider: provider, channel_config_id: config.id})
      details = Map.put(details, :profile_context, Map.get(request, :profile_context))
      %{event | response: bridge.fetch_profile(author_id, details)}
    else
      {:error, reason} -> %{event | response: {:error, reason}}
    end
  end

  def handle_event(
        %Event{request: %{provider: provider, author_id: author_id} = request} = event,
        :open_dm_channel,
        _context
      ) do
    bridge_module = bridge_module(event)

    with {:ok, bridge} <- resolve_bridge(bridge_module, provider),
         true <- supports_callback?(bridge, :open_dm_channel, 2) || {:error, :unsupported},
         {:ok, config, details} <- identity_connection(bridge_module, provider, request) do
      bot_user_id = Settings.jido_chat_bot_user_id(config)

      details =
        details
        |> Map.put(:provider, provider)
        |> Map.put(:bot_user_id, bot_user_id)

      %{event | response: bridge.open_dm_channel(author_id, details)}
    else
      {:error, reason} -> %{event | response: {:error, reason}}
    end
  end

  def handle_event(
        %Event{request: %{provider: provider, config: config_params}} = event,
        :list_mailboxes,
        _context
      )
      when is_map(config_params) do
    bridge_module = bridge_module(event)

    with {:ok, bridge} <- resolve_bridge(bridge_module, provider),
         true <- supports_callback?(bridge, :list_mailboxes, 2) || {:error, :unsupported} do
      config = Map.put(config_params, :provider, to_string(provider))
      details = bridge_module.fetch_connection_details(provider)
      %{event | response: bridge.list_mailboxes(config, details)}
    else
      {:error, reason} -> %{event | response: {:error, reason}}
    end
  end

  def handle_event(
        %Event{request: %{before_config: before_config, after_config: after_config}} = event,
        :sync_channel_runtime,
        _context
      ) do
    runtime_module = Keyword.get(event.opts, :runtime_module, CommunicationBridge)

    response =
      with :ok <- prepare_runtime_disable(before_config, after_config, event) do
        runtime_module.sync_config_runtime(
          ChannelConfig.to_runtime_config(before_config),
          ChannelConfig.to_runtime_config(after_config)
        )
      end

    %{event | response: response}
  end

  def handle_event(
        %Event{request: %{config: config}} = event,
        :sync_provider_runtime,
        _context
      ) do
    response =
      if Keyword.get(event.opts, :confidential) == true do
        runtime_module = Keyword.get(event.opts, :runtime_module, CommunicationBridge)
        runtime_module.sync_provider_runtime(config)
      else
        {:error, :confidential_event_required}
      end

    %{event | response: response}
  end

  def handle_event(
        %Event{request: %{provider: provider}} = event,
        :sync_provider_runtime,
        _context
      ) do
    runtime_module = Keyword.get(event.opts, :runtime_module, CommunicationBridge)
    %{event | response: runtime_module.sync_provider_runtime(provider)}
  end

  def handle_event(%Event{} = event, :connector_start_runtime, _context) do
    response =
      if Keyword.get(event.opts, :confidential) == true,
        do: ConnectorRuntime.execute_start(event.request),
        else: {:error, :confidential_event_required}

    %{event | response: response}
  end

  def handle_event(
        %Event{request: %{config: config}} = event,
        :connector_teardown_ingress,
        _context
      ) do
    response =
      if Keyword.get(event.opts, :confidential) == true,
        do: ConnectorRuntime.teardown_ingress(config, event.opts),
        else: {:error, :confidential_event_required}

    %{event | response: response}
  end

  def handle_event(
        %Event{request: %{before_config: before_config, after_config: after_config}} = event,
        :connector_sync_runtime,
        _context
      ) do
    response =
      if Keyword.get(event.opts, :confidential) == true do
        with :ok <- prepare_runtime_disable(before_config, after_config, event) do
          ConnectorRuntime.sync_runtime(before_config, after_config, event.opts)
        end
      else
        {:error, :confidential_event_required}
      end

    %{event | response: response}
  end

  def handle_event(
        %Event{request: %{before_config: before_config, after_config: after_config}} = event,
        :sync_data_source_runtime,
        _context
      ) do
    runtime_module = Keyword.get(event.opts, :runtime_module, DataSourceBridge)

    response =
      runtime_module.sync_config_runtime(
        ChannelConfig.to_runtime_config(before_config),
        ChannelConfig.to_runtime_config(after_config)
      )

    %{event | response: response}
  end

  def handle_event(
        %Event{request: %{provider: provider}} = event,
        :sync_data_source_provider_runtime,
        _context
      ) do
    runtime_module = Keyword.get(event.opts, :runtime_module, DataSourceBridge)
    %{event | response: runtime_module.sync_provider_runtime(provider)}
  end

  def handle_event(
        %Event{request: %{provider: provider, params: params}} = event,
        :data_source_auth_handshake,
        _context
      )
      when is_map(params) do
    data_source_module = Keyword.get(event.opts, :data_source_bridge_module, DataSourceBridge)
    %{event | response: data_source_module.auth_handshake(provider, params)}
  end

  def handle_event(
        %Event{request: %{provider: provider, params: params}} = event,
        :data_source_list_resources,
        _context
      )
      when is_map(params) do
    data_source_module = Keyword.get(event.opts, :data_source_bridge_module, DataSourceBridge)
    %{event | response: data_source_module.list_resources(provider, params)}
  end

  def handle_event(
        %Event{request: %{provider: provider, resource: resource, params: params}} = event,
        :data_source_download_resource,
        _context
      )
      when is_map(resource) and is_map(params) do
    data_source_module = Keyword.get(event.opts, :data_source_bridge_module, DataSourceBridge)
    %{event | response: data_source_module.download_resource(provider, resource, params)}
  end

  def handle_event(
        %Event{request: %{provider: provider, params: params}} = event,
        :data_source_setup_listener,
        _context
      )
      when is_map(params) do
    data_source_module = Keyword.get(event.opts, :data_source_bridge_module, DataSourceBridge)
    %{event | response: data_source_module.setup_listener(provider, params)}
  end

  def handle_event(
        %Event{request: %{provider: provider, params: params}} = event,
        :data_source_watch_item,
        _context
      )
      when is_map(params) do
    data_source_module = Keyword.get(event.opts, :data_source_bridge_module, DataSourceBridge)
    %{event | response: data_source_module.watch_item(provider, params)}
  end

  def handle_event(
        %Event{request: %{provider: provider, params: params}} = event,
        :data_source_unwatch_archived_item,
        _context
      )
      when is_map(params) do
    data_source_module = Keyword.get(event.opts, :data_source_bridge_module, DataSourceBridge)
    %{event | response: data_source_module.unwatch_archived_item(provider, params)}
  end

  def handle_event(
        %Event{request: %{provider: provider, params: params}} = event,
        :data_source_unwatch_item,
        _context
      )
      when is_map(params) do
    data_source_module = Keyword.get(event.opts, :data_source_bridge_module, DataSourceBridge)
    %{event | response: data_source_module.unwatch_item(provider, params)}
  end

  def handle_event(
        %Event{request: %{provider: provider, params: params}} = event,
        :data_source_list_source_scopes,
        _context
      )
      when is_map(params) do
    data_source_module = Keyword.get(event.opts, :data_source_bridge_module, DataSourceBridge)
    %{event | response: data_source_module.list_source_scopes(provider, params)}
  end

  def handle_event(
        %Event{request: %{provider: provider, params: params}} = event,
        :data_source_list_files,
        _context
      )
      when is_map(params) do
    data_source_module = Keyword.get(event.opts, :data_source_bridge_module, DataSourceBridge)

    %{
      event
      | response:
          data_source_module.list_files(provider, params, TrustedContext.from_event(event))
    }
  end

  def handle_event(
        %Event{request: %{provider: provider, params: params}} = event,
        :data_source_create_file,
        _context
      )
      when is_map(params) do
    data_source_module = Keyword.get(event.opts, :data_source_bridge_module, DataSourceBridge)

    %{
      event
      | response:
          data_source_module.create_file(provider, params, TrustedContext.from_event(event))
    }
  end

  def handle_event(
        %Event{request: %{provider: provider, params: params}} = event,
        :data_source_get_file,
        _context
      )
      when is_map(params) do
    data_source_module = Keyword.get(event.opts, :data_source_bridge_module, DataSourceBridge)

    %{
      event
      | response: data_source_module.get_file(provider, params, TrustedContext.from_event(event))
    }
  end

  def handle_event(
        %Event{request: %{record: %Record{} = record, params: params}} = event,
        :data_source_update_file,
        _context
      )
      when is_map(params) do
    data_source_module = Keyword.get(event.opts, :data_source_bridge_module, DataSourceBridge)

    %{
      event
      | response: data_source_module.update_file(record, params, TrustedContext.from_event(event))
    }
  end

  def handle_event(%Event{} = event, :data_source_update_file, _context) do
    %{event | response: {:error, {:invalid_request, :record_required}}}
  end

  def handle_event(
        %Event{request: %{record: %Record{} = record}} = event,
        :data_source_delete_file,
        _context
      ) do
    data_source_module = Keyword.get(event.opts, :data_source_bridge_module, DataSourceBridge)

    %{
      event
      | response: data_source_module.delete_file(record, TrustedContext.from_event(event))
    }
  end

  def handle_event(%Event{} = event, :data_source_delete_file, _context) do
    %{event | response: {:error, {:invalid_request, :record_required}}}
  end

  def handle_event(
        %Event{request: %{provider: provider, params: params}} = event,
        :data_source_search_files,
        _context
      )
      when is_map(params) do
    data_source_module = Keyword.get(event.opts, :data_source_bridge_module, DataSourceBridge)

    %{
      event
      | response:
          data_source_module.search_files(provider, params, TrustedContext.from_event(event))
    }
  end

  def handle_event(
        %Event{request: %{provider: provider, params: params}} = event,
        :data_source_download_document,
        _context
      )
      when is_map(params) do
    data_source_module = Keyword.get(event.opts, :data_source_bridge_module, DataSourceBridge)

    %{
      event
      | response:
          data_source_module.download_document(
            provider,
            params,
            TrustedContext.from_event(event)
          )
    }
  end

  def handle_event(
        %Event{request: %{provider: provider, params: params}} = event,
        :data_source_list_permissions,
        _context
      )
      when is_map(params) do
    data_source_module = Keyword.get(event.opts, :data_source_bridge_module, DataSourceBridge)

    %{
      event
      | response:
          data_source_module.list_permissions(
            provider,
            params,
            TrustedContext.from_event(event)
          )
    }
  end

  def handle_event(
        %Event{request: %{provider: provider, params: params}} = event,
        :data_source_replace_permissions,
        _context
      )
      when is_map(params) do
    data_source_module = Keyword.get(event.opts, :data_source_bridge_module, DataSourceBridge)

    %{
      event
      | response:
          data_source_module.replace_permissions(
            provider,
            params,
            TrustedContext.from_event(event)
          )
    }
  end

  def handle_event(
        %Event{request: %{record: %Zaq.Contracts.Record{} = record, changes: changes}} = event,
        :data_source_update_permissions,
        _context
      )
      when is_map(changes) do
    data_source_module = Keyword.get(event.opts, :data_source_bridge_module, DataSourceBridge)

    %{
      event
      | response:
          data_source_module.update_permissions(
            record,
            changes,
            TrustedContext.from_event(event)
          )
    }
  end

  def handle_event(
        %Event{request: %{provider: provider, params: params}} = event,
        :data_source_teardown_listener,
        _context
      )
      when is_map(params) do
    data_source_module = Keyword.get(event.opts, :data_source_bridge_module, DataSourceBridge)
    %{event | response: data_source_module.teardown_listener(provider, params)}
  end

  def handle_event(
        %Event{request: %{provider: provider, params: params}} = event,
        :data_source_channel_stats,
        _context
      )
      when is_map(params) do
    data_source_module = Keyword.get(event.opts, :data_source_bridge_module, DataSourceBridge)
    %{event | response: data_source_module.channel_stats(provider, params)}
  end

  def handle_event(
        %Event{request: %{provider: provider, params: params}} = event,
        :data_source_export_options,
        _context
      )
      when is_map(params) do
    data_source_module = Keyword.get(event.opts, :data_source_bridge_module, DataSourceBridge)
    %{event | response: data_source_module.export_options(provider, params)}
  end

  def handle_event(
        %Event{request: %{provider: provider, params: params}} = event,
        :data_source_sheet_inspect,
        _context
      )
      when is_map(params) do
    data_source_module = Keyword.get(event.opts, :data_source_bridge_module, DataSourceBridge)
    %{event | response: data_source_module.sheet_inspect(provider, params)}
  end

  def handle_event(
        %Event{request: %{provider: provider, params: params}} = event,
        :data_source_sheet_get,
        _context
      )
      when is_map(params) do
    data_source_module = Keyword.get(event.opts, :data_source_bridge_module, DataSourceBridge)
    %{event | response: data_source_module.sheet_get(provider, params)}
  end

  def handle_event(
        %Event{request: %{provider: provider, params: params}} = event,
        :data_source_sheet_create,
        _context
      )
      when is_map(params) do
    data_source_module = Keyword.get(event.opts, :data_source_bridge_module, DataSourceBridge)
    %{event | response: data_source_module.sheet_create(provider, params)}
  end

  def handle_event(
        %Event{request: %{provider: provider, params: params}} = event,
        :data_source_sheet_add_tab,
        _context
      )
      when is_map(params) do
    data_source_module = Keyword.get(event.opts, :data_source_bridge_module, DataSourceBridge)
    %{event | response: data_source_module.sheet_add_tab(provider, params)}
  end

  def handle_event(
        %Event{request: %{provider: provider, params: params}} = event,
        :data_source_sheet_update_values,
        _context
      )
      when is_map(params) do
    data_source_module = Keyword.get(event.opts, :data_source_bridge_module, DataSourceBridge)
    %{event | response: data_source_module.sheet_update_values(provider, params)}
  end

  def handle_event(
        %Event{request: %{provider: provider, params: params}} = event,
        :data_source_sheet_append_values,
        _context
      )
      when is_map(params) do
    data_source_module = Keyword.get(event.opts, :data_source_bridge_module, DataSourceBridge)
    %{event | response: data_source_module.sheet_append_values(provider, params)}
  end

  def handle_event(
        %Event{request: %{provider: provider, params: params}} = event,
        :data_source_sheet_clear_values,
        _context
      )
      when is_map(params) do
    data_source_module = Keyword.get(event.opts, :data_source_bridge_module, DataSourceBridge)
    %{event | response: data_source_module.sheet_clear_values(provider, params)}
  end

  def handle_event(
        %Event{request: %{provider: provider, params: params}} = event,
        :data_source_sheet_delete_tab,
        _context
      )
      when is_map(params) do
    data_source_module = Keyword.get(event.opts, :data_source_bridge_module, DataSourceBridge)
    %{event | response: data_source_module.sheet_delete_tab(provider, params)}
  end

  def handle_event(
        %Event{request: %{provider: provider, params: params}} = event,
        :data_source_oauth_authorize_url,
        _context
      )
      when is_map(params) do
    data_source_module = Keyword.get(event.opts, :data_source_bridge_module, DataSourceBridge)
    %{event | response: data_source_module.oauth_authorize_url(provider, params, event.opts)}
  end

  def handle_event(
        %Event{request: %{provider: provider, params: params}} = event,
        :data_source_oauth_exchange_code,
        _context
      )
      when is_map(params) do
    data_source_module = Keyword.get(event.opts, :data_source_bridge_module, DataSourceBridge)
    %{event | response: data_source_module.oauth_exchange_code(provider, params, event.opts)}
  end

  def handle_event(
        %Event{request: %{provider: provider, params: params}} = event,
        :data_source_oauth_refresh_token,
        _context
      )
      when is_map(params) do
    data_source_module = Keyword.get(event.opts, :data_source_bridge_module, DataSourceBridge)
    %{event | response: data_source_module.oauth_refresh_token(provider, params, event.opts)}
  end

  def handle_event(
        %Event{request: %{provider: provider}} = event,
        :data_source_oauth_token_endpoint,
        _context
      ) do
    data_source_module = Keyword.get(event.opts, :data_source_bridge_module, DataSourceBridge)
    %{event | response: data_source_module.oauth_token_endpoint(provider, event.opts)}
  end

  def handle_event(
        %Event{request: %{provider: provider}} = event,
        :data_source_oauth_default_scopes,
        _context
      ) do
    data_source_module = Keyword.get(event.opts, :data_source_bridge_module, DataSourceBridge)
    %{event | response: data_source_module.oauth_default_scopes(provider)}
  end

  def handle_event(
        %Event{request: %{type: type, provider: provider, payload: payload}} = event,
        :webhook_delivered,
        _context
      )
      when type in ["data_source", "conversation"] and is_map(payload) do
    {module_key, default_module} =
      if type == "data_source" do
        {:data_source_bridge_module, DataSourceBridge}
      else
        {:communication_bridge_module, CommunicationBridge}
      end

    handler_module = Keyword.get(event.opts, module_key, default_module)
    config_id = Map.get(event.request, :config_id)
    %{event | response: dispatch_webhook(handler_module, provider, payload, config_id)}
  end

  def handle_event(%Event{request: %{platform: platform}} = event, :bridge_available, _context)
      when is_binary(platform) do
    bridge_module = bridge_module(event)
    %{event | response: not is_nil(bridge_module.bridge_for(platform, event.opts))}
  end

  # Conversation identity is computed here on the channels node and consumed by
  # the engine — engine modules never call bridge functions directly.
  def handle_event(
        %Event{request: %{platform: platform, topic: topic, subject: subject}} = event,
        :conversation_identity,
        _context
      )
      when is_binary(platform) do
    communication_bridge = communication_bridge_module(event)

    %{
      event
      | response:
          communication_bridge.outbound_conversation_identity(
            platform,
            topic,
            subject,
            event.opts
          )
    }
  end

  def handle_event(
        %Event{request: %{incoming: %Incoming{} = incoming}} = event,
        :conversation_identity,
        _context
      ) do
    communication_bridge = communication_bridge_module(event)
    %{event | response: communication_bridge.put_conversation_identity(incoming, event.opts)}
  end

  def handle_event(
        %Event{request: %{provider: provider} = request} = event,
        :channel_capability_snapshot,
        _context
      ) do
    bridge_module = bridge_module(event)

    response =
      if function_exported?(bridge_module, :capability_snapshot, 2) do
        bridge_module.capability_snapshot(provider, request)
      else
        bridge_module.capability_snapshot(provider)
      end

    %{event | response: response}
  end

  def handle_event(%Event{} = event, :pair_linked_device, _context) do
    response =
      case Jido.Exec.run(Zaq.Channels.Actions.PairLinkedDevice, %{request: event.request}, %{
             actor: event.actor,
             confidential: event.opts[:confidential] == true,
             bridge_opts: event.opts
           }) do
        {:ok, %{result: result}} -> result
        {:error, _} = error -> error
      end

    %{event | response: response}
  end

  def handle_event(
        %Event{request: %{provider: provider}} = event,
        :channel_authentication_capability,
        _context
      ) do
    response =
      with :ok <- authorize_pairing_operator(event) do
        communication_bridge_module(event).authentication_capability(provider, event.opts)
      end

    %{event | response: response}
  end

  def handle_event(
        %Event{request: %{provider: provider} = request} = event,
        :channel_ingress_status,
        _context
      ) do
    bridge_module = bridge_module(event)

    with {:ok, bridge} <- resolve_bridge(bridge_module, provider),
         true <- supports_callback?(bridge, :channel_ingress_status, 1) || {:error, :unsupported},
         :ok <- authorize_pairing_status(provider, event),
         {:ok, config} <- selected_ingress_status_config(bridge_module, provider, request) do
      response =
        if supports_callback?(bridge, :channel_ingress_status, 2),
          do: bridge.channel_ingress_status(config, event.opts),
          else: bridge.channel_ingress_status(config)

      %{event | response: response}
    else
      {:error, reason} -> %{event | response: {:error, reason}}
    end
  end

  def handle_event(
        %Event{request: %{provider: provider, channel_config_id: id}} = event,
        :channel_retry_linked_device,
        _context
      ) do
    bridge_module = bridge_module(event)

    response =
      with :ok <- authorize_pairing_operator(event),
           true <- is_integer(id) and id > 0,
           %{ingress_mode: :linked_device} <- Bridge.provider_config(provider),
           {:ok, config} <- bridge_module.fetch_channel_config(provider, id),
           {:ok, bridge} <- resolve_bridge(bridge_module, provider) do
        bridge.sync_provider_runtime(config)
      else
        {:error, _} = error -> error
        _ -> {:error, :unsupported}
      end

    %{event | response: response}
  end

  def handle_event(
        %Event{request: %{provider: provider, params: params}} = event,
        :channel_ensure_ingress_subscription,
        _context
      )
      when is_map(params) do
    runtime_module = Keyword.get(event.opts, :runtime_module, CommunicationBridge)
    %{event | response: runtime_module.ensure_ingress_subscription(provider, params)}
  end

  def handle_event(
        %Event{request: %{provider: provider, params: params}} = event,
        :channel_delete_ingress_subscription,
        _context
      )
      when is_map(params) do
    runtime_module = Keyword.get(event.opts, :runtime_module, CommunicationBridge)
    %{event | response: runtime_module.delete_ingress_subscription(provider, params)}
  end

  def handle_event(
        %Event{request: %{config: %ChannelConfig{} = config, channel_id: channel_id}} = event,
        :test_connection,
        _context
      )
      when is_binary(channel_id) do
    bridge_module = bridge_module(event)

    with {:ok, bridge} <- resolve_bridge(bridge_module, config.provider),
         true <- supports_callback?(bridge, :test_connection, 2) || {:error, :unsupported} do
      %{event | response: bridge.test_connection(config, channel_id)}
    else
      {:error, reason} -> %{event | response: {:error, reason}}
    end
  end

  def handle_event(
        %Event{request: %{request: %HttpRequest{} = request}} = event,
        :http_request,
        _context
      ) do
    preparation_opts =
      if Keyword.get(event.opts, :confidential) == true,
        do: [action: :prepare_http_request, confidential: true],
        else: [action: :prepare_http_request]

    response =
      request
      |> Event.new(:engine, opts: preparation_opts)
      |> NodeRouter.dispatch()
      |> Map.fetch!(:response)
      |> case do
        {:ok, prepared} -> HttpClient.request(prepared)
        {:error, _reason, _message} = error -> error
        {:error, reason} -> {:error, reason}
        other -> {:error, {:invalid_preparation_response, other}}
      end

    %{event | response: response}
  end

  # A plain map never reaches the executor: only `Zaq.HttpRequest`
  # carries proof that the spec was validated.
  def handle_event(%Event{request: %{request: request}} = event, :http_request, _context)
      when is_map(request),
      do: %{event | response: {:error, {:invalid_request, :unvalidated_spec}}}

  def handle_event(%Event{} = event, :http_request, _context),
    do: %{event | response: {:error, {:invalid_request, :missing_http_request_spec}}}

  def handle_event(%Event{request: {:broadcast, topic, message}} = event, :broadcast, _context)
      when is_binary(topic) do
    Phoenix.PubSub.broadcast(Zaq.PubSub, topic, message)
    %{event | response: :ok}
  end

  def handle_event(%Event{} = event, :incoming_async_hop, _context),
    do: InternalBoundaries.invoke_request(event)

  def handle_event(%Event{} = event, :invoke, _context),
    do: InternalBoundaries.invoke_request(event)

  def handle_event(%Event{} = event, action, _context) do
    %{event | response: {:error, {:unsupported_action, action}}}
  end

  defp dispatch_webhook(module, provider, payload, nil),
    do: module.handle_webhook(provider, payload)

  defp dispatch_webhook(module, provider, payload, id) when is_integer(id) and id > 0 do
    if function_exported?(module, :handle_webhook, 3),
      do: module.handle_webhook(provider, payload, id),
      else: {:error, :unsupported_scoped_webhook}
  end

  defp dispatch_webhook(_module, _provider, _payload, _id),
    do: {:error, :invalid_connector_id}

  defp channel_installation(
         %{op: :installation, provider: provider, config: %{provider: configured}} = request,
         opts
       )
       when provider == configured do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider, opts),
         true <- supports_callback?(bridge, :installation, 2) || {:error, :unsupported} do
      bridge.installation(request, opts)
    end
  end

  defp channel_installation(_request, _opts), do: {:error, :invalid_request}

  defp outgoing_from_event(%Event{request: %Outgoing{} = outgoing}), do: {:ok, outgoing}
  defp outgoing_from_event(%Event{response: %Outgoing{} = outgoing}), do: {:ok, outgoing}
  defp outgoing_from_event(_event), do: {:error, {:invalid_request, :missing_outgoing_payload}}

  defp report_outgoing_failure(event, response) do
    case outgoing_from_event(event) do
      {:ok, outgoing} ->
        DeliveryConfirmation.record(
          response,
          outgoing,
          pre_send_observation(response),
          event.opts
        )

      _ ->
        response
    end
  end

  defp pre_send_observation({:error, {:no_bridge, _}}),
    do: %{outcome: :failed, reason: :unsupported_provider}

  defp pre_send_observation({:error, reason})
       when reason in [
              :missing_connection_details,
              :invalid_connector_id,
              :connector_mismatch,
              :channel_disabled,
              :channel_archived,
              :channel_config_not_found
            ],
       do: %{outcome: :failed, reason: :missing_configuration}

  defp pre_send_observation(_response), do: %{outcome: :unconfirmed, reason: :unknown}

  defp upsert_outgoing_from_event(%Event{request: %Outgoing{} = outgoing}), do: {:ok, outgoing}

  defp upsert_outgoing_from_event(%Event{request: request}) when is_map(request) do
    {:ok, map_to_upsert_outgoing(request)}
  end

  defp upsert_outgoing_from_event(_event),
    do: {:error, {:invalid_request, :missing_upsert_payload}}

  defp resolve_bridge(bridge_module, provider) when is_atom(bridge_module) do
    case bridge_module.bridge_for(provider) do
      nil -> {:error, {:no_bridge, provider}}
      bridge -> {:ok, bridge}
    end
  end

  defp identity_connection(bridge_module, provider, %{channel_config_id: id})
       when is_integer(id) and id > 0 do
    with {:ok, config} <- bridge_module.fetch_channel_config(provider, id) do
      {:ok, config, bridge_module.fetch_connection_details_for_config(config)}
    end
  end

  defp identity_connection(bridge_module, provider, %{channel_config_id: nil}),
    do: identity_connection(bridge_module, provider, %{})

  defp identity_connection(_bridge_module, _provider, %{channel_config_id: _}),
    do: {:error, :invalid_connector_id}

  defp identity_connection(bridge_module, provider, _request) do
    with {:ok, config} <- bridge_module.fetch_channel_config(provider) do
      {:ok, config, bridge_module.fetch_connection_details(provider)}
    end
  end

  defp delivery_connection(bridge_module, %Outgoing{provider: provider}, _opts)
       when provider in [:web, "web"],
       do: {:ok, bridge_module.fetch_connection_details(provider)}

  defp delivery_connection(
         bridge_module,
         %Outgoing{provider: provider, routing_context: %{channel_config_id: id}},
         _opts
       )
       when is_integer(id) and id > 0 do
    with {:ok, config} <- Bridge.fetch_channel_config_by_id(id),
         platform = to_string(Bridge.provider_to_bridge_key(config.provider) || config.provider),
         true <-
           (config.kind in [:retrieval, "retrieval"] and
              (platform == to_string(provider) or config.provider == to_string(provider))) ||
             {:error, :connector_mismatch} do
      {:ok, bridge_module.fetch_connection_details_for_config(config)}
    end
  end

  defp delivery_connection(
         _bridge_module,
         %Outgoing{routing_context: %{channel_config_id: id}},
         _opts
       )
       when not is_nil(id), do: {:error, :invalid_connector_id}

  defp delivery_connection(bridge_module, %Outgoing{provider: provider}, _opts) do
    case bridge_module.fetch_channel_config(provider) do
      {:ok, config} ->
        {:ok, bridge_module.fetch_connection_details_for_config(config)}

      {:error, {:channel_not_configured, _}} ->
        {:ok, bridge_module.fetch_connection_details(provider)}

      error ->
        error
    end
  end

  defp upsert_connection(bridge_module, %Outgoing{
         provider: provider,
         routing_context: %{channel_config_id: id}
       })
       when is_integer(id) and id > 0 do
    with {:ok, config} <- bridge_module.fetch_channel_config(provider, id) do
      {:ok, config, bridge_module.fetch_connection_details_for_config(config)}
    end
  end

  defp upsert_connection(_bridge_module, %Outgoing{routing_context: %{channel_config_id: id}})
       when not is_nil(id), do: {:error, :invalid_connector_id}

  defp upsert_connection(bridge_module, %Outgoing{provider: provider}) do
    with {:ok, config} <-
           normalize_upsert_config(provider, bridge_module.fetch_channel_config(provider)) do
      {:ok, config, bridge_module.fetch_connection_details_for_config(config)}
    end
  end

  defp supports_callback?(bridge, fun, arity)
       when is_atom(bridge) and is_atom(fun) and is_integer(arity) do
    Code.ensure_loaded?(bridge) and function_exported?(bridge, fun, arity)
  end

  defp authorize_history_transport(
         %Command{type: :conversation_history},
         %Context{consumer: :bo},
         opts
       ) do
    if Keyword.get(opts, :confidential) == true,
      do: :ok,
      else: {:error, :confidential_event_required}
  end

  defp authorize_history_transport(_payload, _context, _opts), do: :ok

  defp bridge_module(%Event{opts: opts}) when is_list(opts) do
    Keyword.get(opts, :bridge_module) || Keyword.get(opts, :communication_bridge_module, Bridge)
  end

  defp bridge_module(_event), do: Bridge

  defp communication_bridge_module(%Event{opts: opts}) when is_list(opts),
    do: Keyword.get(opts, :communication_bridge_module, CommunicationBridge)

  defp communication_bridge_module(_event), do: CommunicationBridge

  defp selected_ingress_status_config(bridge, provider, request) do
    case Bridge.provider_config(provider) do
      %{ingress_mode: :linked_device} ->
        id = request[:channel_config_id] || get_in(request, [:config, Access.key(:id)])

        if is_integer(id) and id > 0,
          do: bridge.fetch_channel_config(provider, id),
          else: {:error, :invalid_connector_id}

      _ ->
        ingress_status_config(bridge, provider, request)
    end
  end

  defp authorize_pairing_status(provider, event) do
    case Bridge.provider_config(provider) do
      %{ingress_mode: :linked_device} -> authorize_pairing_operator(event)
      _ -> :ok
    end
  end

  defp authorize_pairing_operator(%Event{actor: actor, opts: opts}) do
    with true <- Keyword.get(opts, :confidential) == true,
         {:ok, _user} <- BOActor.current_super_admin(actor) do
      :ok
    else
      _ -> {:error, :unauthorized}
    end
  end

  defp authorize_pairing_operator(_), do: {:error, :unauthorized}

  defp ingress_status_config(_bridge_module, _provider, %{config: %ChannelConfig{} = config}),
    do: {:ok, config}

  defp ingress_status_config(_bridge_module, _provider, %{config: config}) when is_map(config),
    do: {:ok, config}

  defp ingress_status_config(bridge_module, provider, %{channel_config_id: id}) do
    with {:ok, config} <- bridge_module.fetch_channel_config(provider, id) do
      {:ok, ChannelConfig.to_runtime_config(config)}
    end
  end

  defp ingress_status_config(bridge_module, provider, _request),
    do: bridge_module.fetch_channel_config(provider)

  defp validate_update_intent(nil), do: :ok

  defp validate_update_intent(intent) when is_atom(intent) do
    if intent in @supported_update_intents,
      do: :ok,
      else: {:error, :unsupported_update_intent}
  end

  defp validate_update_intent(intent) when is_binary(intent) do
    intent
    |> String.to_existing_atom()
    |> validate_update_intent()
  rescue
    ArgumentError -> {:error, :unsupported_update_intent}
  end

  defp validate_update_intent(_), do: {:error, :unsupported_update_intent}

  defp validate_upsert_outgoing(%Outgoing{} = outgoing) do
    metadata = if is_map(outgoing.metadata), do: outgoing.metadata, else: %{}
    request_id = Map.get(metadata, :request_id) || Map.get(metadata, "request_id")

    if Enum.all?(
         [outgoing.provider, outgoing.channel_id, request_id, outgoing.body],
         &Helper.present?/1
       ) do
      :ok
    else
      {:error, {:invalid_request, :missing_upsert_fields}}
    end
  end

  defp maybe_attach_status_message_id(%Outgoing{} = outgoing) do
    metadata = if is_map(outgoing.metadata), do: outgoing.metadata, else: %{}

    if Helper.present?(Map.get(metadata, :message_id) || Map.get(metadata, "message_id")) do
      outgoing
    else
      case Map.get(metadata, :status_message_id) || Map.get(metadata, "status_message_id") do
        message_id when is_present_message_id(message_id) ->
          %{outgoing | metadata: Map.put(metadata, :message_id, message_id)}

        _ ->
          %{outgoing | metadata: metadata}
      end
    end
  end

  defp outgoing_to_upsert_request(%Outgoing{} = outgoing) do
    metadata = if is_map(outgoing.metadata), do: outgoing.metadata, else: %{}

    %{
      provider: outgoing.provider,
      channel_id: outgoing.channel_id,
      thread_id: outgoing.thread_id,
      body: outgoing.body,
      request_id: Map.get(metadata, :request_id) || Map.get(metadata, "request_id"),
      assistant_message_id:
        Map.get(metadata, :assistant_message_id) || Map.get(metadata, "assistant_message_id"),
      session_id: Map.get(metadata, :session_id) || Map.get(metadata, "session_id"),
      intent_meta: Map.get(metadata, :intent_meta) || Map.get(metadata, "intent_meta"),
      update_intent: Map.get(metadata, :update_intent) || Map.get(metadata, "update_intent"),
      message_id: Map.get(metadata, :message_id) || Map.get(metadata, "message_id"),
      routing_context: outgoing.routing_context,
      format: Map.get(metadata, :format)
    }
    |> maybe_put_tool_steps(metadata)
  end

  defp map_to_upsert_outgoing(request) when is_map(request) do
    metadata =
      %{
        request_id: fetch(request, :request_id),
        session_id: fetch(request, :session_id),
        status_message_id: fetch(request, :status_message_id),
        assistant_message_id: fetch(request, :assistant_message_id),
        update_intent: fetch(request, :update_intent),
        intent_meta: fetch(request, :intent_meta),
        message_id: fetch(request, :message_id)
      }
      |> maybe_put_tool_steps(request)

    %Outgoing{
      provider: fetch(request, :provider),
      channel_id: fetch(request, :channel_id),
      thread_id: fetch(request, :thread_id),
      body: fetch(request, :body),
      routing_context: RoutingContext.normalize(fetch(request, :routing_context)),
      metadata: metadata
    }
  end

  defp upsert_update_intent(%Outgoing{} = outgoing) do
    metadata = if is_map(outgoing.metadata), do: outgoing.metadata, else: %{}
    Map.get(metadata, :update_intent) || Map.get(metadata, "update_intent")
  end

  defp fetch(map, key), do: Map.get(map, key) || Map.get(map, Atom.to_string(key))

  defp maybe_put_tool_steps(target, source) do
    case fetch(source, :tool_steps) do
      steps when is_list(steps) -> Map.put(target, :tool_steps, ToolStep.snapshot(steps))
      _ -> target
    end
  end

  defp publish_tool_steps(%Outgoing{metadata: %{tool_calls: calls}} = outgoing) do
    put_in(outgoing.metadata[:tool_steps], ToolStep.project(calls))
  end

  defp publish_tool_steps(outgoing), do: outgoing

  # Uniform deliver_outgoing contract: success is always `{:ok, receipt}`, where the
  # receipt carries channel-assigned threading pointers (empty for bridges that
  # return plain `:ok`).
  defp normalize_delivery_response(:ok), do: {:ok, %{}}
  defp normalize_delivery_response({:ok, receipt} = response) when is_map(receipt), do: response
  defp normalize_delivery_response(response), do: response

  defp normalize_upsert_config(provider, {:error, _reason}) when provider in [:web, "web"],
    do: {:ok, %{provider: "web"}}

  defp normalize_upsert_config(_provider, config), do: config

  defp prepare_runtime_disable(%{enabled: true} = before, %{enabled: false}, event) do
    runtime = Keyword.get(event.opts, :runtime_module, CommunicationBridge)

    result =
      with {:module, _} <- Code.ensure_loaded(runtime) do
        if function_exported?(runtime, :before_disable, 3),
          do:
            runtime.before_disable(
              ChannelConfig.to_runtime_config(before),
              event.actor,
              event.opts
            ),
          else: :ok
      end

    case result do
      :ok -> :ok
      {:error, reason} -> {:error, {:disable_failed, reason}}
      other -> {:error, {:disable_failed, {:unexpected_response, other}}}
    end
  rescue
    _ -> {:error, {:disable_failed, :preparation_unavailable}}
  catch
    :exit, _ -> {:error, {:disable_failed, :logout_unavailable}}
  end

  defp prepare_runtime_disable(_, _, _), do: :ok
end
