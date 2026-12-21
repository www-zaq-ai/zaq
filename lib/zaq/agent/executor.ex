defmodule Zaq.Agent.Executor do
  @moduledoc """
  Single execution boundary for all agent runs.

  This module orchestrates the full request lifecycle for explicitly selected
  configured agents. A missing agent ID is rejected, never replaced by a default.

  Key concerns handled here:

  - Opaque runtime selection plus explicit Engine-issued conversation history bindings.
  - Agent selection and per-run overrides (for example temporary
    `:system_prompt`).
  - Actor-bound server orchestration through `Zaq.Agent.ServerManager.ensure_server/4`.
  - Query execution via `Zaq.Agent.Factory.ask_with_config/4` and
    `Zaq.Agent.StreamEvents.consume/3`.
  - User-facing side effects: typing signal (Channels API through
    `Zaq.NodeRouter`) and answering status broadcasts (`Zaq.Agent.Status`).
  - Observability: execution counters, latency/confidence metrics, and
    normalized error classification through `Zaq.Engine.Telemetry`.
  - Output normalization into `Zaq.Engine.Messages.Outgoing` so downstream
    channel adapters receive a consistent payload shape.
  - Canonical tool invocation evidence on successful, partial and handled-error
    results; public step snapshots are derived only at publication boundaries.
  - Per-request, secret-free streamed-update policy resolution through Engine,
    passed only to StreamEvents; progress/status producers remain independent.
  - Terminal delivery of buffered answer content after a partially published
    stream failure, without exposing reasoning or forcing intermediate updates.

  In short, `Executor` is the workflow coordinator; it does not build provider
  specs or runtime tool config itself. Those responsibilities stay in
  `ProviderSpec`/`Factory`, while `ServerManager` owns process lifecycle.
  """

  require Logger

  alias Zaq.Agent

  alias Zaq.Agent.{
    ErrorMessage,
    Factory,
    HistoryLoader,
    HistorySync,
    InputPrompt,
    LogprobsAnalyzer,
    ProviderSpec,
    RequestControl,
    ServerManager,
    StreamEvents,
    Telemetry
  }

  alias Zaq.ConnectorConfig.LiveUpdates
  alias Zaq.Engine.Messages.{Incoming, Outgoing}
  alias Zaq.Event
  alias Zaq.Identity.ActorNormalizer
  alias Zaq.Identity.ExecutionActor
  alias Zaq.NodeRouter
  alias Zaq.ResourceLifecycle.Events, as: ResourceEvents

  @llm_usage_attribution "v1"

  @doc """
  Derives a stable scope string from an incoming message and actor used to key the Jido agent server.

  This is a compatibility/runtime-lifetime key for callers without an Engine conversation
  binding. It is never parsed to select persisted history.

  Priority order:
  1. `metadata.run_id` + `metadata.step_index` — `"workflow:run:<run_id>:step:<step_index>"`
     (per-step isolation: each `run_agent` step in a run gets its own agent server, so two
     `run_agent` steps in the same run never contend on one shared server).
  2. `metadata.run_id` (no step index) — `"workflow:run:<run_id>"` (per-run isolation for
     node-internal callers such as `RunAgent`; overrides identity-derived scopes so each
     workflow run gets its own agent server). The caller only carries the run id (and
     step index) as data — this function owns the scope policy.
  3. `:web` provider + `metadata.conversation_id` — `"scope:bo:conv:<id>"` (BO per-conversation isolation)
  4. `actor.person.id` — `"scope:<encoded_channel>:person:<person_id>"` when present
  5. `metadata.session_id` — `"bo:session:<session_id>"` when actor person is nil and session ID is a non-empty string
  6. `"anonymous"` — fallback for all other cases

  ## Examples

      iex> alias Zaq.Engine.Messages.Incoming
      iex> base = %Incoming{content: "hi", channel_id: "c1", provider: :web}
      iex> Zaq.Agent.Executor.derive_scope(%{base | metadata: %{conversation_id: "conv-42"}})
      "scope:bo:conv:conv-42"

      iex> alias Zaq.Engine.Messages.Incoming
      iex> base = %Incoming{content: "hi", channel_id: "c1", provider: :test}
      iex> Zaq.Agent.Executor.derive_scope(base, %{person: %{id: 7}})
      "scope:test:person:7"

      iex> alias Zaq.Engine.Messages.Incoming
      iex> base = %Incoming{content: "hi", channel_id: "c1", provider: :test}
      iex> Zaq.Agent.Executor.derive_scope(%{base | person: nil, metadata: %{session_id: "sess_abc"}})
      "bo:session:sess_abc"

      iex> alias Zaq.Engine.Messages.Incoming
      iex> base = %Incoming{content: "hi", channel_id: "c1", provider: :test}
      iex> Zaq.Agent.Executor.derive_scope(%{base | person: nil, metadata: %{}})
      "anonymous"

      iex> alias Zaq.Engine.Messages.Incoming
      iex> base = %Incoming{content: "hi", channel_id: "c1", provider: :test}
      iex> Zaq.Agent.Executor.derive_scope(%{base | person: %{id: 9}, metadata: %{run_id: "r1"}})
      "workflow:run:r1"

      iex> alias Zaq.Engine.Messages.Incoming
      iex> base = %Incoming{content: "hi", channel_id: "c1", provider: :test}
      iex> Zaq.Agent.Executor.derive_scope(%{base | metadata: %{run_id: "r1", step_index: 2}})
      "workflow:run:r1:step:2"

  """
  @spec derive_scope(Incoming.t()) :: String.t()
  def derive_scope(%Incoming{} = incoming),
    do: derive_scope(incoming, ActorNormalizer.from_incoming(nil, incoming))

  @spec derive_scope(Incoming.t(), map() | nil) :: String.t()
  def derive_scope(%Incoming{metadata: %{run_id: run_id, step_index: step_index}}, _actor)
      when is_binary(run_id) and run_id != "" and is_integer(step_index),
      do: "workflow:run:#{run_id}:step:#{step_index}"

  def derive_scope(%Incoming{metadata: %{run_id: run_id}}, _actor)
      when is_binary(run_id) and run_id != "",
      do: "workflow:run:#{run_id}"

  def derive_scope(%Incoming{provider: :web, metadata: %{conversation_id: id}}, _actor)
      when is_binary(id) and id != "",
      do: scoped_id(:web, :conv, id)

  def derive_scope(%Incoming{provider: provider} = incoming, actor) do
    case ActorNormalizer.person_id(actor) do
      nil -> derive_scope_without_person(incoming)
      person_id -> scoped_id(provider, :person, person_id)
    end
  end

  defp derive_scope_without_person(%Incoming{metadata: %{session_id: sid}})
       when is_binary(sid) and sid != "",
       do: "bo:session:#{sid}"

  defp derive_scope_without_person(_), do: "anonymous"

  @doc """
  Runs the full agent execution pipeline for an incoming message.

  Loads the explicitly selected configured agent, ensures its Jido server is
  running, sends a typing indicator, submits the
  question via `Factory.ask_with_config/4`, consumes stream events for realtime
  updates and trace capture, then records telemetry and returns a normalized
  `Outgoing.t()`.

  On any `{:error, reason}` in the pipeline the error is logged, an error telemetry
  event is emitted, and a safe fallback `Outgoing.t()` is returned — this function
  does not raise for execution failures. Callers must supply the required agent ID;
  the Agent API validates selection before entering this execution boundary.

  ## Options

  - `:agent_id` — required ID of the configured agent to use
  - `:scope` — explicit server scope string; defaults to the trusted conversation binding when present, otherwise `derive_scope/1`
  - `:conversation_binding` — trusted Engine-issued conversation and user-message references
  - `:question` — override the question text; defaults to `incoming.content`
  - `:system_prompt` — override the agent's `job` field for this run only
  - `:context` — a pre-built `Jido.AI.Context` used as the agent's cold-start context (e.g. `RunAgent`'s step turns); when present the server spawns with it and skips history loading. Only consumed on cold start
  - `:config` — optional configuration provider for the runtime's cold-start drain timeout
  - `:event` — the dispatching `%Zaq.Event{}`; its validated actor binds the server lifecycle and is exposed as `tool_context.actor`. Without an event actor, a trusted Incoming Person is required; missing identity never becomes anonymous implicitly
  - `:agent_module`, `:server_manager_module`, `:factory_module`, `:node_router` — injectable runtime dependencies
  """
  @spec run(Incoming.t(), keyword()) :: Outgoing.t() | RequestControl.handoff()
  def run(%Incoming{} = incoming, opts) do
    if is_reference(Keyword.get(opts, :history_session)) do
      do_run(incoming, opts)
    else
      HistorySync.with_session(fn session ->
        do_run(incoming, Keyword.put(opts, :history_session, session))
      end)
    end
  end

  defp do_run(incoming, opts) do
    started_at = System.monotonic_time(:millisecond)
    agent_module = Keyword.get(opts, :agent_module, Agent)
    server_manager_module = Keyword.get(opts, :server_manager_module, ServerManager)
    factory_module = Keyword.get(opts, :factory_module, Factory)
    actor_result = execution_actor(opts, incoming)
    selected_agent_result = agent_module.get_active_agent(Keyword.fetch!(opts, :agent_id))
    dims = telemetry_dimensions(incoming, selected_agent_result)

    :ok = Telemetry.record("qa.message.count", 1, dims)
    :ok = Telemetry.record("qa.custom_agent.execution.start", 1, dims)

    question = Keyword.get(opts, :question, incoming.content)
    execution_opts = effective_execution_opts(opts, incoming, actor_result)

    result =
      with {:ok, actor} <- actor_result,
           {:ok, execution_opts} <- authorized_execution_context(execution_opts, actor, incoming),
           {:ok, configured_agent} <- selected_agent_result,
           configured_agent <- apply_system_prompt_override(configured_agent, execution_opts),
           server_id <- agent_server_id(configured_agent, execution_opts),
           execution_opts <- scope_history_aliases(execution_opts, server_id),
           {:ok, server_ref} <-
             ensure_agent_server(
               server_manager_module,
               configured_agent,
               server_id,
               execution_opts,
               actor
             ),
           {:ok, runtime_pid} <- resolve_runtime_pid(server_ref),
           {:ok, execution_opts} <-
             HistorySync.admit(execution_opts, server_id, runtime_pid, actor),
           {:ok, presentation} <- input_presentation(incoming, execution_opts),
           question <-
             presentation
             |> Map.merge(%{content: question, attachments: incoming.attachments})
             |> InputPrompt.render_message(opaque_alias_scope: server_id),
           _ <-
             Event.new(
               %{provider: incoming.provider, channel_id: incoming.channel_id},
               :channels,
               opts: [action: :send_typing],
               type: :async
             )
             |> node_router(execution_opts).dispatch(),
           status_result <-
             status_mod(execution_opts).broadcast(
               incoming,
               :answering,
               "Formulating your answer…",
               node_router(execution_opts)
             ),
           %Incoming{} = incoming <- normalize_status_result(status_result, incoming),
           {:ok, stream_result} <-
             execute_request(factory_module, runtime_pid, question, configured_agent, %{
               incoming: incoming,
               actor: actor,
               opts: execution_opts,
               server_ref: server_ref,
               started_at: started_at
             }) do
        incoming = stream_result.incoming
        answer = %{result: stream_result.answer, usage: stream_result.usage}

        confidence =
          LogprobsAnalyzer.confidence_from_metadata_or_nil(%{
            logprobs: LogprobsAnalyzer.from_response(answer)
          })

        result = success_result(answer, configured_agent, confidence, stream_result)
        :ok = record_success_telemetry(result, dims, actor, incoming, configured_agent)
        Outgoing.from_pipeline_result(incoming, result)
      else
        {:queued, outgoing} ->
          outgoing

        {:followup, disposition} ->
          {:followup, disposition}

        {:error, %ReqLLM.Error.API.Stream{} = reason, partial} ->
          :ok =
            record_partial_llm_telemetry(
              partial,
              dims,
              telemetry_actor(actor_result),
              incoming,
              selected_agent_result
            )

          handle_stream_error(
            incoming,
            reason,
            partial,
            dims,
            selected_agent_result,
            execution_opts,
            server_manager_module
          )

        {:error, reason, partial} ->
          :ok =
            record_partial_llm_telemetry(
              partial,
              dims,
              telemetry_actor(actor_result),
              incoming,
              selected_agent_result
            )

          surface_execution_error(
            incoming,
            reason,
            dims,
            selected_agent_result,
            execution_opts,
            server_manager_module,
            partial
          )

        {:error, reason} ->
          surface_execution_error(
            incoming,
            reason,
            dims,
            selected_agent_result,
            execution_opts,
            server_manager_module
          )
      end

    result
  end

  defp input_presentation(incoming, opts) do
    case Keyword.fetch(opts, :input_presentation) do
      {:ok, presentation} when is_map(presentation) ->
        {:ok, presentation}

      _ ->
        event =
          Event.new(incoming, :engine,
            opts: [action: :agent_input_presentation, confidential: true]
          )

        NodeRouter.dispatch(event).response
    end
  end

  # A streaming error after meaningful tokens were delivered keeps the answer
  # visible; deliver any buffered tail without replacing it with an error bubble.
  # Otherwise (failed before any content — e.g. budget/rate limit on the first
  # token) surface the error instead of an empty bubble.
  defp handle_stream_error(
         incoming,
         reason,
         partial,
         dims,
         selected_agent_result,
         opts,
         server_manager_module
       ) do
    opts = runtime_error_opts(opts, partial)
    incoming = partial_incoming(incoming, partial)

    if suppress_stream_error?(incoming, partial) do
      Logger.warning(
        "Stream ended with error after content was delivered (suppressing error bubble): #{inspect(reason)}"
      )

      record_execution_error(dims, reason)
      stop_failed_runtime(server_manager_module, selected_agent_result, opts, partial, reason)
      Outgoing.from_pipeline_result(incoming, suppressed_stream_error_result(reason, partial))
    else
      surface_execution_error(
        incoming,
        reason,
        dims,
        selected_agent_result,
        opts,
        server_manager_module,
        partial
      )
    end
  end

  # Suppress only when a streaming surface exists AND answer content was actually
  # delivered to the user. The mere presence of a status placeholder is not proof
  # that any tokens reached the user.
  defp suppress_stream_error?(%Incoming{} = incoming, partial) do
    not is_nil(get_in(incoming.metadata, [:status_message_id])) and content_delivered?(partial)
  end

  defp content_delivered?(%{answer_published?: published?}), do: published? == true

  defp content_delivered?(_), do: false

  defp surface_execution_error(
         incoming,
         reason,
         dims,
         selected_agent_result,
         opts,
         server_manager_module
       ),
       do:
         surface_execution_error(
           incoming,
           reason,
           dims,
           selected_agent_result,
           opts,
           server_manager_module,
           nil
         )

  defp surface_execution_error(
         incoming,
         reason,
         dims,
         selected_agent_result,
         opts,
         server_manager_module,
         partial
       ) do
    opts = runtime_error_opts(opts, partial)
    incoming = partial_incoming(incoming, partial)

    reason =
      enrich_provider_authentication_error(
        reason,
        selected_agent_result,
        opts,
        server_manager_module
      )

    configured_agent = maybe_configured_agent(selected_agent_result)
    log_execution_error(reason, configured_agent, partial)
    record_execution_error(dims, reason)
    stop_failed_runtime(server_manager_module, selected_agent_result, opts, partial, reason)

    Outgoing.from_pipeline_result(
      incoming,
      error_result(reason, configured_agent, partial)
    )
  end

  defp log_execution_error(reason, agent, partial) do
    if ErrorMessage.error_type_for(reason) == :output_limit_reached do
      details = %{
        model: Map.get(partial || %{}, :model) || Map.get(agent || %{}, :model),
        generation_max_tokens: Map.get(agent || %{}, :generation_max_tokens),
        finish_reason: :length,
        run_usage:
          (get_in(partial || %{}, [:usage]) || %{})
          |> Map.take([:input_tokens, :output_tokens, :total_tokens, :reasoning_tokens])
      }

      Logger.error("Configured agent reached its model output limit: #{inspect(details)}")
    else
      Logger.error("Configured agent execution failed: #{inspect(reason)}")
    end
  end

  defp enrich_provider_authentication_error(
         reason,
         {:ok, configured_agent},
         opts,
         server_manager_module
       ) do
    if function_exported?(server_manager_module, :credential_dependency, 1) do
      configured_agent
      |> agent_server_id(opts)
      |> server_manager_module.credential_dependency()
      |> then(&ErrorMessage.with_credential_owner(reason, owner_type(&1)))
    else
      reason
    end
  catch
    :exit, _reason -> reason
  end

  defp enrich_provider_authentication_error(reason, _selected, _opts, _server_manager),
    do: reason

  defp owner_type(%{owner_type: owner_type}), do: owner_type
  defp owner_type(_dependency), do: nil

  defp runtime_error_opts(opts, %{execution_scope: scope}) when is_binary(scope),
    do: Keyword.put(opts, :scope, scope)

  defp runtime_error_opts(opts, _partial), do: opts

  defp partial_incoming(_incoming, %{incoming: %Incoming{} = updated}), do: updated
  defp partial_incoming(incoming, _partial), do: incoming

  defp record_execution_error(dims, reason) do
    :ok =
      Telemetry.record(
        "qa.custom_agent.execution.error",
        1,
        Map.put(dims, :error_type, error_type(reason))
      )

    :ok
  end

  defp agent_server_id(configured_agent, opts) do
    "#{configured_agent.name}:#{Keyword.get(opts, :scope, "anonymous")}"
  end

  defp scope_history_aliases(opts, server_id) do
    case Keyword.get(opts, :execution_history) do
      %{projection: projection} = history ->
        opts
        |> Keyword.put(
          :context,
          HistoryLoader.from_projection(projection.messages, opaque_alias_scope: server_id)
        )
        |> Keyword.put(:execution_history, %{history | scope: server_id})

      _ ->
        opts
    end
  end

  defp ensure_agent_server(server_manager_module, configured_agent, server_id, opts, actor) do
    server_manager_module.ensure_server(configured_agent, server_id, Keyword.get(opts, :context),
      config: Keyword.get(opts, :config),
      actor: actor,
      execution_scope: Keyword.get(opts, :scope),
      canonical_execution: Keyword.get(opts, :canonical_execution, false),
      history_session: Keyword.get(opts, :history_session),
      history_binding: history_binding(opts),
      history_cursors: (Keyword.get(opts, :execution_history) || %{})[:cursors]
    )
  end

  defp ensure_scope_for_answering_path(opts, incoming, actor) do
    cond do
      not is_nil(Keyword.get(opts, :scope)) ->
        opts

      conversation_id = conversation_id(opts) ->
        Keyword.put(opts, :scope, "conversation:#{conversation_id}")

      true ->
        Keyword.put(opts, :scope, derive_scope(incoming, actor))
    end
  end

  defp effective_execution_opts(opts, incoming, {:ok, actor}),
    do: ensure_scope_for_answering_path(opts, incoming, actor)

  defp effective_execution_opts(opts, _incoming, _actor_result), do: opts

  defp history_binding(opts) do
    case conversation_id(opts) do
      nil -> nil
      conversation_id -> %{conversation_id: conversation_id}
    end
  end

  defp authorized_execution_context(opts, actor, incoming) do
    opts = Keyword.delete(opts, :canonical_execution)
    binding = Keyword.get(opts, :conversation_binding) || %{}
    token = Map.get(binding, :finalization_token, Map.get(binding, "finalization_token"))

    if is_binary(token) do
      request = %{
        conversation_id: conversation_id(opts),
        user_message_id: Map.get(binding, :user_message_id, Map.get(binding, "user_message_id")),
        execution_id: Map.get(binding, :execution_id, Map.get(binding, "execution_id")),
        finalization_token: token
      }

      content =
        case Keyword.get(opts, :event) do
          %Event{request: %Incoming{content: content}} -> content
          _ -> incoming.content
        end

      case admitted_projection(opts, binding, actor, content) do
        {:ok, %{kind: :legacy} = projection} ->
          {:ok, Keyword.put(opts, :input_presentation, projection[:input])}

        {:ok, %{kind: :canonical} = projection} ->
          scope = "history:#{projection.transcript_id}:person:#{ActorNormalizer.person_id(actor)}"

          {:ok,
           opts
           |> Keyword.put(:input_presentation, projection[:input])
           |> Keyword.put(:scope, scope)
           |> Keyword.put(:execution_history, %{
             binding: request,
             cursors: projection.cursors,
             projection: projection,
             scope: scope
           })
           |> Keyword.put(:canonical_execution, true)}

        {:error, reason} ->
          {:error, reason}

        _ ->
          {:error, :history_unavailable}
      end
    else
      {:ok, opts}
    end
  end

  defp execution_input_id(opts) do
    binding = Keyword.get(opts, :conversation_binding) || %{}
    Map.get(binding, :user_message_id, Map.get(binding, "user_message_id"))
  end

  defp execution_record_id(opts) do
    binding = Keyword.get(opts, :conversation_binding) || %{}
    Map.get(binding, :execution_id, Map.get(binding, "execution_id"))
  end

  defp execute_request(factory, runtime, question, configured_agent, execution) do
    %{incoming: incoming, actor: actor, opts: opts} = execution
    busy_context = Map.take(execution, [:incoming, :actor, :opts])

    with {:ok, %{request: request, events: events}} = submitted <-
           ask_or_queue(factory, runtime, question, configured_agent,
             extra_refs: %{
               message_id: execution_input_id(opts),
               execution_id: execution_record_id(opts)
             },
             busy_context: busy_context,
             tool_context: %{
               resource_owners: [self(), runtime],
               incoming: incoming,
               source_filter: Keyword.get(opts, :source_filter),
               skip_permissions: Keyword.get(opts, :skip_permissions, false),
               actor: actor,
               config: Keyword.get(opts, :config),
               execution_history: Keyword.get(opts, :execution_history),
               node_router: Keyword.get(opts, :node_router, NodeRouter)
             }
           ) do
      try do
        with {:ok, _} <- bind_native_request(submitted, opts) do
          consume_or_queue(events, incoming,
            busy_context: busy_context,
            request: request,
            actor: actor,
            execution_scope: Keyword.get(opts, :scope),
            execution_user_message_id: execution_input_id(opts),
            execution_id: execution_record_id(opts),
            conversation_binding: Keyword.get(opts, :conversation_binding),
            started_at: execution.started_at,
            server_id: execution.server_ref,
            runtime_pid: runtime,
            agent: configured_agent,
            node_router: node_router(opts),
            status_module: status_mod(opts),
            live_update_policy: live_update_policy(incoming, actor, opts),
            notify_execution_lifecycle: Keyword.get(opts, :notify_execution_lifecycle, false)
          )
        end
      after
        finish_resource_holder(request)
      end
    end
  end

  defp finish_resource_holder(%Jido.AI.Request.Handle{id: id}) do
    event = ResourceEvents.finish({:jido_request, id})

    case Task.Supervisor.start_child(Zaq.TaskSupervisor, fn -> dispatch_resource_finish(event) end) do
      {:ok, _pid} -> :ok
      {:error, _reason} -> Logger.warning("Could not start resource holder completion")
    end
  catch
    :exit, _reason -> Logger.warning("Could not start resource holder completion")
  end

  defp finish_resource_holder(_request), do: :ok

  defp dispatch_resource_finish(event) do
    delivered? =
      Enum.any?([0, 100, 500], fn delay ->
        Process.sleep(delay)
        match?(%{response: :ok}, NodeRouter.dispatch(event))
      end)

    unless delivered?, do: Logger.warning("Resource holder completion was not acknowledged")
  end

  defp ask_or_queue(factory, runtime, question, configured_agent, opts) do
    {context, ask_opts} = Keyword.pop(opts, :busy_context)

    case factory.ask_with_config(runtime, question, configured_agent, ask_opts) do
      {:error, reason} = error ->
        if reusable_runtime_rejection?(reason) and Keyword.get(context.opts, :canonical_execution),
          do: queue_busy_input(runtime, context),
          else: error

      result ->
        result
    end
  end

  defp bind_native_request({:ok, %{request: %{id: id}}} = result, opts) do
    case get_in(Keyword.get(opts, :execution_history, %{}), [:lease_ref]) do
      {server_id, _pid, token} ->
        case ServerManager.bind_native_history_request(server_id, token, id) do
          :ok -> result
          error -> error
        end

      _ ->
        result
    end
  end

  defp bind_native_request(result, _opts), do: result

  defp consume_or_queue(events, incoming, opts) do
    {context, stream_opts} = Keyword.pop(opts, :busy_context)

    case StreamEvents.consume(events, incoming, stream_opts) do
      {:error, reason, partial} = error ->
        # Once the native request selected an answer root, its input cannot be
        # rebound to another root even if a later error resembles a busy refusal.
        selected_answer = partial.incoming.metadata[:assistant_message_id]

        if is_nil(selected_answer) and reusable_runtime_rejection?(reason) and
             Keyword.get(context.opts, :canonical_execution),
           do: queue_busy_input(Keyword.get(stream_opts, :runtime_pid), context),
           else: error

      result ->
        result
    end
  end

  defp live_update_policy(incoming, actor, opts) do
    event =
      Event.new(incoming, :engine,
        actor: actor,
        opts: [action: :resolve_live_update_policy, confidential: true]
      )

    case node_router(opts).dispatch(event) do
      %{response: {:ok, policy}} -> validated_live_update_policy(policy)
      _ -> unavailable_live_update_policy()
    end
  rescue
    _error -> unavailable_live_update_policy()
  catch
    :exit, _reason -> unavailable_live_update_policy()
  end

  defp validated_live_update_policy(policy) do
    case LiveUpdates.normalize(policy) do
      {:ok, normalized} -> normalized
      {:error, _errors} -> unavailable_live_update_policy()
    end
  end

  defp unavailable_live_update_policy do
    Logger.warning("Streamed-update policy unavailable; suppressing managed stream updates")
    Map.put(LiveUpdates.defaults(), "enabled", false)
  end

  defp queue_busy_input(runtime, %{incoming: incoming, actor: actor, opts: opts}) do
    with {:ok, {request_id, _state}} <-
           RequestControl.find_native_request(Keyword.get(opts, :scope), actor, runtime),
         event <-
           Event.new(%{execution_scope: Keyword.get(opts, :scope)}, :agent,
             actor: actor,
             opts: [
               node_router: node_router(opts),
               factory_module: Keyword.get(opts, :factory_module, Factory)
             ]
           ),
         {:ok, accepted} <-
           RequestControl.control(
             event,
             request_id,
             incoming.content,
             :steer_request,
             Keyword.get(opts, :conversation_binding),
             followup?: Keyword.get(opts, :live_followup, false),
             include_answer_binding: true,
             attachments: incoming.attachments
           ) do
      {:queued,
       Outgoing.from_pipeline_result(incoming, %{
         answer: "",
         error: false,
         execution_disposition: "queued",
         assistant_message_id: accepted.assistant_message_id,
         root_request_id: request_id
       })}
    end
  end

  defp conversation_id(opts) do
    case Keyword.get(opts, :conversation_binding) do
      %{conversation_id: id} when is_binary(id) and id != "" -> id
      %{"conversation_id" => id} when is_binary(id) and id != "" -> id
      _ -> nil
    end
  end

  defp admitted_projection(opts, binding, actor, content) do
    case HistorySync.execution_admission(opts, binding, actor, content) do
      {:error, {:history_access_denied, _}} -> {:error, :unauthorized}
      result -> result
    end
  end

  defp execution_actor(opts, incoming) do
    case event_actor(opts) do
      nil -> incoming_actor(incoming)
      actor -> ExecutionActor.validate(actor)
    end
  end

  defp incoming_actor(%Incoming{person: nil}), do: ExecutionActor.validate(nil)

  defp incoming_actor(%Incoming{} = incoming) do
    # Check raw declarations before ActorNormalizer can discard conflicting aliases.
    with {:ok, actor} <- ExecutionActor.validate(%{person: incoming.person}) do
      {:ok, ActorNormalizer.from_incoming(actor, incoming)}
    end
  end

  @doc false
  def normalize_provider(:web), do: "bo"

  def normalize_provider(provider) when is_atom(provider),
    do: Atom.to_string(provider)

  def normalize_provider(provider) when is_binary(provider),
    do: provider

  defp scoped_id(provider, kind, id) when kind in [:conv, :person] do
    "scope:#{encode_scope_segment(normalize_provider(provider))}:#{kind}:#{id}"
  end

  defp encode_scope_segment(value) when is_binary(value) do
    URI.encode(value, &URI.char_unreserved?/1)
  end

  defp apply_system_prompt_override(configured_agent, opts) do
    case Keyword.get(opts, :system_prompt) do
      prompt when is_binary(prompt) and prompt != "" -> %{configured_agent | job: prompt}
      _ -> configured_agent
    end
  end

  defp success_result(answer, configured_agent, confidence, stream_result) do
    answer_text = normalize_answer(answer)
    measurements = Map.get(stream_result, :measurements, %{}) || %{}

    %{
      answer: answer_text,
      confidence_score: confidence,
      latency_ms: measurement_value(measurements, "latency_ms"),
      prompt_tokens: measurement_value(measurements, "input_tokens"),
      completion_tokens: measurement_value(measurements, "output_tokens"),
      total_tokens: measurement_value(measurements, "total_tokens"),
      error: false,
      configured_agent_id: configured_agent.id,
      configured_agent_name: configured_agent.name,
      agent: stream_result.agent,
      model: stream_result.model,
      measurements: measurements,
      termination_reason: stream_result.termination_reason,
      tool_calls: stream_result.tool_calls,
      llm_calls: Map.get(stream_result, :llm_calls, []),
      trace: stream_result.trace,
      trace_artifacts: Map.get(stream_result, :trace_artifacts, []),
      sources: Map.get(stream_result, :sources, [])
    }
  end

  defp suppressed_stream_error_result(_reason, partial) do
    %{
      answer: partial[:pending_answer] || "",
      confidence_score: nil,
      latency_ms: nil,
      prompt_tokens: nil,
      completion_tokens: nil,
      total_tokens: nil,
      error: false,
      suppressed: true,
      tool_calls: [],
      sources: []
    }
    |> Map.merge(partial_execution_data(partial))
  end

  defp error_result(reason, _configured_agent, partial) do
    public_reason = ErrorMessage.public_reason_for(reason)

    %{
      answer: execution_error_answer(reason, partial),
      error_type: ErrorMessage.error_type_for(reason),
      error_recovery: ErrorMessage.recovery_for(reason),
      error_retryable: ErrorMessage.retryable?(reason),
      confidence_score: nil,
      latency_ms: nil,
      prompt_tokens: nil,
      completion_tokens: nil,
      total_tokens: nil,
      error: true,
      reason: inspect(public_reason),
      tool_calls: [],
      sources: []
    }
    |> Map.merge(partial_execution_data(partial))
  end

  defp execution_error_answer(reason, partial) do
    with :output_limit_reached <- ErrorMessage.error_type_for(reason),
         %{truncated_answer: text} when is_binary(text) <- partial,
         true <- String.trim(text) != "" do
      text <> "\n\nThe model reached its output limit before finishing its answer."
    else
      _ ->
        ErrorMessage.from_reason(
          reason,
          "Sorry, something went wrong while executing the selected agent."
        )
    end
  end

  defp partial_execution_data(partial) when is_map(partial) do
    [
      :trace,
      :trace_artifacts,
      :tool_calls,
      :sources,
      :llm_calls,
      :termination_reason,
      :measurements,
      :model,
      :agent
    ]
    |> Enum.reduce(%{}, fn key, result ->
      case Map.fetch(partial, key) do
        {:ok, value} -> Map.put(result, key, value)
        :error -> result
      end
    end)
  end

  defp partial_execution_data(_partial), do: %{}

  defp stop_failed_runtime(server_manager_module, {:ok, configured_agent}, opts, partial, reason)
       when is_map(partial) do
    runtime_pid = Map.get(partial, :runtime_pid)

    if not reusable_runtime_rejection?(reason) and is_pid(runtime_pid) and
         function_exported?(server_manager_module, :stop_server_if_current, 3) do
      server_manager_module.stop_server_if_current(
        configured_agent,
        agent_server_id(configured_agent, opts),
        runtime_pid
      )
    end

    :ok
  catch
    :exit, _reason -> :ok
  end

  defp stop_failed_runtime(_server_manager_module, _selected_agent, _opts, _partial, _reason),
    do: :ok

  defp reusable_runtime_rejection?({:rejected, :busy, _detail}), do: true
  defp reusable_runtime_rejection?({:rejected, :busy}), do: true
  defp reusable_runtime_rejection?(_reason), do: false

  defp resolve_runtime_pid(server_ref) do
    case GenServer.whereis(server_ref) do
      pid when is_pid(pid) -> {:ok, pid}
      nil -> {:error, :runtime_unavailable}
    end
  rescue
    _ -> {:error, :runtime_unavailable}
  catch
    :exit, _ -> {:error, :runtime_unavailable}
  end

  defp maybe_configured_agent({:ok, agent}), do: agent
  defp maybe_configured_agent(_), do: nil

  defp normalize_answer(%{result: result}), do: normalize_answer(result)
  defp normalize_answer(%{answer: answer}) when is_binary(answer), do: answer
  defp normalize_answer(answer) when is_binary(answer), do: answer
  defp normalize_answer(other), do: inspect(other)

  defp measurement_value(measurements, key) when is_map(measurements) do
    Map.get(measurements, key) || Map.get(measurements, safe_existing_atom(key))
  end

  # Measurement maps may use string or atom keys. Never mint new atoms from
  # runtime data (atom-exhaustion DoS) — only resolve atoms that already exist.
  defp safe_existing_atom(key) do
    String.to_existing_atom(key)
  rescue
    ArgumentError -> nil
  end

  defp record_success_telemetry(result, dims, actor, incoming, configured_agent) do
    :ok = Telemetry.record("qa.custom_agent.execution.complete", 1, dims)
    :ok = Telemetry.record("qa.answer.count", 1, dims)

    if is_integer(result.latency_ms),
      do: Telemetry.record("qa.answer.latency_ms", result.latency_ms, dims),
      else: :ok

    :ok = record_token_telemetry(result, token_telemetry_dimensions(result, dims))
    :ok = record_llm_call_telemetry(result, dims, actor, incoming, configured_agent)

    if is_number(result.confidence_score) do
      :ok = Telemetry.record("qa.answer.confidence", result.confidence_score, dims)

      bucket =
        cond do
          result.confidence_score >= 0.9 -> "qa.answer.confidence.bucket.gt_90"
          result.confidence_score >= 0.7 -> "qa.answer.confidence.bucket.gt_70"
          true -> "qa.answer.confidence.bucket.lt_70"
        end

      Telemetry.record(bucket, 1, dims)
    else
      :ok
    end
  end

  defp record_token_telemetry(result, dims) when is_map(result) do
    :ok =
      maybe_record_token_metric(
        "qa.tokens.prompt",
        Map.get(result, :prompt_tokens),
        dims
      )

    :ok =
      maybe_record_token_metric(
        "qa.tokens.completion",
        Map.get(result, :completion_tokens),
        dims
      )

    maybe_record_token_metric(
      "qa.tokens.total",
      Map.get(result, :total_tokens),
      dims
    )
  end

  defp maybe_record_token_metric(_metric_key, value, _dims) when not is_integer(value), do: :ok

  defp maybe_record_token_metric(metric_key, value, dims),
    do: Telemetry.record(metric_key, value, dims)

  defp record_llm_call_telemetry(result, dims, actor, incoming, configured_agent) do
    configured_provider = configured_provider(configured_agent)
    dims = Map.put(dims, :llm_usage_attribution, @llm_usage_attribution)

    result
    |> Map.get(:llm_calls, [])
    |> Enum.each(fn call ->
      call_dims = llm_call_dimensions(dims, call, actor, incoming, configured_provider)

      :ok = Telemetry.record("qa.llm.call.count", 1, call_dims)
      :ok = maybe_record_token_metric("qa.llm.tokens.prompt", call[:input_tokens], call_dims)
      :ok = maybe_record_token_metric("qa.llm.tokens.completion", call[:output_tokens], call_dims)
      :ok = maybe_record_token_metric("qa.llm.tokens.total", call[:total_tokens], call_dims)
    end)

    :ok
  end

  defp token_telemetry_dimensions(%{llm_calls: [_ | _]}, dimensions),
    do: Map.put(dimensions, :llm_usage_attribution, @llm_usage_attribution)

  defp token_telemetry_dimensions(_result, dimensions), do: dimensions

  defp record_partial_llm_telemetry(partial, dims, actor, incoming, selected_agent_result)
       when is_map(partial) do
    configured_agent =
      case selected_agent_result do
        {:ok, selected} -> selected
        _ -> nil
      end

    record_llm_call_telemetry(partial, dims, actor, incoming, configured_agent)
  end

  defp record_partial_llm_telemetry(_partial, _dims, _actor, _incoming, _selected_agent_result),
    do: :ok

  defp telemetry_actor({:ok, actor}), do: actor
  defp telemetry_actor(_), do: nil

  defp llm_call_dimensions(base, call, actor, incoming, configured_provider) do
    {provider, model} = llm_provider_and_model(call[:model], configured_provider)

    base
    |> maybe_put_dimension(:llm_provider, provider)
    |> maybe_put_dimension(:model, model)
    |> put_actor_dimensions(actor)
    |> maybe_put_dimension(:conversation_id, metadata_value(incoming, :conversation_id))
    |> maybe_put_dimension(:session_id, metadata_value(incoming, :session_id))
  end

  defp llm_provider_and_model(model, configured_provider) when is_binary(model) do
    case String.split(model, ":", parts: 2) do
      [provider, model_name] when provider != "" and model_name != "" -> {provider, model_name}
      _ -> {configured_provider, model}
    end
  end

  defp llm_provider_and_model(_model, configured_provider), do: {configured_provider, nil}

  defp configured_provider(%Zaq.Agent.ConfiguredAgent{} = configured_agent) do
    with provider when is_binary(provider) <- Agent.provider_for_agent(configured_agent),
         true <- ProviderSpec.known_provider?(provider),
         {:ok, runtime_provider} <- Agent.runtime_provider_for_agent(configured_agent) do
      to_string(runtime_provider)
    else
      _ -> nil
    end
  end

  defp configured_provider(_), do: nil

  defp put_actor_dimensions(dimensions, actor) do
    case ExecutionActor.identity(actor) do
      {:ok, {:person, id}} ->
        dimensions
        |> Map.put(:actor_type, "person")
        |> Map.put(:actor_id, to_string(id))
        |> Map.put(:person_id, to_string(id))

      {:ok, {kind, subject}} ->
        dimensions
        |> Map.put(:actor_type, to_string(kind))
        |> Map.put(:actor_id, subject)

      _ ->
        dimensions
    end
  end

  defp metadata_value(%Incoming{metadata: metadata}, key) when is_map(metadata),
    do: Map.get(metadata, key) || Map.get(metadata, Atom.to_string(key))

  defp metadata_value(_incoming, _key), do: nil

  defp maybe_put_dimension(dimensions, _key, nil), do: dimensions
  defp maybe_put_dimension(dimensions, _key, ""), do: dimensions
  defp maybe_put_dimension(dimensions, key, value), do: Map.put(dimensions, key, value)

  defp normalize_status_result(%Incoming{} = updated_incoming, _fallback_incoming),
    do: updated_incoming

  defp normalize_status_result(_other, %Incoming{} = fallback_incoming), do: fallback_incoming

  defp telemetry_dimensions(incoming, selected_agent_result) do
    base = incoming_telemetry_dimensions(incoming)

    runtime =
      case selected_agent_result do
        {:ok, configured_agent} ->
          %{
            execution_path: "custom_agent",
            configured_agent_id: configured_agent.id,
            configured_agent_name: configured_agent.name
          }

        _ ->
          %{execution_path: "custom_agent"}
      end

    Map.merge(base, runtime)
  end

  defp incoming_telemetry_dimensions(%Incoming{} = incoming) do
    incoming.metadata
    |> Map.get("telemetry_dimensions", %{})
    |> Enum.reduce(%{}, fn
      {key, value}, acc when is_binary(key) ->
        try do
          Map.put(acc, String.to_existing_atom(key), value)
        rescue
          ArgumentError -> acc
        end

      {key, value}, acc when is_atom(key) ->
        Map.put(acc, key, value)

      _, acc ->
        acc
    end)
  end

  defp error_type(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp error_type({reason, _}) when is_atom(reason), do: Atom.to_string(reason)
  defp error_type(%{__struct__: mod}), do: inspect(mod)
  defp error_type(_), do: "unknown"

  # The actor travels on the dispatching %Zaq.Event{}; expose it to tools so
  # they see the same identity shape as workflow steps (StepRunner).
  defp event_actor(opts) do
    case Keyword.get(opts, :event) do
      %Event{actor: actor} -> actor
      _ -> nil
    end
  end

  defp node_router(opts) do
    Keyword.get(
      opts,
      :node_router,
      Application.get_env(:zaq, :pipeline_node_router_module, Zaq.NodeRouter)
    )
  end

  defp status_mod(opts) do
    Keyword.get(opts, :status_module, Zaq.Agent.Status)
  end
end
