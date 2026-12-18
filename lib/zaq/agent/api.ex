defmodule Zaq.Agent.Api do
  @moduledoc """
  Agent role boundary module used by `Zaq.NodeRouter.dispatch/1`.

  Handles the `:run_pipeline` action by normalizing caller identity into
  `Event.actor`, scoping the request, and dispatching to `Executor` with an
  explicitly selected configured agent. The action name is retained for compatibility.
  Attachment-only requests are normalized for explicitly selected agents before
  prompt validation so their media metadata reaches `Executor`.

  Channel messages may carry a resolved `%Incoming.person`; this boundary
  promotes that transport identity into the canonical execution actor.
  Channel execution requires an Engine admission binding before any status or
  execution side effect; internal runs with no provider do not require one.
  """

  @behaviour Zaq.InternalBoundaries

  require Logger

  alias Zaq.Agent

  alias Zaq.Agent.{
    ErrorMessage,
    Executor,
    HistorySync,
    MCP,
    PromptGuard,
    RequestControl,
    RuntimeSync,
    ServerManager,
    Status
  }

  alias Zaq.Agent.Tools.ActionContract
  alias Zaq.Agent.Tools.DataSource.{CreateDocument, ListDocuments}
  alias Zaq.Channels.EventNames
  alias Zaq.Contracts.CredentialMutation
  alias Zaq.Engine.Messages.{Incoming, Outgoing}
  alias Zaq.Event
  alias Zaq.EventHop
  alias Zaq.Events.TrustedContext
  alias Zaq.Identity.ExecutionActor
  alias Zaq.InternalBoundaries
  alias Zaq.Utils.ParseUtils

  @doc """
  Dispatches an agent-role event routed by `Zaq.NodeRouter`.

  Supported actions:

  - `:run_pipeline` — normalizes caller identity into `Event.actor`, then routes to
    `Executor.run/2` using `event.assigns["agent_selection"].agent_id`.
    Missing selection is an execution error, never a built-in agent fallback.

  - `:processing_status` — confidential, read-only canonical input references
    and processing states for the current Person, for Engine authorization/projection.

  - `:list_documents` and `:create_document` — execute the document Actions with
    the trusted event actor and route data-source operations to Channels.

  - `:invoke` — generic passthrough to `InternalBoundaries.invoke_request/1`.

  - `:mcp_test_list_tools` — proxies `MCP.test_list_tools/2` for the BO endpoint
    connectivity check. Expects `event.request` to be `%{endpoint_id: id}`.

  - `:configured_agent_updated` — delegates to `RuntimeSync.configured_agent_updated/3`.
    Expects `event.request` to carry `:id` (integer) and `:attrs` (map).

  - `:configured_agent_deleted` — delegates to `RuntimeSync.configured_agent_deleted/2`.
    Expects `event.request` to carry `:id` (integer).

  - `:connect_credential_mutated` — validates the secret-free Connect notification and
    synchronously asks the local `ServerManager` to fence and stop affected runtimes.

  - `:mcp_endpoint_updated` — delegates to `RuntimeSync.mcp_endpoint_updated/2`.
    Expects `event.request` to be a map with an `:action` key.

  - `:agent_skill_updated` — delegates to `RuntimeSync.agent_skill_updated/3`.
    Expects `event.request` to carry `:id` (integer) and `:attrs` (map).

  - `:agent_skill_deleted` — delegates to `RuntimeSync.agent_skill_deleted/2`.
    Expects `event.request` to carry `:id` (integer).

  - Any other action — returns `{:error, {:unsupported_action, action}}`.

  All clauses return the event struct with `response` set. Runtime errors from
  `RuntimeSync` are normalized to `{:error, {:action_failed, reason}}` unless
  they are already `{:error, {:invalid_request, _}}`.
  """
  @impl true
  def handle_event(%Event{} = event, :run_pipeline, _context) do
    case event.request do
      %Incoming{} = incoming ->
        with_history_session(event, &admit_pipeline(&1, incoming))

      other ->
        invalid_request_response(event, other)
    end
  end

  def handle_event(%Event{} = event, action, _context)
      when action in [:steer_request, :inject_request] do
    with_history_session(event, &control_input(&1, action))
  end

  def handle_event(%Event{} = event, :processing_status, _context),
    do: %{event | response: RequestControl.processing_status(event), next_hop: nil}

  def handle_event(%Event{} = event, :close_browser_session, _context) do
    response =
      if event.opts[:confidential] == true and is_map(event.request) do
        Jido.Exec.run(Zaq.Agent.Tools.Web.CloseBrowserSession, event.request, %{}, max_retries: 0)
      else
        {:error, :invalid_cleanup_event}
      end

    %{event | response: response}
  end

  def handle_event(%Event{request: params} = event, :list_documents, context)
      when is_map(params),
      do: run_document_action(event, ListDocuments, context)

  def handle_event(
        %Event{request: params, actor: %{user_id: user_id}} = event,
        :create_document,
        context
      )
      when is_map(params) and not is_nil(user_id),
      do: run_document_action(event, CreateDocument, context)

  def handle_event(%Event{} = event, :create_document, _context),
    do: %{event | response: {:error, :unauthorized}}

  def handle_event(%Event{} = event, :invoke, _context),
    do: InternalBoundaries.invoke_request(event)

  def handle_event(%Event{} = event, :connect_credential_mutated, _context) do
    server_manager = Keyword.get(event.opts, :server_manager_module, ServerManager)

    case CredentialMutation.validate(event.request) do
      :ok -> %{event | response: server_manager.invalidate_credential(event.request)}
      {:error, reason} -> %{event | response: {:error, {:invalid_request, reason}}}
    end
  end

  def handle_event(%Event{} = event, :mcp_test_list_tools, _context) do
    mcp_module = Keyword.get(event.opts, :mcp_module, MCP)

    case event.request do
      %{endpoint_id: endpoint_id} ->
        opts = mcp_test_opts(event.opts)
        %{event | response: mcp_module.test_list_tools(endpoint_id, opts)}

      other ->
        invalid_request_response(event, other)
    end
  end

  # Temporary: runtime replacement still enters through update action.
  # Stop is enough because servers restart lazily on next message.
  def handle_event(%Event{} = event, :configured_agent_updated, _context) do
    runtime_sync_module = Keyword.get(event.opts, :runtime_sync_module, RuntimeSync)

    case updated_request(event.request) do
      {:ok, id, attrs} ->
        %{
          event
          | response:
              normalize_action_error(runtime_sync_module.configured_agent_updated(id, attrs))
        }

      other ->
        invalid_request_response(event, other)
    end
  end

  def handle_event(%Event{} = event, :configured_agent_deleted, _context) do
    runtime_sync_module = Keyword.get(event.opts, :runtime_sync_module, RuntimeSync)

    case deleted_request(event.request) do
      {:ok, id} ->
        %{
          event
          | response: normalize_action_error(runtime_sync_module.configured_agent_deleted(id))
        }

      other ->
        invalid_request_response(event, other)
    end
  end

  def handle_event(%Event{} = event, :mcp_endpoint_updated, _context) do
    runtime_sync_module = Keyword.get(event.opts, :runtime_sync_module, RuntimeSync)

    case event.request do
      request when is_map(request) ->
        %{
          event
          | response: normalize_action_error(runtime_sync_module.mcp_endpoint_updated(request))
        }

      other ->
        invalid_request_response(event, other)
    end
  end

  def handle_event(%Event{} = event, :agent_skill_updated, _context) do
    runtime_sync_module = Keyword.get(event.opts, :runtime_sync_module, RuntimeSync)

    case updated_request(event.request) do
      {:ok, id, attrs} ->
        %{
          event
          | response: normalize_action_error(runtime_sync_module.agent_skill_updated(id, attrs))
        }

      other ->
        invalid_request_response(event, other)
    end
  end

  def handle_event(%Event{} = event, :agent_skill_deleted, _context) do
    runtime_sync_module = Keyword.get(event.opts, :runtime_sync_module, RuntimeSync)

    case deleted_request(event.request) do
      {:ok, id} ->
        %{
          event
          | response: normalize_action_error(runtime_sync_module.agent_skill_deleted(id))
        }

      other ->
        invalid_request_response(event, other)
    end
  end

  def handle_event(%Event{} = event, :system_config_agent_list_active_agents, _context) do
    %{event | response: Agent.list_active_agents()}
  end

  def handle_event(%Event{} = event, :authorize_scheduled_action, _context) do
    response =
      case event do
        %Event{actor: %{configured_agent_id: id}, request: %{action_key: key}} ->
          Agent.authorize_registered_tool(id, key)

        _ ->
          {:error, :action_not_authorized}
      end

    %{event | response: response}
  end

  def handle_event(%Event{} = event, :system_config_mcp_get_endpoint, _context) do
    case event.request do
      %{id: id} ->
        endpoint = MCP.get_mcp_endpoint!(id)
        %{event | response: {:ok, endpoint}}

      other ->
        invalid_request_response(event, other)
    end
  rescue
    Ecto.NoResultsError -> %{event | response: {:error, :not_found}}
  end

  def handle_event(%Event{} = event, :system_config_mcp_change_endpoint, _context) do
    case event.request do
      %{endpoint: endpoint, attrs: attrs} when is_map(attrs) ->
        %{event | response: MCP.change_mcp_endpoint(endpoint, attrs)}

      %{endpoint: endpoint} ->
        %{event | response: MCP.change_mcp_endpoint(endpoint)}

      other ->
        invalid_request_response(event, other)
    end
  end

  def handle_event(%Event{} = event, :system_config_mcp_filter_endpoints, _context) do
    case event.request do
      %{filters: filters, page: page, per_page: per_page} when is_map(filters) ->
        %{event | response: MCP.filter_mcp_endpoints(filters, page: page, per_page: per_page)}

      other ->
        invalid_request_response(event, other)
    end
  end

  def handle_event(%Event{} = event, :system_config_mcp_predefined_catalog, _context) do
    %{event | response: MCP.predefined_catalog()}
  end

  def handle_event(%Event{} = event, action, _context) do
    %{event | response: {:error, {:unsupported_action, action}}}
  end

  defp run_document_action(event, action, context) do
    trusted_context =
      event
      |> TrustedContext.from_event()
      |> Map.from_struct()
      |> Map.put(:event_opts, event.opts)
      |> Map.merge(Map.take(context || %{}, [:node_router]))

    response =
      ActionContract.execute(action, event.request, trusted_context, timeout: 0, max_retries: 0)

    %{event | response: response}
  end

  # Channels build assigns from JSON (string keys); in-process callers such as
  # the workflow `RunAgent` tool set an atom-keyed `:agent_selection`. Accept both
  # so configured selection is preserved across both entry points.
  defp selected_agent_id(assigns) when is_map(assigns) do
    case Map.get(assigns, "agent_selection") || Map.get(assigns, :agent_selection) do
      %{"agent_id" => id} -> configured_agent_id(id)
      %{agent_id: id} -> configured_agent_id(id)
      _ -> nil
    end
  end

  defp selected_agent_id(_), do: nil

  defp configured_agent_id(value) do
    case ParseUtils.parse_int_strict(value) do
      {:ok, id} when id > 0 -> value
      _ -> nil
    end
  end

  defp normalize_selected_agent_attachment_input(
         %Incoming{content: nil, attachments: [_ | _]} = incoming,
         assigns
       ) do
    if selected_agent_id(assigns), do: %{incoming | content: ""}, else: incoming
  end

  defp normalize_selected_agent_attachment_input(%Incoming{} = incoming, _assigns), do: incoming

  defp mcp_test_opts(opts) when is_list(opts) do
    case Keyword.get(opts, :mcp_test_opts, []) do
      list when is_list(list) -> list
      _ -> []
    end
  end

  defp updated_request(%{} = request) do
    with {:ok, id} when is_integer(id) <- fetch_key(request, :id),
         {:ok, attrs} when is_map(attrs) <- fetch_key(request, :attrs) do
      {:ok, id, attrs}
    else
      _ -> request
    end
  end

  defp updated_request(other), do: other

  defp deleted_request(%{} = request) do
    case fetch_key(request, :id) do
      {:ok, id} when is_integer(id) -> {:ok, id}
      _ -> request
    end
  end

  defp deleted_request(other), do: other

  defp fetch_key(request, key) when is_map(request) and is_atom(key) do
    cond do
      Map.has_key?(request, key) -> {:ok, Map.get(request, key)}
      Map.has_key?(request, Atom.to_string(key)) -> {:ok, Map.get(request, Atom.to_string(key))}
      true -> :error
    end
  end

  defp request_id_request(request) when is_map(request) do
    case fetch_key(request, :request_id) do
      {:ok, request_id} when is_binary(request_id) and request_id != "" -> {:ok, request_id}
      _ -> {:error, :missing_request_id}
    end
  end

  defp request_id_request(_), do: {:error, :missing_request_id}

  defp content_request(request) when is_map(request) do
    case fetch_key(request, :content) do
      {:ok, content} when is_binary(content) and content != "" -> {:ok, content}
      _ -> {:error, :missing_content}
    end
  end

  defp normalize_action_error({:error, {:invalid_request, _} = reason}), do: {:error, reason}
  defp normalize_action_error({:error, reason}), do: {:error, {:action_failed, reason}}
  defp normalize_action_error(other), do: other

  defp run_pipeline(event, incoming, projection) do
    status_mod = Keyword.get(event.opts, :status_module, Status)
    node_router_mod = Keyword.get(event.opts, :node_router, Zaq.NodeRouter)

    incoming = normalize_selected_agent_attachment_input(incoming, event.assigns)
    prompt_guard_mod = Keyword.get(event.opts, :prompt_guard, PromptGuard)

    case prompt_guard_mod.validate(incoming.content) do
      {:error, _reason} ->
        incoming =
          status_mod.broadcast(incoming, :validating, "Checking your request…", node_router_mod)

        maybe_dispatch_return_hop(event, incoming, guard_error_outgoing(incoming))

      {:ok, _} ->
        case RequestControl.queue_incoming(
               event,
               incoming,
               projection,
               conversation_binding(event.assigns),
               selected_agent_id(event.assigns)
             ) do
          :not_active ->
            incoming =
              status_mod.broadcast(
                incoming,
                :validating,
                "Checking your request…",
                node_router_mod
              )

            dispatch_pipeline(event, incoming)

          {:queued, outgoing} ->
            %{event | response: outgoing, next_hop: nil}

          {:followup, disposition} ->
            dispatch_followup_session(event, incoming, disposition)

          {:error, reason} ->
            %{event | response: {:error, reason}, next_hop: nil}
        end
    end
  end

  defp control_input(event, action) do
    with {:ok, request_id} <- request_id_request(event.request),
         {:ok, content} <- content_request(event.request) do
      response =
        RequestControl.control(
          event,
          request_id,
          content,
          action,
          conversation_binding(event.request)
        )

      %{event | response: sanitize_admission_response(response)}
    else
      {:error, reason} -> %{event | response: {:error, reason}}
    end
  end

  defp sanitize_admission_response({:error, reason}), do: {:error, admission_error(reason)}
  defp sanitize_admission_response(response), do: response

  defp admit_pipeline(event, incoming) do
    with {:ok, actor} <- ExecutionActor.from_event_request(event),
         {:ok, projection} <- validate_admission(%{event | actor: actor}, incoming) do
      event = %{event | actor: actor}

      case selected_agent_id(event.assigns) do
        nil -> do_dispatch_pipeline(event, incoming)
        _id -> run_pipeline(event, incoming, projection)
      end
    else
      {:error, reason} -> %{event | response: {:error, admission_error(reason)}, next_hop: nil}
    end
  end

  defp admission_error({:history_access_denied, _}), do: :unauthorized
  defp admission_error(reason), do: reason

  defp validate_admission(_event, %Incoming{provider: nil}), do: {:ok, %{kind: :legacy}}

  defp validate_admission(event, incoming) do
    case conversation_binding(event.assigns) do
      nil ->
        {:error, :invalid_conversation_binding}

      binding ->
        HistorySync.execution_admission(event.opts, binding, event.actor, incoming.content)
    end
  end

  defp dispatch_pipeline(event, incoming) do
    do_dispatch_pipeline(event, incoming)
  end

  defp dispatch_followup_session(event, incoming, disposition) do
    dispatch_followup(event, incoming, disposition)
  end

  defp with_history_session(event, fun) do
    HistorySync.with_session(fn session ->
      event = %{event | opts: Keyword.put(event.opts, :history_session, session)}
      result = fun.(event)
      report_submission_outcome(event, result)

      %{
        result
        | opts:
            Keyword.drop(result.opts, [
              :history_session,
              :history_reservation,
              :followup_attempted
            ])
      }
    end)
  end

  defp report_submission_outcome(%Event{request: %Incoming{} = incoming} = event, result) do
    with true <-
           Keyword.get(
             Keyword.get(event.opts, :pipeline_opts, []),
             :notify_execution_lifecycle,
             false
           ),
         {stage, message} <- submission_notification(result.response) do
      status = Keyword.get(event.opts, :status_module, Status)
      router = Keyword.get(event.opts, :node_router, Zaq.NodeRouter)
      status.broadcast(incoming, stage, message, router)
    else
      _ -> :ok
    end
  end

  defp report_submission_outcome(_event, _result), do: :ok

  defp submission_notification(%Outgoing{metadata: %{execution_disposition: "queued"}}),
    do: {:submission_accepted, "Submission accepted"}

  defp submission_notification({:error, {:persist_failed, _}}), do: nil

  defp submission_notification({:error, _}),
    do: {:submission_rejected, "Submission rejected"}

  defp submission_notification(_response), do: nil

  defp do_dispatch_pipeline(event, incoming) do
    pipeline_opts = Keyword.get(event.opts, :pipeline_opts, [])
    executor_module = Keyword.get(event.opts, :executor_module, Executor)

    incoming_dims = incoming.metadata |> Map.get("telemetry_dimensions", %{})

    pipeline_opts = Keyword.put_new(pipeline_opts, :telemetry_dimensions, incoming_dims)

    outgoing =
      case selected_agent_id(event.assigns) do
        nil ->
          Outgoing.from_pipeline_result(incoming, %{
            answer: ErrorMessage.from_reason(:configured_agent_required),
            error: true,
            reason: ":configured_agent_required"
          })

        selected_id ->
          executor_module.run(incoming,
            agent_id: selected_id,
            conversation_binding: conversation_binding(event.assigns),
            source_filter: incoming.content_filter,
            skip_permissions: Keyword.get(pipeline_opts, :skip_permissions, false),
            history: Keyword.get(pipeline_opts, :history, %{}),
            context: Keyword.get(pipeline_opts, :context),
            config: Keyword.get(event.opts, :config),
            telemetry_dimensions: Keyword.get(pipeline_opts, :telemetry_dimensions, %{}),
            event: event,
            live_followup: not Keyword.get(event.opts, :followup_attempted, false),
            history_reservation: Keyword.get(event.opts, :history_reservation),
            history_session: Keyword.fetch!(event.opts, :history_session),
            notify_execution_lifecycle:
              Keyword.get(pipeline_opts, :notify_execution_lifecycle, false)
          )
      end

    case outgoing do
      {:followup, disposition} -> dispatch_followup(event, incoming, disposition)
      outgoing -> maybe_dispatch_return_hop(event, incoming, outgoing)
    end
  end

  defp dispatch_followup(event, incoming, disposition) do
    binding = conversation_binding(event.assigns)
    session = Keyword.fetch!(event.opts, :history_session)
    router = Keyword.get(event.opts, :node_router, Zaq.NodeRouter)
    request = Map.merge(disposition, %{binding: binding, content: incoming.content})

    with false <- Keyword.get(event.opts, :followup_attempted, false),
         :ok <- live_handoff_deadline(event),
         {:ok, reservation} <-
           HistorySync.reserve_followup(
             session,
             disposition,
             event.actor,
             binding.user_message_id,
             handoff_timeout(event)
           ),
         %{response: {:ok, recovered}} when is_map(recovered) <-
           router.dispatch(
             Event.new(request, :engine,
               actor: event.actor,
               opts: [action: :prepare_execution_followup, confidential: true]
             )
           ),
         :ok <-
           HistorySync.inherit_admission(
             event.opts,
             binding,
             recovered,
             event.actor,
             incoming.content
           ) do
      assigns =
        event.assigns
        |> Map.delete("conversation_binding")
        |> Map.put(:conversation_binding, recovered)

      opts =
        event.opts
        |> Keyword.put(:history_reservation, reservation)
        |> Keyword.put(:followup_attempted, true)

      event = %{event | assigns: assigns, opts: opts}

      do_dispatch_pipeline(event, incoming)
    else
      %{response: {:ok, :already_prepared}} ->
        %{event | response: {:error, :followup_already_prepared}, next_hop: nil}

      %{response: {:error, reason}} ->
        %{event | response: {:error, reason}, next_hop: nil}

      {:error, reason} ->
        %{event | response: {:error, reason}, next_hop: nil}

      _ ->
        %{event | response: {:error, :history_handoff_unavailable}, next_hop: nil}
    end
  end

  defp handoff_timeout(event) do
    case Keyword.get(event.opts, :deadline) do
      deadline when is_integer(deadline) ->
        max(min(deadline - System.monotonic_time(:millisecond), 60_000), 1)

      _ ->
        60_000
    end
  end

  defp live_handoff_deadline(event) do
    case Keyword.get(event.opts, :deadline) do
      deadline when is_integer(deadline) ->
        if deadline <= System.monotonic_time(:millisecond),
          do: {:error, :history_handoff_timeout},
          else: :ok

      _ ->
        :ok
    end
  end

  defp conversation_binding(assigns) when is_map(assigns) do
    case Map.get(assigns, "conversation_binding") || Map.get(assigns, :conversation_binding) do
      %{
        "conversation_id" => <<_, _::binary>> = conversation_id,
        "user_message_id" => <<_, _::binary>> = user_message_id,
        "finalization_token" => <<_, _::binary>> = finalization_token
      } = binding ->
        %{
          conversation_id: conversation_id,
          user_message_id: user_message_id,
          execution_id: Map.get(binding, "execution_id"),
          finalization_token: finalization_token
        }

      %{
        conversation_id: <<_, _::binary>> = conversation_id,
        user_message_id: <<_, _::binary>> = user_message_id,
        finalization_token: <<_, _::binary>> = finalization_token
      } = binding ->
        %{
          conversation_id: conversation_id,
          user_message_id: user_message_id,
          execution_id: Map.get(binding, :execution_id),
          finalization_token: finalization_token
        }

      _ ->
        nil
    end
  end

  defp conversation_binding(_assigns), do: nil

  # This function is a good candidate to go into the NodeRouter for generalization
  defp maybe_dispatch_return_hop(
         %Event{} = event,
         _incoming,
         %Outgoing{metadata: %{execution_disposition: "queued"}} = outgoing
       ),
       do: %{event | response: outgoing, next_hop: nil}

  defp maybe_dispatch_return_hop(%Event{} = event, %Incoming{} = incoming, %Outgoing{} = outgoing) do
    if delivery_through_channels?(outgoing.provider) do
      node_router_mod = Keyword.get(event.opts, :node_router, Zaq.NodeRouter)

      case prepare_response_context(node_router_mod, event, outgoing) do
        {:ok, outgoing, persisted} ->
          HistorySync.complete(
            Keyword.get(event.opts, :history_session),
            persisted,
            outgoing
          )

          schedule_persisted_outgoing(event, outgoing, persisted)

        {:error, reason, outgoing} ->
          log_persist_failure(event, reason)

          incoming = %{
            incoming
            | metadata:
                Map.merge(
                  incoming.metadata,
                  Map.take(outgoing.metadata, [:status_message_id, :assistant_message_id])
                )
          }

          broadcast_persist_failure(event, incoming, reason, node_router_mod)
          %{event | response: {:error, {:persist_failed, reason}}, next_hop: nil}
      end
    else
      %{event | response: outgoing}
    end
  end

  defp maybe_dispatch_return_hop(%Event{} = event, _incoming, other),
    do: %{event | response: other}

  defp prepare_response_context(router, event, outgoing) do
    case reserve_bound_response(router, event, outgoing, conversation_binding(event.assigns)) do
      {:ok, outgoing} ->
        case persist_response_context(router, event, outgoing) do
          {:ok, persisted} -> {:ok, outgoing, persisted}
          {:error, reason} -> {:error, reason, outgoing}
        end

      {:error, reason} ->
        {:error, reason, outgoing}
    end
  end

  defp reserve_bound_response(_router, _event, _outgoing, nil),
    do: {:error, :invalid_conversation_binding}

  defp reserve_bound_response(router, event, outgoing, binding) do
    request = Map.take(binding, [:user_message_id, :execution_id, :finalization_token])

    reservation =
      Event.new(request, :engine,
        actor: event.actor,
        trace_id: event.trace_id,
        opts: [action: :reserve_answer_identity, confidential: true]
      )

    case router.dispatch(reservation) do
      %{response: {:ok, %{assistant_message_id: id}}} when is_binary(id) ->
        bind_response_identity(outgoing, id)

      %{response: {:error, reason}} ->
        {:error, reason}

      _ ->
        {:error, :invalid_answer_reservation}
    end
  end

  defp bind_response_identity(outgoing, id) do
    existing = [
      outgoing.metadata[:assistant_message_id],
      outgoing.metadata["assistant_message_id"]
    ]

    with {:ok, ^id} <- Ecto.UUID.cast(id),
         true <- Enum.all?(existing, &(is_nil(&1) or &1 == id)) do
      metadata =
        outgoing.metadata
        |> Map.delete("assistant_message_id")
        |> Map.put(:assistant_message_id, id)

      {:ok, %{outgoing | metadata: metadata}}
    else
      false -> {:error, :answer_identity_conflict}
      _ -> {:error, :invalid_answer_reservation}
    end
  end

  defp schedule_persisted_outgoing(event, outgoing, persisted) do
    outgoing = enrich_outgoing_with_persistence(outgoing, persisted)
    use_finalized_answer? = get_in(event.opts, [:pipeline_opts, :use_finalized_answer])

    finalized_answer =
      Map.get(persisted, :finalized_answer) || Map.get(persisted, "finalized_answer")

    case {use_finalized_answer?, finalized_answer} do
      {true, %{body: body, sources: sources}} ->
        metadata =
          outgoing.metadata
          |> Map.drop(["answer", "sources"])
          |> Map.merge(%{answer: body, sources: sources})

        event = %{event | opts: Keyword.put(event.opts, :preserve_delivery_body, true)}
        schedule_return_hop(event, %{outgoing | body: body, metadata: metadata})

      {true, _no_answer} ->
        metadata = Map.drop(outgoing.metadata, [:sources, "sources"])
        schedule_return_hop(event, %{outgoing | metadata: metadata})

      _ ->
        schedule_return_hop(event, outgoing)
    end
  end

  defp log_persist_failure(%Event{} = event, reason) do
    Logger.error(
      "Agent response persistence failed trace_id=#{inspect(event.trace_id)} reason=#{inspect(safe_persist_reason(reason))}"
    )
  end

  defp safe_persist_reason(%Ecto.Changeset{} = changeset),
    do: {:changeset, Keyword.keys(changeset.errors)}

  defp safe_persist_reason(reason) when is_atom(reason), do: reason

  defp safe_persist_reason({tag, reason}) when is_atom(tag),
    do: {tag, safe_persist_reason(reason)}

  defp safe_persist_reason(%{__struct__: module}), do: module
  defp safe_persist_reason(_reason), do: :non_atom_reason

  defp broadcast_persist_failure(
         %Event{} = event,
         %Incoming{} = incoming,
         reason,
         node_router_mod
       ) do
    status_mod = Keyword.get(event.opts, :status_module, Status)

    status_mod.broadcast(
      incoming,
      :failed,
      ErrorMessage.from_reason({:persist_failed, reason}),
      node_router_mod
    )

    :ok
  end

  defp delivery_through_channels?(provider), do: not is_nil(provider)

  defp schedule_return_hop(%Event{} = event, %Outgoing{} = outgoing) do
    hop = EventHop.new(:channels, :sync, DateTime.utc_now())

    %{
      event
      | request: outgoing,
        response: outgoing,
        next_hop: hop,
        name: EventNames.agent_response_delivering(outgoing, event.request),
        opts: Keyword.put(event.opts, :action, :deliver_outgoing)
    }
  end

  defp persist_response_context(
         node_router_mod,
         %Event{} = event,
         %Outgoing{} = outgoing
       ) do
    with {:ok, persist_event} <- finalization_event(event, outgoing),
         {:ok, persisted} <-
           normalize_persistence_response(
             node_router_mod.dispatch(%{persist_event | assigns: event.assigns}).response
           ),
         :ok <- matching_persisted_identity(outgoing, persisted) do
      {:ok, persisted}
    end
  end

  defp matching_persisted_identity(outgoing, persisted) do
    reserved = outgoing.metadata[:assistant_message_id]
    stored = persisted[:assistant_message_id] || persisted["assistant_message_id"]

    if is_nil(stored) or is_nil(reserved) or stored == reserved,
      do: :ok,
      else: {:error, :answer_identity_conflict}
  end

  defp normalize_persistence_response(response) do
    case response do
      :ok -> {:ok, %{}}
      {:ok, persisted} when is_map(persisted) -> {:ok, persisted}
      {:ok, _} -> {:ok, %{}}
      {:error, reason} -> {:error, reason}
      other -> {:error, {:invalid_persist_response, other}}
    end
  end

  defp finalization_event(%Event{} = event, outgoing) do
    case conversation_binding(event.assigns) do
      %{user_message_id: user_message_id, finalization_token: finalization_token} ->
        {:ok,
         Event.new(
           %{
             user_message_id: user_message_id,
             finalization_token: finalization_token,
             execution_id: conversation_binding(event.assigns)[:execution_id],
             outcome: outgoing.metadata
           },
           :engine,
           actor: event.actor,
           opts: [action: :finalize_incoming],
           trace_id: event.trace_id
         )}

      nil ->
        {:error, :invalid_conversation_binding}
    end
  end

  defp enrich_outgoing_with_persistence(%Outgoing{} = outgoing, persisted)
       when is_map(persisted) do
    metadata =
      outgoing.metadata
      |> Map.drop([:trace_artifacts, "trace_artifacts"])
      |> maybe_put_persisted(
        :conversation_id,
        Map.get(persisted, :conversation_id) || Map.get(persisted, "conversation_id")
      )
      |> put_persisted_answer_identity(persisted)
      |> maybe_put_persisted(
        :user_message_id,
        Map.get(persisted, :user_message_id) || Map.get(persisted, "user_message_id")
      )

    %{outgoing | metadata: metadata}
  end

  defp put_persisted_answer_identity(metadata, persisted) do
    if Map.has_key?(persisted, :assistant_message_id) or
         Map.has_key?(persisted, "assistant_message_id") do
      Map.put(
        metadata,
        :persisted_assistant_message_id,
        Map.get(persisted, :assistant_message_id) || Map.get(persisted, "assistant_message_id")
      )
    else
      metadata
    end
  end

  defp maybe_put_persisted(metadata, _key, nil), do: metadata
  defp maybe_put_persisted(metadata, key, value), do: Map.put(metadata, key, value)

  defp guard_error_outgoing(%Incoming{} = incoming) do
    Outgoing.from_pipeline_result(incoming, %{
      answer: ErrorMessage.from_reason(:guard_blocked),
      error_reason: :guard_blocked,
      confidence_score: 0.0,
      latency_ms: nil,
      prompt_tokens: nil,
      completion_tokens: nil,
      total_tokens: nil,
      error: true
    })
  end

  defp invalid_request_response(event, other),
    do: %{event | response: {:error, {:invalid_request, other}}}
end
