defmodule Zaq.Engine.Api do
  @moduledoc """
  Engine role boundary module used by `Zaq.NodeRouter.dispatch/1`.
  """

  @behaviour Zaq.InternalBoundaries

  alias Zaq.Accounts
  alias Zaq.Accounts.Administration
  alias Zaq.Accounts.BOActor
  alias Zaq.Accounts.People
  alias Zaq.Channels.Events, as: ChannelsEvents
  alias Zaq.Contracts.Record
  alias Zaq.Engine.Actions.ManageLiveUpdateSettings
  alias Zaq.Engine.Actions.ManageWidgetConnector
  alias Zaq.Engine.Actions.ResourcePolicies, as: PolicyActions
  alias Zaq.Engine.Actions.SaveEmailConnector
  alias Zaq.Engine.ActionSchedules
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Engine.ChannelHistoryAdmin
  alias Zaq.Engine.ChannelHistoryMembership
  alias Zaq.Engine.Connect
  alias Zaq.Engine.Connect.DeviceAttempts
  alias Zaq.Engine.Connect.OAuth
  alias Zaq.Engine.Connect.OAuth.Registry, as: OAuthBehaviourRegistry
  alias Zaq.Engine.Connect.OAuthAttempts
  alias Zaq.Engine.ConnectorLifecycle
  alias Zaq.Engine.Conversations
  alias Zaq.Engine.Conversations.MessageAuthor
  alias Zaq.Engine.Conversations.MessageDelivery
  alias Zaq.Engine.DataSources
  alias Zaq.Engine.DataSources.ResourceCatalog
  alias Zaq.Engine.EmailConnectorSettings
  alias Zaq.Engine.Extension
  alias Zaq.Engine.Extension.Actions, as: ExtensionActions
  alias Zaq.Engine.History.{CommunicationPolicy, Delivery}
  alias Zaq.Engine.HistoryIngress
  alias Zaq.Engine.IncomingMessageRouter
  alias Zaq.Engine.IncomingMessageRouting
  alias Zaq.Engine.LiveUpdateSettings
  alias Zaq.Engine.Messages.Incoming
  alias Zaq.Engine.Notifications
  alias Zaq.Engine.Notifications.WelcomeEmail
  alias Zaq.Engine.OutboundHttp
  alias Zaq.Engine.PeopleAuthGateway
  alias Zaq.Engine.PeopleConversations
  alias Zaq.Engine.PeopleGateway
  alias Zaq.Engine.ResourceLifecycle
  alias Zaq.Engine.Resources.Query, as: ResourcesQuery
  alias Zaq.Engine.Telemetry
  alias Zaq.Engine.Workflows
  alias Zaq.Event
  alias Zaq.Identity.ExecutionActor
  alias Zaq.InternalBoundaries
  alias Zaq.Oban.JobTracking
  alias Zaq.People.IdentityResolver
  alias Zaq.Permissions
  alias Zaq.ResourceLifecycle.Events, as: ResourceEvents
  alias Zaq.ResourcePolicies
  alias Zaq.System

  require ResourceEvents

  @policy_actions %{
    read_resource_policies: PolicyActions.Read,
    create_resource_policy: PolicyActions.Create,
    update_resource_policy: PolicyActions.Update,
    read_confidentiality_defaults: PolicyActions.ReadDefaults,
    update_confidentiality_defaults: PolicyActions.UpdateDefaults,
    list_resource_policy_visibility: PolicyActions.ListVisibilityGrants,
    grant_resource_policy_visibility: PolicyActions.GrantVisibility,
    revoke_resource_policy_visibility: PolicyActions.RevokeVisibility
  }
  @impl true
  def handle_event(%Event{} = event, action, _context) when ResourceEvents.is_action(action),
    do: ResourceLifecycle.handle_event(event, action)

  def handle_event(
        %Event{request: %{purpose: :portal_connect}} = event,
        :extension_health,
        _context
      ) do
    response =
      with true <- Keyword.get(event.opts, :confidential) == true,
           %{user_id: id} <- event.actor,
           %{id: ^id, must_change_password: true, role: %{name: "super_admin"}} <-
             Accounts.bootstrap_admin_pending_onboarding() do
        {:ok, Extension.snapshot(event.opts)}
      else
        _ -> {:error, :unauthorized}
      end

    %{event | response: response}
  end

  def handle_event(%Event{request: %{}} = event, :extension_health, _context) do
    response =
      with true <- Keyword.get(event.opts, :confidential) == true,
           {:ok, _user} <- BOActor.current_user(event.actor) do
        {:ok, Extension.snapshot(event.opts)}
      else
        _ -> {:error, :unauthorized}
      end

    %{event | response: response}
  end

  def handle_event(
        %Event{request: %{root_job_id: id} = request} = event,
        :get_job_status,
        _context
      )
      when is_integer(id) and id > 0 do
    opts = request |> Map.take([:wait_ms, :limit, :offset, :include_completed]) |> Map.to_list()
    %{event | response: JobTracking.status(id, event.actor, opts)}
  end

  def handle_event(%Event{} = event, :extension_enrollment, _context) do
    response =
      with true <- Keyword.get(event.opts, :confidential) == true,
           {:ok, %{role: %{name: "super_admin"}}} <- BOActor.current_user(event.actor) do
        case event.request do
          %{operation: operation} = request ->
            Extension.enrollment(operation, request, event.opts)

          _ ->
            {:error, :invalid_argument}
        end
      else
        _ -> {:error, :unauthorized}
      end

    %{event | request: nil, response: response}
  end

  def handle_event(%Event{} = event, :manage_live_update_settings, _context) do
    response =
      with true <- Keyword.get(event.opts, :confidential) == true,
           {:ok, %{result: result}} <-
             Jido.Exec.run(ManageLiveUpdateSettings, %{request: event.request}, %{
               actor: event.actor
             }) do
        result
      else
        _ -> {:error, :unauthorized}
      end

    %{event | response: response}
  end

  def handle_event(%Event{} = event, action, _context) when is_map_key(@policy_actions, action) do
    response =
      if event.opts[:confidential] == true do
        dispatch_policy_action(&ResourcePolicies.ready?/0, @policy_actions[action], event)
      else
        {:error, :unauthorized}
      end

    %{event | request: nil, response: response}
  end

  def handle_event(%Event{} = event, :resolve_live_update_policy, _context) do
    response =
      with true <- Keyword.get(event.opts, :confidential) == true,
           {:ok, _actor} <- ExecutionActor.validate(event.actor) do
        LiveUpdateSettings.resolve(event.request)
      else
        _ -> {:error, :unauthorized}
      end

    %{event | response: response}
  end

  def handle_event(%Event{} = event, :account_administration, _context) do
    response =
      with true <- Keyword.get(event.opts, :confidential) == true,
           %{operation: operation, params: params} <- event.request do
        case {operation, Administration.run(event.actor, operation, params)} do
          {:create_user, {:ok, user} = result} ->
            WelcomeEmail.deliver(user)
            result

          {_, result} ->
            result
        end
      else
        false -> {:error, :confidential_event_required}
        _ -> {:error, :invalid_request}
      end

    %{event | response: response}
  end

  def handle_event(%Event{} = event, :widget_connector_settings, _context) do
    response =
      with true <- Keyword.get(event.opts, :confidential) == true,
           {:ok, _user} <- BOActor.current_user(event.actor),
           {:ok, %{result: result}} <-
             Jido.Exec.run(ManageWidgetConnector, %{request: event.request}, %{
               actor: event.actor,
               opts: event.opts
             }) do
        result
      else
        _ -> {:error, :unauthorized}
      end

    %{event | response: response}
  end

  def handle_event(
        %Event{request: %{op: :snapshot, provider: provider} = request} = event,
        :email_connector_settings,
        _context
      ) do
    response =
      if confidential_email_settings_event?(event),
        do: EmailConnectorSettings.snapshot(provider, Map.get(request, :selected_config_id)),
        else: {:error, :confidential_event_required}

    %{event | response: response}
  end

  def handle_event(
        %Event{request: %{op: :save} = request} = event,
        :email_connector_settings,
        _context
      ) do
    response =
      if confidential_email_settings_event?(event) do
        case Jido.Exec.run(SaveEmailConnector, Map.delete(request, :op), %{
               actor: event.actor,
               opts: event.opts
             }) do
          {:ok, %{result: result}} -> result
          {:error, _} = error -> error
        end
      else
        {:error, :unauthorized}
      end

    %{event | response: response}
  end

  def handle_event(
        %Event{request: %{op: :set_default, id: id}} = event,
        :email_connector_settings,
        _context
      ) do
    response =
      if confidential_email_settings_event?(event),
        do: EmailConnectorSettings.set_default_smtp(id),
        else: {:error, :confidential_event_required}

    %{event | response: response}
  end

  def handle_event(%Event{} = event, :email_connector_settings, _context),
    do: %{event | response: {:error, :invalid_request}}

  def handle_event(%Event{} = event, :telemetry_load_llm_performance, _context) do
    filters = if is_map(event.request), do: event.request, else: %{}
    %{event | response: Telemetry.load_llm_performance(filters)}
  end

  def handle_event(%Event{} = event, :archive_channel_connector, _context) do
    response =
      with true <- Keyword.get(event.opts, :confidential) == true,
           {:ok, id} <- authenticated_user_id(event.actor),
           user when not is_nil(user) <- Accounts.get_user(id),
           true <- not user.must_change_password do
        ConnectorLifecycle.archive(event.request, event.actor, event.opts)
      else
        _ -> {:error, :unauthorized}
      end

    %{event | response: response}
  end

  def handle_event(%Event{} = event, :channel_conversations, _context) do
    response =
      case event.request do
        %{operation: :processing} = scope -> channel_processing_status(scope, event.opts)
        request -> channel_conversation_request(request)
      end

    %{event | response: response, next_hop: nil}
  end

  def handle_event(%Event{} = event, :people_conversations, _context) do
    response =
      if Keyword.get(event.opts, :confidential) == true,
        do: PeopleConversations.dispatch(event.request, event.opts),
        else: {:error, :confidential_event_required}

    %{event | response: response}
  end

  def handle_event(%Event{} = event, :channel_history_admin, _context) do
    response =
      with true <- Keyword.get(event.opts, :confidential) == true,
           {:ok, id} <- authenticated_user_id(event.actor),
           %{role: %{name: "super_admin"}} <- Accounts.get_user(id) do
        request =
          case event.request do
            %{op: op} = request when op in [:list, :detail, :message_changes, :refresh, :rate] ->
              Map.put(request, :actor, event.actor)

            other ->
              other
          end

        ChannelHistoryAdmin.dispatch(request)
      else
        _ -> {:error, :unauthorized}
      end

    %{event | response: response}
  end

  def handle_event(
        %Event{request: %Incoming{} = incoming} = event,
        :receive_incoming_message,
        _context
      ) do
    response =
      case CommunicationPolicy.kind(incoming) do
        {:ok, _} -> HistoryIngress.capture(incoming)
        {:error, :unsupported_history_kind} -> {:ok, :received}
      end

    %{event | response: response, next_hop: nil}
  end

  def handle_event(
        %Event{request: %Incoming{} = incoming} = event,
        :capture_incoming_history,
        _context
      ) do
    %{event | response: HistoryIngress.capture(incoming), next_hop: nil}
  end

  def handle_event(%Event{} = event, :capture_incoming_history, _context),
    do: %{event | response: {:error, :invalid_request}, next_hop: nil}

  def handle_event(%Event{request: delivered} = event, :capture_delivered_history, _context)
      when is_map(delivered) do
    %{event | response: HistoryIngress.capture_confirmed(delivered), next_hop: nil}
  end

  def handle_event(
        %Event{request: %{receipt: receipt, outgoing: outgoing}} = event,
        :record_delivery_confirmation,
        _context
      ) do
    %{event | response: Delivery.capture({:ok, receipt}, outgoing, event.opts)}
  end

  def handle_event(%Event{request: observation} = event, :record_delivery_observation, _context) do
    response =
      if Keyword.get(event.opts, :confidential) == true,
        do: MessageDelivery.record(observation, event.opts),
        else: {:error, :confidential_event_required}

    %{event | response: response, next_hop: nil}
  end

  def handle_event(%Event{request: reference} = event, :confirmed_history_delivery, _context) do
    %{event | response: HistoryIngress.confirmed_delivery?(reference), next_hop: nil}
  end

  def handle_event(
        %Event{request: membership} = event,
        :channel_history_membership_event,
        _context
      )
      when is_map(membership) do
    %{
      event
      | response: ChannelHistoryMembership.apply_event(membership),
        next_hop: nil
    }
  end

  def handle_event(%Event{} = event, :people_auth, _context) do
    response =
      if Keyword.get(event.opts, :confidential) == true do
        PeopleAuthGateway.dispatch(event.request, event.opts)
      else
        {:error, :confidential_event_required}
      end

    %{event | response: response}
  end

  def handle_event(%Event{} = event, :resolve_ai_runtime_credential, _context) do
    response =
      if Keyword.get(event.opts, :confidential) == true do
        with {:ok, actor} <- ExecutionActor.validate(event.actor),
             %{credential_id: credential_id} when is_integer(credential_id) and credential_id > 0 <-
               event.request do
          resolver =
            Keyword.get(
              event.opts,
              :ai_runtime_credentials_module,
              Zaq.Engine.Connect.AIRuntimeCredentials
            )

          resolver.resolve(credential_id, actor, event.opts)
        else
          {:error, _} = error -> error
          _ -> {:error, {:invalid_request, event.request}}
        end
      else
        {:error, :confidential_event_required}
      end

    %{event | response: response}
  end

  def handle_event(%Event{} = event, action, _context)
      when action in [:queue_execution_input, :consume_execution_input, :reject_execution_input] do
    response =
      if Keyword.get(event.opts, :confidential) == true and is_map(event.request) do
        execution_input_event(action, event.request, event.actor)
      else
        {:error, :confidential_event_required}
      end

    %{event | response: response}
  end

  def handle_event(%Event{} = event, :authorize_execution_control, _context) do
    response =
      if Keyword.get(event.opts, :confidential) == true and is_map(event.request) do
        Conversations.authorize_execution_control(
          event.request[:user_message_id],
          event.actor,
          event.request[:execution_id]
        )
      else
        {:error, :confidential_event_required}
      end

    %{event | response: response}
  end

  def handle_event(%Event{} = event, :admit_execution, _context) do
    response =
      with true <- Keyword.get(event.opts, :confidential) == true,
           %{binding: binding, content: content} <- event.request do
        Conversations.admit_execution(binding, event.actor, content)
      else
        _ -> {:error, :confidential_event_required}
      end

    %{event | response: hydrate_history_result(response, event)}
  end

  def handle_event(%Event{} = event, :execution_history, _context) do
    response =
      if Keyword.get(event.opts, :confidential) == true do
        history_opts =
          case event.request do
            %{after_cursors: cursors} -> [after_cursors: cursors]
            _ -> []
          end

        history_opts =
          Keyword.put(
            history_opts,
            :trusted_access_denial,
            Keyword.get(event.opts, :trusted_access_denial, false)
          )

        Conversations.execution_history(event.request, event.actor, history_opts)
      else
        {:error, :confidential_event_required}
      end

    %{event | response: hydrate_history_result(response, event)}
  end

  def handle_event(%Event{} = event, :prepare_execution_followup, _context) do
    response =
      if Keyword.get(event.opts, :confidential) == true and is_map(event.request),
        do: Conversations.prepare_execution_followup(event.request, event.actor),
        else: {:error, :confidential_event_required}

    %{event | response: response}
  end

  def handle_event(%Event{} = event, :reserve_answer_identity, _context) do
    response =
      with true <- Keyword.get(event.opts, :confidential) == true,
           %{user_message_id: id, finalization_token: token} <- event.request do
        Conversations.reserve_answer_identity(id, token,
          actor: event.actor,
          execution_id: event.request[:execution_id]
        )
      else
        _ -> {:error, :confidential_event_required}
      end

    %{event | response: response}
  end

  def handle_event(%Event{} = event, :finalize_incoming, _context) do
    response =
      with {:ok, _actor} <- ExecutionActor.validate(event.actor),
           %{
             user_message_id: user_message_id,
             finalization_token: finalization_token,
             outcome: outcome
           }
           when is_binary(user_message_id) and is_binary(finalization_token) and is_map(outcome) <-
             event.request do
        conversations_module = Keyword.get(event.opts, :conversations_module, Conversations)

        opts = [actor: event.actor] ++ Map.to_list(Map.take(event.request, [:execution_id]))
        conversations_module.finalize_incoming(user_message_id, finalization_token, outcome, opts)
      else
        {:error, reason} -> {:error, reason}
        other -> {:error, {:invalid_request, other}}
      end

    %{event | response: response}
  end

  def handle_event(%Event{} = event, :persist_message_history, _context) do
    case event.request do
      %{incoming: %Incoming{} = incoming, message: message} when is_map(message) ->
        conversations_module = Keyword.get(event.opts, :conversations_module, Conversations)
        %{event | response: conversations_module.persist_message_history(incoming, message)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :get_message_trace_artifact, _context) do
    with {:ok, user_id} <- authenticated_user_id(event.actor),
         user when not is_nil(user) <- Accounts.get_user(user_id) do
      conversations_module = Keyword.get(event.opts, :conversations_module, Conversations)
      %{event | response: conversations_module.get_authorized_trace_artifact(event.request, user)}
    else
      _ -> %{event | response: {:error, :unauthorized}}
    end
  end

  def handle_event(%Event{} = event, :noop, _context), do: event

  def handle_event(%Event{request: request} = event, :schedule_action, _context) do
    %{event | response: ActionSchedules.schedule_action(request, event.actor)}
  end

  def handle_event(
        %Event{request: %{mode: "query", resource_type: "resource_policy"}} = event,
        :query_resources,
        _context
      ) do
    run_policy_query(event, %{actor: event.actor}, &ResourcePolicies.ready?/0)
  end

  def handle_event(%Event{request: request} = event, :query_resources, _context) do
    context = %{actor: event.actor, skip_permissions: event.opts[:skip_permissions] == true}
    %{event | response: ResourcesQuery.execute(request, context)}
  end

  def handle_event(
        %Event{request: %{mode: "query", resource_type: "resource_policy"}} = event,
        :query_resource_policies,
        _context
      ) do
    run_policy_query(event, %{policy_bo_actor: event.actor}, &ResourcePolicies.ready?/0)
  end

  def handle_event(%Event{} = event, :query_resource_policies, _context),
    do: %{event | response: {:error, :invalid_resource_query}}

  def handle_event(%Event{request: binding} = event, :load_agent_history, _context) do
    %{event | response: Conversations.list_agent_history(binding)}
  end

  def handle_event(
        %Event{request: %{options: options, limit: limit}} = event,
        :agent_conversation_history,
        _context
      ) do
    %{event | response: Conversations.agent_history_with_windows(options, limit)}
  end

  def handle_event(
        %Event{request: %Incoming{} = incoming} = event,
        :agent_input_presentation,
        _context
      ) do
    %{event | response: {:ok, MessageAuthor.from_input(incoming)}}
  end

  def handle_event(
        %Event{request: %{key: key, value: value, dimensions: dimensions}} = event,
        :record_telemetry,
        _context
      ) do
    %{event | response: Telemetry.record(key, value, dimensions)}
  end

  def handle_event(%Event{request: %{agent_id: id}} = event, :agent_routing_usage, _context) do
    %{event | response: {:ok, IncomingMessageRouting.agent_usage(id)}}
  end

  def handle_event(
        %Event{request: %{platform: platform, config_id: config_id}} = event,
        :person_channel_platform_valid,
        _context
      ) do
    %{event | response: ChannelConfig.list_person_channel_configs(platform, config_id) != []}
  end

  def handle_event(%Event{request: %Incoming{}} = event, :route_incoming_message, _context),
    do: IncomingMessageRouter.route(event)

  def handle_event(%Event{} = event, :route_incoming_message, _context),
    do: %{event | response: {:error, {:invalid_request, event.request}}}

  def handle_event(%Event{} = event, :upsert_incoming_message_routing_rules, _context) do
    case event.request do
      %{rules: rules} = params ->
        opts = [
          raw_errors: Map.get(params, :raw_errors, false) || Map.get(params, "raw_errors", false)
        ]

        %{event | response: IncomingMessageRouting.apply_rule_commands(rules, opts)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(
        %Event{request: %{scopes: scopes}} = event,
        :get_incoming_message_routing_rules,
        _context
      )
      when is_list(scopes) and length(scopes) <= 100 do
    rules = Enum.map(scopes, &%{scope: &1, rule: IncomingMessageRouting.get_rule(&1)})
    %{event | response: {:ok, rules}}
  end

  def handle_event(%Event{} = event, :get_incoming_message_routing_rules, _context),
    do: %{event | response: {:error, :invalid_request}}

  def handle_event(%Event{} = event, :invoke, _context),
    do: InternalBoundaries.invoke_request(event)

  def handle_event(%Event{} = event, :get_person, _context) do
    case event.request do
      %{person_id: person_id} ->
        people_module = Keyword.get(event.opts, :people_module, People)
        %{event | response: people_module.get_person(person_id)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :people_command, _context) do
    case event.request do
      %{op: op, params: params} when is_atom(op) and is_map(params) ->
        %{event | response: PeopleGateway.dispatch(op, params)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :notify_person, _context) do
    case event.request do
      %{person_id: person_id, subject: subject, message: message} ->
        notifications_module = Keyword.get(event.opts, :notifications_module, Notifications)

        attrs =
          event.request
          |> Map.take([:subject, :message, :sender, :html_body, :metadata])
          |> Map.merge(%{subject: subject, message: message})

        opts = [channels_event_opts: [confidential: event.opts[:confidential] == true]]
        %{event | response: notifications_module.notify_person(person_id, attrs, opts)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :list_notification_logs, _context) do
    %{event | response: Notifications.list_logs(event.request, event.actor)}
  end

  def handle_event(%Event{} = event, :get_notification_log, _context) do
    case event.request do
      %{id: id} -> %{event | response: Notifications.get_log(id, event.actor)}
      _ -> %{event | response: {:error, :invalid_request}}
    end
  end

  def handle_event(%Event{} = event, :publish_admin_report, _context) do
    case event.request do
      %{report_id: report_id} ->
        opts = Keyword.take(event.opts, [:skip_permissions, :deliver, :node_router, :config])
        %{event | response: Notifications.publish_admin_report(report_id, opts)}

      _ ->
        %{event | response: {:error, :invalid_request}}
    end
  end

  def handle_event(%Event{} = event, :notify_users, _context) do
    case event.request do
      %{user_ids: user_ids, subject: subject, message: message} when is_list(user_ids) ->
        if valid_user_ids?(user_ids) do
          notifications_module = Keyword.get(event.opts, :notifications_module, Notifications)

          attrs =
            event.request
            |> Map.take([:subject, :message, :sender, :html_body, :metadata])
            |> Map.merge(%{subject: subject, message: message})

          opts =
            event.opts
            |> Keyword.take([:accounts_module, :people_module, :skip_permissions])
            |> Keyword.put(:actor, event.actor)

          %{event | response: notifications_module.notify_users(user_ids, attrs, opts)}
        else
          %{event | response: {:error, {:invalid_request, event.request}}}
        end

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :connect_get_active_grant, _context) do
    case event.request do
      params when is_map(params) ->
        connect_module = Keyword.get(event.opts, :connect_module, Connect)
        %{event | response: connect_module.get_active_grant(params)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :project_data_source_resources, _context) do
    response =
      case event do
        %Event{
          request: %{provider: provider, config_id: config_id, nodes: nodes} = request,
          opts: opts
        }
        when map_size(request) == 3 and is_binary(provider) and is_list(nodes) and
               is_list(opts) ->
          if Keyword.get(opts, :skip_permissions) == true and
               Keyword.get(opts, :confidential) == true do
            ResourceCatalog.upsert_nodes(provider, config_id, nodes, skip_permissions: true)
          else
            {:error, :unauthorized}
          end

        _ ->
          {:error, :invalid_request}
      end

    %{event | response: response}
  end

  def handle_event(
        %Event{request: %{provider: provider, config_id: config_id, changes: changes}} = event,
        :invalidate_data_source_resources,
        _context
      ) do
    response =
      if event.opts[:skip_permissions] == true and event.opts[:confidential] == true do
        ResourceCatalog.invalidate_nodes(provider, config_id, changes, skip_permissions: true)
      else
        {:error, :unauthorized}
      end

    %{event | response: response}
  end

  def handle_event(%Event{} = event, :upsert_data_source_watch_channel, _context) do
    case event.request do
      attrs when is_map(attrs) ->
        %{event | response: DataSources.upsert_watch_channel(attrs)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :resolve_data_source_watch_channel, _context) do
    case event.request do
      attrs when is_map(attrs) ->
        %{event | response: DataSources.resolve_watch_channel(attrs)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :process_data_source_watch_changes, _context) do
    case event.request do
      attrs when is_map(attrs) ->
        %{event | response: DataSources.process_watch_changes(attrs)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :mark_data_source_watch_channel_error, _context) do
    case event.request do
      %{watch_channel_id: id, reason: reason} ->
        %{event | response: DataSources.mark_watch_channel_error(id, reason)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :mark_data_source_watch_channel_stopped, _context) do
    case event.request do
      %{watch_channel_id: id} ->
        %{event | response: DataSources.mark_watch_channel_stopped(id)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(
        %Event{request: %{channel_config_id: id}} = event,
        :stop_config_watches,
        _context
      ) do
    %{event | response: DataSources.stop_config_watch_channels(id)}
  end

  def handle_event(
        %Event{request: %{channel_config_id: id}} = event,
        :reconcile_archived_config_watches,
        _context
      ) do
    %{event | response: DataSources.reconcile_archived_config_watches(id)}
  end

  def handle_event(%Event{} = event, :connect_fetch_credential, _context) do
    case event.request do
      %{credential_id: credential_id} ->
        connect_module = Keyword.get(event.opts, :connect_module, Connect)
        %{event | response: connect_module.fetch_credential(credential_id)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :prepare_http_request, _context) do
    case event.request do
      %Zaq.HttpRequest{} = request ->
        %{event | response: OutboundHttp.prepare(request, event_opts: event.opts)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :connect_list_credentials, _context),
    do: %{event | response: Connect.list_credentials()}

  def handle_event(%Event{} = event, :connect_oauth_behaviours, _context),
    do: %{event | response: OAuthBehaviourRegistry.public_entries()}

  def handle_event(%Event{} = event, :connect_change_credential, _context) do
    case event.request do
      %{credential: credential, attrs: attrs} when is_map(attrs) ->
        %{event | response: Connect.change_credential(credential, attrs)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :connect_create_credential, _context) do
    case event.request do
      %{attrs: attrs} when is_map(attrs) ->
        %{event | response: Connect.create_credential(attrs)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :connect_list_grants, _context) do
    case event.request do
      %{filters: filters, projection: :summary} when is_map(filters) ->
        %{event | response: Connect.list_grant_summaries(Map.to_list(filters))}

      %{filters: filters} when is_map(filters) ->
        %{event | response: Connect.list_grants(Map.to_list(filters))}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :connect_issue_grant, _context) do
    case event.request do
      %{attrs: attrs} when is_map(attrs) ->
        %{event | response: Connect.issue_grant(attrs)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :connect_update_grant_token_cache, _context) do
    case event.request do
      %{grant: grant, token_payload: token_payload} when is_map(token_payload) ->
        %{event | response: Connect.update_grant_token_cache(grant, token_payload)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :system_config_list_ai_provider_credentials, _context) do
    %{event | response: System.list_ai_provider_credentials()}
  end

  def handle_event(%Event{} = event, :system_config_get_ai_provider_credential, _context) do
    case event.request do
      %{id: id} -> %{event | response: System.get_ai_provider_credential(id)}
      other -> %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :system_config_get_ai_provider_credential_bang, _context) do
    case event.request do
      %{id: id} ->
        case System.get_ai_provider_credential(id) do
          nil -> %{event | response: {:error, :not_found}}
          credential -> %{event | response: {:ok, credential}}
        end

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :system_config_change_ai_provider_credential, _context) do
    case event.request do
      %{credential: credential, attrs: attrs} when is_map(attrs) ->
        %{event | response: System.change_ai_provider_credential(credential, attrs)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :system_config_create_ai_provider_credential, _context) do
    case event.request do
      %{attrs: attrs} when is_map(attrs) ->
        %{event | response: System.create_ai_provider_credential(attrs)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :system_config_update_ai_provider_credential, _context) do
    case event.request do
      %{credential: credential, attrs: attrs} when is_map(attrs) ->
        %{event | response: System.update_ai_provider_credential(credential, attrs)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :system_config_delete_ai_provider_credential, _context) do
    case event.request do
      %{credential: credential} ->
        %{event | response: System.delete_ai_provider_credential(credential)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :system_config_get_outbound_http_policy, _context),
    do: %{event | response: System.get_outbound_http_policy()}

  def handle_event(%Event{} = event, :system_config_save_outbound_http_policy, _context) do
    case event.request do
      %{changeset: changeset} -> %{event | response: System.save_outbound_http_policy(changeset)}
      other -> %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :system_config_list_http_credential_providers, _context),
    do: %{event | response: System.list_http_credential_providers()}

  def handle_event(%Event{} = event, :system_config_get_http_credential_provider_bang, _context) do
    case event.request do
      %{id: id} -> %{event | response: {:ok, System.get_http_credential_provider!(id)}}
      other -> %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :system_config_change_http_credential_provider, _context) do
    case event.request do
      %{provider: provider, attrs: attrs} when is_map(attrs) ->
        %{event | response: System.change_http_credential_provider(provider, attrs)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :system_config_create_http_credential_provider, _context) do
    case event.request do
      %{attrs: attrs} when is_map(attrs) ->
        %{event | response: System.create_http_credential_provider(attrs)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :system_config_update_http_credential_provider, _context) do
    case event.request do
      %{provider: provider, attrs: attrs} when is_map(attrs) ->
        %{event | response: System.update_http_credential_provider(provider, attrs)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :system_config_delete_http_credential_provider, _context) do
    case event.request do
      %{provider: provider} ->
        %{event | response: System.delete_http_credential_provider(provider)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :system_config_get_telemetry_config, _context),
    do: %{event | response: System.get_telemetry_config()}

  def handle_event(%Event{} = event, :system_config_get_people_access_config, _context),
    do: %{event | response: System.get_people_access_config()}

  def handle_event(%Event{} = event, :system_config_save_people_access_config, _context) do
    case event.request do
      %{attrs: attrs} -> %{event | response: System.save_people_access_config(attrs)}
      other -> %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :system_config_save_telemetry_config, _context) do
    case event.request do
      %{changeset: changeset} -> %{event | response: System.save_telemetry_config(changeset)}
      other -> %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :system_config_get_global_default_agent_id, _context) do
    include_none = is_map(event.request) and Map.get(event.request, :include_none, false) == true
    %{event | response: System.get_global_default_agent_id(include_none: include_none)}
  end

  def handle_event(%Event{} = event, :system_config_set_global_default_agent_id, _context) do
    case event.request do
      %{id: id} -> %{event | response: System.set_global_default_agent_id(id)}
      other -> %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :extension_action, _context),
    do: ExtensionActions.handle_event(event)

  def handle_event(%Event{} = event, :extension_action_completed, _context),
    do: ExtensionActions.deliver_completion(event)

  def handle_event(%Event{} = event, :system_config_get_grpc_max_message_bytes, _context),
    do: %{event | response: System.get_grpc_max_message_bytes()}

  def handle_event(
        %Event{request: %{mib: mib}} = event,
        :system_config_set_grpc_max_message_mib,
        _context
      ),
      do: %{event | response: System.set_grpc_max_message_mib(mib)}

  def handle_event(%Event{} = event, :system_config_set_grpc_max_message_mib, _context),
    do: %{event | response: {:error, :invalid_grpc_max_message_size}}

  def handle_event(%Event{} = event, :system_config_get_global_base_url, _context),
    do: %{event | response: System.get_global_base_url()}

  def handle_event(%Event{} = event, :system_config_set_global_base_url, _context) do
    case event.request do
      %{base_url: base_url} -> %{event | response: System.set_global_base_url(base_url)}
      other -> %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :system_config_get_system_language, _context),
    do: %{event | response: System.get_system_language()}

  def handle_event(%Event{} = event, :system_config_set_system_language, _context) do
    case event.request do
      %{language: language} -> %{event | response: System.set_system_language(language)}
      other -> %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :system_config_get_system_timezone, _context),
    do: %{event | response: System.get_system_timezone()}

  def handle_event(%Event{} = event, :system_config_set_system_timezone, _context) do
    case event.request do
      %{timezone: timezone} -> %{event | response: System.set_system_timezone(timezone)}
      other -> %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :system_config_get_skill_resource_config, _context),
    do: %{event | response: System.get_skill_resource_config()}

  def handle_event(%Event{} = event, :system_config_get_web_browsing_config, _context),
    do: %{event | response: System.get_web_browsing_config()}

  def handle_event(%Event{} = event, :system_config_save_web_browsing_config, _context) do
    case event.request do
      %{attrs: attrs} when is_map(attrs) ->
        %{event | response: System.save_web_browsing_config(attrs)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :system_config_list_skill_resource_data_sources, _context),
    do: %{event | response: {:ok, ChannelConfig.list_enabled_data_source_configs()}}

  def handle_event(%Event{} = event, :system_config_save_skill_resource_config, _context) do
    case event.request do
      %{attrs: attrs} when is_map(attrs) ->
        %{event | response: System.save_skill_resource_config(attrs)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :system_config_get_retrieval_config, _context),
    do: %{event | response: System.get_retrieval_config()}

  def handle_event(%Event{} = event, :system_config_get_embedding_config, _context),
    do: %{event | response: System.get_embedding_config()}

  def handle_event(%Event{} = event, :system_config_save_retrieval_config, _context) do
    case event.request do
      %{attrs: attrs} when is_map(attrs) ->
        %{event | response: System.save_retrieval_config(attrs)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :system_config_get_decision_model_config, _context) do
    %{event | response: System.get_decision_model_config()}
  end

  def handle_event(%Event{} = event, :system_config_get_transcription_model_config, _context) do
    %{event | response: System.get_transcription_model_config()}
  end

  def handle_event(%Event{} = event, :system_config_save_transcription_model_config, _context) do
    response =
      with true <- Keyword.get(event.opts, :confidential) == true,
           {:ok, %{role: %{name: role}}} when role in ["admin", "super_admin"] <-
             BOActor.current_user(event.actor) do
        case event.request do
          %{attrs: attrs} when is_map(attrs) -> System.save_transcription_model_config(attrs)
          _ -> {:error, :invalid_request}
        end
      else
        _ -> {:error, :unauthorized}
      end

    %{event | response: response}
  end

  def handle_event(%Event{} = event, :system_config_save_decision_model_config, _context) do
    case event.request do
      %{attrs: attrs} when is_map(attrs) ->
        %{event | response: System.save_decision_model_config(attrs)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :system_config_get_rag_model_config, _context) do
    case event.request do
      %{kind: kind} when kind in [:reranking, :decision] ->
        %{event | response: System.get_rag_model_config(kind)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :system_config_save_rag_model_config, _context) do
    case event.request do
      %{kind: kind, attrs: attrs} when kind in [:reranking, :decision] and is_map(attrs) ->
        %{event | response: System.save_rag_model_config(kind, attrs)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :system_config_get_operation_model_config, _context) do
    case event.request do
      %{kind: kind} when kind in [:translation, :small] ->
        %{event | response: System.get_operation_model_config(kind)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :system_config_save_operation_model_config, _context) do
    case event.request do
      %{kind: kind, attrs: attrs} when kind in [:translation, :small] and is_map(attrs) ->
        %{event | response: System.save_operation_model_config(kind, attrs)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :system_config_save_embedding_config, _context) do
    case event.request do
      %{changeset: changeset} -> %{event | response: System.save_embedding_config(changeset)}
      other -> %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :system_config_embedding_ready, _context),
    do: %{event | response: System.embedding_ready?()}

  def handle_event(%Event{} = event, :system_config_get_image_to_text_config, _context),
    do: %{event | response: System.get_image_to_text_config()}

  def handle_event(%Event{} = event, :system_config_save_image_to_text_config, _context) do
    case event.request do
      %{changeset: changeset} -> %{event | response: System.save_image_to_text_config(changeset)}
      other -> %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :system_config_connect_list_credentials, _context),
    do: %{event | response: Connect.list_credentials()}

  def handle_event(%Event{} = event, :system_config_connect_change_credential, context),
    do: handle_event(event, :connect_change_credential, context)

  def handle_event(%Event{} = event, :system_config_connect_update_credential, _context) do
    case event.request do
      %{credential: credential, attrs: attrs} when is_map(attrs) ->
        %{event | response: Connect.update_admin_credential(credential, attrs)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :system_config_connect_list_grants, _context) do
    case event.request do
      %{credential_id: credential_id} ->
        %{event | response: Connect.list_grant_summaries(credential_id: credential_id)}

      %{filters: filters} when is_map(filters) ->
        %{event | response: Connect.list_grant_summaries(Map.to_list(filters))}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(
        %Event{} = event,
        :system_config_connect_next_refresh_jobs_for_grants,
        _context
      ) do
    case event.request do
      %{grants: grants} when is_list(grants) ->
        %{event | response: Connect.next_refresh_jobs_for_grants(grants)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :system_config_connect_delete_grant, _context) do
    case event.request do
      %{credential_id: credential_id, grant_id: grant_id}
      when is_integer(credential_id) and credential_id > 0 and is_integer(grant_id) and
             grant_id > 0 ->
        %{event | response: Connect.remove_grant_for_credential(credential_id, grant_id)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :system_config_connect_schedule_refresh, _context) do
    case event.request do
      %{credential_id: credential_id, grant_id: grant_id}
      when is_integer(credential_id) and credential_id > 0 and is_integer(grant_id) and
             grant_id > 0 ->
        %{event | response: Connect.schedule_grant_refresh(credential_id, grant_id)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :connect_oauth_redirect_uri_for, _context) do
    case event.request do
      %{provider: provider} ->
        oauth_module = Keyword.get(event.opts, :connect_oauth_module, OAuth)
        %{event | response: oauth_module.redirect_uri_for(provider)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :connect_oauth_build_authorize_url, _context) do
    case event.request do
      %{credential: credential, context: context} when is_map(context) ->
        oauth_module = Keyword.get(event.opts, :connect_oauth_module, OAuth)
        %{event | response: oauth_module.build_authorize_url(credential, context)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :connect_oauth_start_global_configuration, _context) do
    case event.request do
      %{credential_id: credential_id, attrs: attrs}
      when is_integer(credential_id) and is_map(attrs) ->
        attempts_module = Keyword.get(event.opts, :connect_oauth_attempts_module, OAuthAttempts)

        %{
          event
          | response: attempts_module.start_global_configuration(credential_id, attrs)
        }

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :connect_device, _context) do
    response =
      if Keyword.get(event.opts, :confidential) == true do
        device_request(event.request, event.opts)
      else
        {:error, :confidential_event_required}
      end

    %{event | response: response}
  end

  def handle_event(%Event{} = event, :workflow, _context) do
    case event.request do
      %{action: "run.approve", run_id: run_id, person_id: person_id} = req ->
        decision = Map.get(req, :decision, %{})
        approved_by = to_string(person_id || "admin")

        %{
          event
          | response:
              handle_workflow_approve(run_id, person_id, decision, approved_by, event.opts)
        }

      %{action: "run.reject", run_id: run_id, person_id: person_id} = req ->
        reason = Map.get(req, :reason, "rejected")
        approved_by = to_string(person_id || "admin")

        %{
          event
          | response: handle_workflow_reject(run_id, person_id, reason, approved_by, event.opts)
        }

      %{action: action} when action in ["run.approve", "run.reject"] ->
        %{event | response: {:error, {:invalid_request, event.request}}}

      %{action: action, run_id: run_id}
      when action in [
             "run.started",
             "run.completed",
             "run.incomplete",
             "run.failed",
             "run.waiting",
             "run.cancelled"
           ] ->
        Workflows.broadcast_run_update(run_id)
        event

      _other ->
        event
    end
  end

  @doc """
  Handles all trigger management operations from the BO.

  Sub-routes on `event.request.action`:
  - `"list_with_runs"` — list all triggers with workflows and recent runs
  - `"create"` `%{attrs: map}` — create trigger
  - `"update"` `%{trigger: t, attrs: map}` — update trigger
  - `"delete"` `%{trigger: t}` — delete trigger
  - `"assign_workflow"` `%{trigger: t, workflow: w}` — link workflow
  - `"remove_workflow"` `%{trigger: t, workflow: w}` — unlink workflow
  - `"list_workflows"` — list all workflows (for assignment picker)
  """
  def handle_event(%Event{} = event, :trigger, _context) do
    case event.request do
      %{action: "list_with_runs"} ->
        %{event | response: Workflows.list_triggers_with_workflows_and_recent_runs()}

      %{action: "create", attrs: attrs} when is_map(attrs) ->
        %{event | response: Workflows.create_trigger(attrs)}

      %{action: "update", trigger: trigger, attrs: attrs} when is_map(attrs) ->
        %{event | response: Workflows.update_trigger(trigger, attrs)}

      %{action: "delete", trigger: trigger} ->
        %{event | response: Workflows.delete_trigger(trigger)}

      %{action: "assign_workflow", trigger: trigger, workflow: workflow} ->
        %{event | response: Workflows.assign_workflow_to_trigger(trigger, workflow)}

      %{action: "remove_workflow", trigger: trigger, workflow: workflow} ->
        %{event | response: Workflows.remove_workflow_from_trigger(trigger, workflow)}

      %{action: "list_workflows"} ->
        %{event | response: Workflows.list_workflows()}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(%Event{} = event, :rate_message, _context) do
    case event.request do
      %{message_ref: message_ref, rater_attrs: rater_attrs} when is_map(rater_attrs) ->
        conversations_module =
          Keyword.get(event.opts, :conversations_module, Conversations)

        %{event | response: handle_rate_message(conversations_module, message_ref, rater_attrs)}

      other ->
        %{event | response: {:error, {:invalid_request, other}}}
    end
  end

  def handle_event(
        %Event{request: %{action: :canonical_message} = request} = event,
        :conversation,
        _context
      ) do
    response =
      if Keyword.get(event.opts, :confidential) == true do
        Conversations.get_canonical_message(
          event.actor,
          request[:transcript_id],
          request[:message_id]
        )
      else
        {:error, :confidential_event_required}
      end

    %{event | response: response}
  end

  def handle_event(
        %Event{request: %{action: action} = request} = event,
        :conversation,
        _context
      )
      when action in [:display_history, :resolve_display_conversation] do
    response =
      with true <-
             Keyword.get(event.opts, :confidential) == true ||
               {:error, :confidential_event_required},
           {:ok, id} when is_integer(id) and id > 0 <- authenticated_user_id(event.actor),
           %Accounts.User{} = user <- Accounts.get_user(id) do
        case action do
          :display_history ->
            Conversations.display_history(request[:conversation_id], user)

          :resolve_display_conversation ->
            Conversations.resolve_display_conversation(request[:conversation_id], user)
        end
      else
        {:error, :confidential_event_required} = error -> error
        _ -> {:error, :unauthorized}
      end

    %{event | response: response}
  end

  def handle_event(%Event{} = event, :conversation, _context) do
    conversations_module = Keyword.get(event.opts, :conversations_module, Conversations)
    response = handle_conversation_request(event.request, conversations_module)

    %{event | response: response}
  end

  def handle_event(%Event{} = event, action, _context) do
    %{event | response: {:error, {:unsupported_action, action}}}
  end

  defp run_policy_query(event, context, ready?) do
    response =
      cond do
        event.opts[:confidential] != true -> {:error, :unauthorized}
        not ready?.() -> {:error, :resource_policies_unavailable}
        true -> ResourcesQuery.execute(event.request, context)
      end

    %{event | response: response}
  end

  defp dispatch_policy_action(ready?, action, event) do
    if ready?.() do
      action
      |> Jido.Exec.run(event.request, %{actor: event.actor})
      |> policy_action_result()
    else
      {:error, :resource_policies_unavailable}
    end
  end

  defp policy_action_result({:ok, _} = result), do: result
  defp policy_action_result({:error, reason}), do: PolicyActions.Contract.error(reason)

  defp channel_conversation_request(%{operation: :initialize} = scope) do
    with {:ok, person} <- IdentityResolver.resolve_channel_sender(scope),
         {:ok, details} <-
           initialize_channel_conversation(person, scope, Map.get(scope, :conversation_id)) do
      {:ok, Map.put(details, :person_id, person.id)}
    end
  end

  defp channel_conversation_request(%{operation: :history, conversation_id: id} = scope) do
    with {:ok, person} <- IdentityResolver.resolve_channel_sender(scope),
         {:ok, %{messages: messages}} <-
           Conversations.restore_channel_conversation(
             person,
             scope,
             id,
             Map.get(scope, :page, [])
           ) do
      {:ok, messages}
    end
  end

  defp channel_conversation_request(
         %{operation: :accepted_message, conversation_id: id, external_message_id: external_id} =
           scope
       )
       when is_binary(external_id) and byte_size(external_id) > 0 do
    with {:ok, person} <- IdentityResolver.resolve_channel_sender(scope),
         {:ok, %{messages: messages}} <-
           Conversations.restore_channel_conversation(person, scope, id,
             external_message_id: external_id,
             limit: 2
           ) do
      case messages do
        [%{role: role} = message] when role in ["user", "external"] -> {:ok, message}
        _ -> {:error, :message_not_found}
      end
    end
  end

  defp channel_conversation_request(
         %{operation: :prepare, incoming: %Incoming{} = incoming} = scope
       ) do
    with {:ok, person} <- IdentityResolver.resolve_channel_sender(scope),
         true <-
           incoming.author_id == scope.sender_id and
             incoming.routing_context.channel_config_id == scope.channel_config_id do
      Conversations.prepare_channel_input(person, incoming, Map.get(scope, :prompt_context))
    else
      false -> {:error, :invalid_request}
      error -> error
    end
  end

  defp channel_conversation_request(_request), do: {:error, :invalid_request}

  defp channel_processing_status(%{conversation_id: id} = scope, opts) when is_binary(id) do
    with {:ok, person} <- IdentityResolver.resolve_channel_sender(scope),
         {:ok, %{conversation: conversation}} <-
           Conversations.restore_channel_conversation(person, scope, id, limit: 1) do
      router = Keyword.get(opts, :node_router, Zaq.NodeRouter)

      event =
        Event.new(%{}, :agent,
          actor: %{person: IdentityResolver.person_payload(person)},
          opts: [action: :processing_status, confidential: true]
        )

      {:ok, aggregate_processing(router.dispatch_all(event), conversation)}
    end
  end

  defp channel_processing_status(_scope, _opts), do: {:error, :invalid_request}

  defp aggregate_processing({:ok, [_ | _] = events}, conversation) do
    states =
      Enum.flat_map(events, fn
        %Event{response: {:ok, entries}} when is_list(entries) ->
          Enum.map(entries, &conversation_processing(&1, conversation))

        _ ->
          [:unknown]
      end)

    cond do
      :active in states -> :active
      :unknown in states -> :unknown
      true -> :idle
    end
  end

  defp aggregate_processing(_result, _conversation), do: :unknown

  defp conversation_processing(%{user_message_id: id, status: status}, conversation)
       when status in [:active, :unknown] do
    case Conversations.get_conversation_message(conversation, id) do
      %{role: "user"} -> status
      _ -> :idle
    end
  end

  defp conversation_processing(_entry, _conversation), do: :unknown

  defp initialize_channel_conversation(_person, _scope, nil),
    do: {:ok, %{conversation_id: nil, created: false}}

  defp initialize_channel_conversation(person, scope, id) do
    with {:ok, _} <- Conversations.restore_channel_conversation(person, scope, id, limit: 1),
         do: {:ok, %{conversation_id: id, created: false}}
  end

  defp handle_conversation_request(%{action: :list, opts: opts}, module) when is_list(opts),
    do: module.list_conversations(opts)

  defp handle_conversation_request(%{action: :create, attrs: attrs}, module)
       when is_map(attrs),
       do: module.create_conversation(attrs)

  defp handle_conversation_request(
         %{action: :add_message, conversation: conversation, attrs: attrs},
         module
       )
       when is_map(attrs),
       do: module.add_message(conversation, attrs)

  defp handle_conversation_request(
         %{action: :add_message, conversation_id: conversation_id, attrs: attrs},
         module
       )
       when is_map(attrs),
       do: add_message_to_conversation(module, conversation_id, attrs)

  defp handle_conversation_request(%{action: :delete, conversation_id: id}, module),
    do: module.delete_conversation_by_id(id)

  defp handle_conversation_request(other, _module), do: {:error, {:invalid_request, other}}

  defp add_message_to_conversation(conversations_module, conversation_id, attrs) do
    case conversations_module.get_conversation(conversation_id) do
      %{} = conversation -> conversations_module.add_message(conversation, attrs)
      nil -> {:error, :conversation_not_found}
      {:error, _reason} = error -> error
      _ -> {:error, :conversation_unavailable}
    end
  end

  # Ratings reach the engine as an origin-agnostic payload: a message reference
  # plus the same `rater_attrs` map BO builds. The engine deliberately cannot
  # tell whether a rating came from a reaction or from the back-office — only
  # how the message is identified differs.
  #
  # `:message_id` is rejected rather than ignored: it would silently override the
  # message resolved from `message_ref` inside `MessageRating.changeset/2`.
  # Both initial admission and incremental reads arrive here after the owning
  # Conversations transaction has completed. Never dispatch while holding its locks.
  defp hydrate_history_result({:ok, %{kind: :canonical} = projection}, event) do
    attachments =
      Enum.flat_map(projection.messages, fn message ->
        Enum.map(message.attachments, fn descriptor ->
          %{
            descriptor: descriptor,
            transcript_id: message.transcript_id,
            message_id: message.message_id
          }
        end)
      end)

    with {:ok, results} <- hydrate_history_attachments(attachments, event) do
      {messages, []} =
        Enum.map_reduce(projection.messages, results, fn message, remaining ->
          {own_results, rest} = Enum.split(remaining, length(message.attachments))
          hydrated = Enum.zip_with(message.attachments, own_results, &hydrated_attachment/2)
          {Map.put(message, :attachments, hydrated), rest}
        end)

      {:ok, %{projection | messages: messages}}
    end
  end

  defp hydrate_history_result(result, _event), do: result

  defp hydrate_history_attachments(attachments, event) do
    attachments
    |> Enum.chunk_every(1000)
    |> Enum.reduce_while({:ok, []}, fn batch, {:ok, acc} ->
      case hydrate_attachment_batch(batch, event) do
        {:ok, results} -> {:cont, {:ok, acc ++ results}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp hydrate_attachment_batch(batch, event) do
    if Enum.any?(batch, &Map.has_key?(&1.descriptor, "attributes")) do
      opts = [
        actor: event.actor,
        node_router: Keyword.get(event.opts, :node_router, Zaq.NodeRouter)
      ]

      batch
      |> ChannelsEvents.build_and_dispatch_hydrate_attachments_event(opts)
      |> validate_hydration_response(length(batch))
    else
      {:ok, Enum.map(batch, fn _ -> {:error, :invalid_materialization_source} end)}
    end
  end

  defp validate_hydration_response(%{response: {:ok, results}}, count)
       when is_list(results) and length(results) == count do
    if Enum.all?(results, &valid_hydration_result?/1),
      do: {:ok, results},
      else: {:error, :attachment_hydration_unavailable}
  end

  defp validate_hydration_response(_response, _count),
    do: {:error, :attachment_hydration_unavailable}

  defp valid_hydration_result?({:ok, %Record{}}), do: true
  defp valid_hydration_result?({:error, reason}) when is_atom(reason), do: true
  defp valid_hydration_result?(_result), do: false

  defp hydrated_attachment(_descriptor, {:ok, record}), do: Record.metadata(record)

  defp hydrated_attachment(descriptor, {:error, _reason}),
    do: Map.put(descriptor, "materialization_status", "unavailable")

  defp execution_input_event(:queue_execution_input, request, actor),
    do:
      Conversations.queue_execution_input(
        request[:root_user_message_id],
        request[:binding],
        actor,
        content: request[:content],
        root_execution_id: request[:root_execution_id],
        closed_disposition: request[:closed_disposition] == true
      )

  defp execution_input_event(:reject_execution_input, request, actor),
    do:
      Conversations.reject_execution_input(
        request[:root_user_message_id],
        request[:user_message_id],
        actor,
        request[:reason],
        root_execution_id: request[:root_execution_id],
        execution_id: request[:execution_id]
      )

  defp execution_input_event(:consume_execution_input, request, actor),
    do:
      Conversations.consume_execution_input(
        request[:root_user_message_id],
        request[:user_message_id],
        actor,
        root_execution_id: request[:root_execution_id],
        execution_id: request[:execution_id]
      )

  defp handle_rate_message(conversations_module, message_ref, rater_attrs) do
    if smuggled_message_id?(rater_attrs) do
      {:error, {:invalid_request, %{rater_attrs: rater_attrs}}}
    else
      rate_by_message_ref(conversations_module, message_ref, rater_attrs)
    end
  end

  defp smuggled_message_id?(rater_attrs) do
    Map.has_key?(rater_attrs, :message_id) or Map.has_key?(rater_attrs, "message_id")
  end

  defp valid_user_ids?(user_ids) do
    Enum.all?(user_ids, &(is_integer(&1) and &1 > 0))
  end

  defp rate_by_message_ref(conversations_module, {:id, message_id}, rater_attrs) do
    conversations_module.rate_message_by_id(message_id, rater_attrs)
  end

  defp rate_by_message_ref(conversations_module, {:source, reference}, rater_attrs) do
    conversations_module.rate_message_by_source(reference, rater_attrs)
  end

  defp rate_by_message_ref(_conversations_module, other, _rater_attrs) do
    {:error, {:invalid_request, %{message_ref: other}}}
  end

  defp handle_workflow_approve(run_id, person_id, decision, approved_by, opts) do
    with run when not is_nil(run) <- Workflows.get_run(run_id),
         true <- permission_granted?(person_id, run, opts),
         approval when not is_nil(approval) <- Workflows.get_pending_approval(run.id) do
      Workflows.approve_step(run, approval, decision, approved_by)
    else
      false -> {:error, :unauthorized}
      nil -> {:error, {:invalid_request, %{run_id: run_id}}}
    end
  end

  defp handle_workflow_reject(run_id, person_id, reason, approved_by, opts) do
    with run when not is_nil(run) <- Workflows.get_run(run_id),
         true <- permission_granted?(person_id, run, opts),
         approval when not is_nil(approval) <- Workflows.get_pending_approval(run.id) do
      Workflows.reject_step(run, approval, reason, approved_by)
    else
      false -> {:error, :unauthorized}
      nil -> {:error, {:invalid_request, %{run_id: run_id}}}
    end
  end

  defp permission_granted?(nil, _run, opts), do: Keyword.get(opts, :skip_permissions, false)

  defp permission_granted?(person_id, run, _opts) do
    workflow = Workflows.get_workflow!(run.workflow_id)
    person = People.get_person(person_id)
    person != nil and Permissions.can?(person, :run, workflow)
  end

  defp confidential_email_settings_event?(%Event{actor: actor, opts: opts}) do
    Keyword.get(opts, :confidential) == true and match?({:ok, _}, BOActor.current_user(actor))
  end

  defp device_request(%{op: :start, credential_id: id, attrs: attrs}, opts)
       when (is_integer(id) or is_nil(id)) and is_map(attrs),
       do: DeviceAttempts.start_global_configuration(id, attrs, opts)

  defp device_request(%{op: :status, attempt_id: id}, opts),
    do: DeviceAttempts.status(id, :org, opts)

  defp device_request(%{op: :current, credential_id: id}, opts) when is_integer(id),
    do: DeviceAttempts.current(id, :org, opts)

  defp device_request(%{op: :cancel, attempt_id: id}, opts),
    do: DeviceAttempts.cancel(id, :org, opts)

  defp device_request(_, _), do: {:error, :invalid_request}

  defp authenticated_user_id(%{user_id: user_id}) when not is_nil(user_id), do: {:ok, user_id}
  defp authenticated_user_id(%{"user_id" => user_id}) when not is_nil(user_id), do: {:ok, user_id}
  defp authenticated_user_id(_actor), do: {:error, :unauthorized}
end
