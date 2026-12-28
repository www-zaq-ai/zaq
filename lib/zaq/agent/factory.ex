defmodule Zaq.Agent.Factory do
  @moduledoc """
  Runtime agent implementation used by every configured ZAQ agent.

  This module is the execution bridge between `Zaq.Agent.Executor` and the
  underlying `Jido.AI.Agent` process managed by `Zaq.Agent.ServerManager`.

  Key concerns handled here:

  - Runtime config assembly per configured agent via `runtime_config/1`:
    resolves enabled tool modules (`Zaq.Agent.Tools.Registry`), builds effective
    LLM options (system defaults from `Zaq.System` merged with per-agent
    overrides from `Zaq.Agent.ProviderSpec`), and derives the system prompt.
  - Cold-start memory hydration via `build_initial_context/3`, delegating to
    `Zaq.Agent.HistoryLoader` using scope information encoded in server IDs.
  - Safe request dispatch via `ask_with_config/4`, including server-state
    runtime-config fallback and best-effort system prompt synchronization before
    each ask.
  - Streamed request dispatch; callers consume runtime events from `ask_stream/3`
    for status updates, trace collection, and measurements.

  Typical flow:

  1. `Zaq.Agent.ServerManager` calls actor-bound `runtime_config/2` and
     `build_initial_context/3` when spawning a server.
  2. `Zaq.Agent.Executor` calls `ask_with_config/4` to run an incoming question.
  3. The request runs through Jido with the resolved tools, model opts, and
     synchronized prompt.

  Every run uses an explicitly selected configured agent; this module does not
  create a built-in fallback configuration.
  """

  use Jido.AI.Agent,
    name: "agent_factory",
    description: "Runtime-configured standard ZAQ agent",
    request_policy: :reject,
    request_transformer: Zaq.Agent.ContextWindow.RequestTransformer,
    plugins: [
      {Jido.MCP.Plugins.MCP, %{allowed_endpoints: :all}},
      Jido.MCP.JidoAI.Plugins.MCPAI
    ],
    tools: []

  alias Jido.Agent.Strategy.State, as: StrategyState
  alias Jido.AI.Context, as: AIContext
  alias Jido.AI.Skill.AgentIntegration

  alias Zaq.Agent.{
    ConfiguredAgent,
    HistoryLoader,
    InputPrompt,
    MediaResultTransformer,
    OpaqueAliases,
    ProviderModels,
    ProviderSpec,
    RecordResultTransformer,
    Skills,
    Skills.Limits,
    TokenBudget
  }

  alias Jido.AI.ToolAdapter
  alias Zaq.Agent.Tools.{ActionContract, Registry}
  alias Zaq.Event
  alias Zaq.Identity.{ActorNormalizer, ExecutionActor}

  def strategy_opts do
    super()
    |> Keyword.delete(:model)
  end

  @doc "Reads only an exact native request's lifecycle, never another run's strategy snapshot."
  @spec request_state(pid(), String.t()) :: {:ok, map()} | {:error, term()}
  def request_state(pid, id) when is_pid(pid) and is_binary(id) do
    with true <- Process.alive?(pid),
         {:ok, %{raw_state: raw}} <- Jido.AgentServer.status(pid),
         request when is_map(request) <- get_in(raw, [:requests, id]) do
      strategy = raw[:__strategy__] || %{}

      {:ok,
       %{
         status: request.status,
         accepting?: request.status == :pending and strategy[:active_request_id] == id,
         error: request[:error],
         completed_at: request[:completed_at]
       }}
    else
      false -> {:error, :stale_runtime}
      nil -> {:error, :not_found}
      _ -> {:error, :native_state_unavailable}
    end
  catch
    :exit, _ -> {:error, :stale_runtime}
  end

  def request_state(_, _), do: {:error, :stale_runtime}

  @doc "Reads one live incarnation's bound actor/scope and exact native request, without presentation snapshots."
  @spec request_target(map(), String.t() | nil) :: {:ok, map()} | {:error, term()}
  def request_target(%{runtime_pid: pid} = candidate, request_id \\ nil) do
    with true <- Process.alive?(pid),
         {:ok, %{raw_state: raw}} <- Jido.AgentServer.status(pid),
         id when is_binary(id) <- request_id || get_in(raw, [:__strategy__, :active_request_id]),
         request when is_map(request) <- get_in(raw, [:requests, id]),
         true <- is_nil(request_id) or id == request_id,
         true <-
           not candidate.canonical_execution or is_binary(candidate.execution_user_message_id),
         true <- is_nil(candidate.lease_token) or candidate.lease_request_id == id do
      scope = raw[:execution_scope]

      if is_nil(candidate.requested_scope) or candidate.requested_scope == scope do
        {:ok,
         candidate
         |> Map.drop([:requested_scope, :lease_request_id])
         |> Map.merge(%{
           request_id: id,
           actor: raw[:execution_actor],
           execution_scope: scope,
           accepting?:
             request.status == :pending and
               get_in(raw, [:__strategy__, :active_request_id]) == id
         })}
      else
        {:error, :not_found}
      end
    else
      _ -> {:error, :not_found}
    end
  catch
    :exit, _ -> {:error, :stale_runtime}
  end

  @impl true
  def on_before_cmd(agent, {:ai_react_start, params} = action) do
    # Jido builds worker budgets from strategy config, not ask options. Resolve
    # from the live registry so hot-added/removed tools affect the next run only.
    config = Jido.AI.get_strategy_config(agent)
    default_timeout = Keyword.fetch!(strategy_opts(), :tool_timeout_ms)
    tools = request_tool_list(params, config.tools)
    timeout = max(tool_timeout_ms(tools) || default_timeout, default_timeout)

    agent =
      StrategyState.update(agent, fn state ->
        state
        |> put_in([:config, :tool_timeout_ms], timeout)
        |> apply_request_retry_policy(tools)
      end)

    super(agent, action)
  end

  def on_before_cmd(agent, action), do: super(agent, action)

  @impl true
  def on_after_cmd(agent, {:ai_react_start, _params} = action, directives) do
    agent =
      StrategyState.update(agent, fn state ->
        case Map.pop(state, :original_tool_retries) do
          {nil, state} -> state
          {retries, state} -> put_in(state, [:config, :tool_max_retries], retries)
        end
      end)

    super(agent, action, directives)
  end

  def on_after_cmd(agent, action, directives), do: super(agent, action, directives)

  defp request_tool_list(%{tools: tools}, _default) when is_map(tools), do: Map.values(tools)
  defp request_tool_list(%{tools: tools}, _default) when is_list(tools), do: tools
  defp request_tool_list(_params, default), do: default

  # The pinned ReAct runtime applies its retry budget per request, not per tool.
  defp apply_request_retry_policy(state, tools) do
    if Enum.any?(tools, &ActionContract.single_attempt?/1) do
      state
      |> Map.put(:original_tool_retries, state.config.tool_max_retries)
      |> put_in([:config, :tool_max_retries], 0)
    else
      state
    end
  end

  @impl Jido.AI.ToolInterceptor
  def before_tool_call(tool_call, context) do
    OpaqueAliases.expand_tool_call(tool_call, context)
  end

  @impl Jido.AI.ToolInterceptor
  def after_tool_call(tool_call, result, context) do
    with {:ok, result} <- MediaResultTransformer.project_tool_result(tool_call, result, context),
         {:ok, result} <- OpaqueAliases.alias_tool_result(tool_call, result, context) do
      RecordResultTransformer.project_tool_result(tool_call, result, context)
    end
  end

  @doc """
  Resolves the runtime configuration map for a configured agent.

  Resolves tool modules from `enabled_tool_keys` unioned with attached skill tools
  (`Zaq.Agent.Skills.provisioned_tool_keys/2`) via `Tools.Registry`, uses the agent's own
  LLM sampling opts from `ProviderSpec`, and returns the
  agent's `job` field plus the native skill index as the system prompt.

  Returns `{:ok, %{tools: [...], llm_opts: [...], system_prompt: binary()}}` or
  `{:error, reason}` if tool resolution fails.

  This path is for structural inspection only. Live execution uses the immutable runtime
  configuration cached when `ServerManager` creates the server.
  """
  @spec runtime_config(ConfiguredAgent.t()) :: {:ok, map()} | {:error, term()}
  def runtime_config(%ConfiguredAgent{} = configured_agent) do
    build_runtime_config(configured_agent, ProviderSpec.llm_opts(configured_agent))
  end

  defp build_runtime_config(%ConfiguredAgent{} = configured_agent, llm_opts) do
    skills = Skills.enabled_for_agent(configured_agent)
    credential = ProviderSpec.resolve_credential(configured_agent)
    model = ProviderModels.model_for_credential(credential, configured_agent.model)

    with {:ok, skill_integration} <- skill_runtime_integration(skills),
         {:ok, tools} <-
           Registry.resolve_modules(Skills.provisioned_tool_keys(configured_agent, skills)) do
      {:ok,
       %{
         tools: Enum.uniq(tools ++ skill_integration.tools),
         llm_opts:
           ProviderSpec.with_agent_token_budget(
             llm_opts,
             configured_agent,
             budget_provider(%{configured_agent | credential: credential})
           ),
         system_prompt: runtime_system_prompt(configured_agent, skill_integration),
         tool_context: skill_integration.tool_context,
         context_window: context_window_config(configured_agent, TokenBudget.limits(model))
       }}
    end
  end

  defp budget_provider(configured_agent) do
    case ProviderSpec.build(configured_agent) do
      {:ok, %{provider: provider}} -> provider
      {:error, _} -> nil
    end
  end

  @doc """
  Builds lifecycle runtime configuration with an explicit, validated execution actor.
  The actor is retained independently from per-request tool context. `runtime_config/1`
  remains available for structural configuration inspection.
  """
  @spec runtime_config(ConfiguredAgent.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def runtime_config(%ConfiguredAgent{} = configured_agent, opts) do
    with {:ok, actor} <- ExecutionActor.validate(Keyword.get(opts, :actor)),
         {:ok, runtime_credential} <- resolve_authentication(configured_agent, actor, opts),
         {:ok, llm_opts} <- resolved_llm_opts(configured_agent, runtime_credential),
         {:ok, config} <- build_runtime_config(configured_agent, llm_opts) do
      {:ok,
       config
       |> Map.put(:execution_actor, actor)
       |> put_credential_dependency(resolved_credential(runtime_credential), actor)
       |> Map.update!(:tool_context, &Map.put(&1, :actor, actor))}
    end
  end

  defp resolve_authentication(%ConfiguredAgent{} = configured_agent, actor, opts) do
    case ai_provider_credential_id(configured_agent) do
      nil ->
        {:ok, nil}

      credential_id ->
        event =
          Event.new(%{credential_id: credential_id}, :engine,
            actor: actor,
            opts: [action: :resolve_ai_runtime_credential, confidential: true]
          )

        node_router = Keyword.get(opts, :node_router_module, Zaq.NodeRouter)

        case node_router.dispatch(event).response do
          {:ok, %{credential: credential, resolved_credential: %{} = resolved}}
          when is_map(credential) ->
            {:ok, %{credential: credential, resolved_credential: resolved}}

          {:ok, nil} ->
            {:ok, nil}

          {:error, _} = error ->
            error

          other ->
            {:error, {:invalid_runtime_credential_response, other}}
        end
    end
  end

  defp ai_provider_credential_id(%ConfiguredAgent{credential: %{id: id}}) when is_integer(id),
    do: id

  defp ai_provider_credential_id(%ConfiguredAgent{credential_id: id}) when is_integer(id), do: id
  defp ai_provider_credential_id(_configured_agent), do: nil

  defp resolved_llm_opts(configured_agent, nil),
    do: ProviderSpec.llm_opts(configured_agent, nil)

  defp resolved_llm_opts(
         configured_agent,
         %{credential: credential, resolved_credential: resolved}
       ),
       do: ProviderSpec.llm_opts(%{configured_agent | credential: credential}, resolved)

  defp resolved_credential(nil), do: nil
  defp resolved_credential(%{resolved_credential: resolved}), do: resolved

  defp put_credential_dependency(config, nil, _actor), do: config

  defp put_credential_dependency(config, resolved, actor) do
    Map.put(config, :credential_dependency, %{
      credential_id: resolved.credential_id,
      effective_person_id: ActorNormalizer.person_id(actor),
      grant_id: resolved.grant_id,
      owner_type: resolved.owner_type,
      expires_at: resolved.expires_at
    })
  end

  defp skill_runtime_integration([]), do: {:ok, %{tools: [], index: "", tool_context: %{}}}

  defp skill_runtime_integration(skills) do
    AgentIntegration.prepare(
      specs: Skills.to_specs(skills),
      paths: [],
      resource_provider: {Zaq.Agent.Skill.ResourceProvider, :handle},
      resource_policy: [
        binary: :allow,
        max_file_bytes: Limits.get(:resource_max_bytes),
        max_text_bytes: Limits.get(:resource_read_max_bytes)
      ]
    )
  end

  defp runtime_system_prompt(configured_agent, %{index: index}) when is_binary(index) do
    [configured_agent.job || "", index, InputPrompt.system_instruction()]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
  end

  @doc """
  Builds the initial `Jido.AI.Context` for a cold-started agent by loading recent history.

  Routes to conversation history when `incoming.metadata.conversation_id` is present,
  otherwise loads by `person_id` + normalized provider. Returns an empty context when
  `incoming` is `nil` or the relevant identifiers are absent.

  When `context` is a pre-built `Jido.AI.Context` (e.g. `RunAgent` supplies the
  step's turns via `opts[:context]`), it is used **as-is** and no history is loaded
  — the caller has already assembled the agent's entire starting context. This is
  exactly right for a per-step workflow scope, which would load no DB history anyway.
  Otherwise (`nil`), history is loaded only from the explicit Engine-issued history binding.
  Runtime server IDs are opaque process names and are never parsed for persistence identity.
  """
  @spec build_initial_context(ConfiguredAgent.t(), String.t(), AIContext.t() | nil) ::
          AIContext.t()
  def build_initial_context(configured_agent, server_id, context \\ nil)

  def build_initial_context(configured_agent, server_id, context),
    do: build_initial_context(configured_agent, server_id, context, nil)

  @spec build_initial_context(ConfiguredAgent.t(), String.t(), AIContext.t() | nil, map() | nil) ::
          AIContext.t()
  def build_initial_context(configured_agent, server_id, context, history_binding)

  def build_initial_context(%ConfiguredAgent{}, _server_id, %AIContext{} = context, _binding),
    do: context

  def build_initial_context(%ConfiguredAgent{}, server_id, _context, history_binding) do
    HistoryLoader.load_context(history_binding || %{}, opaque_alias_scope: server_id)
  end

  @doc """
  Sends a query to a running agent server with the configured agent's LLM and tool settings.

  Reads `runtime_config` from the server's live state when available, falling back to
  `runtime_config/1` on a cold server. Ensures the system prompt is set before dispatching,
  retrying up to 4 times with a 20 ms backoff if `set_system_prompt` fails.

  Returns `{:ok, %{request: request_handle, events: events}}` for callers to reduce
  through `Zaq.Agent.StreamEvents.consume/3`, or `{:error, reason}`.

  ## Options

  - `:timeout` — ask timeout in milliseconds; defaults to `300_000`
  - `:tool_context` — trusted context passed to tools; `:actor` supplies caller identity
  - Any other opts are forwarded to the underlying `Jido.AI.Agent` ask call
  """
  @spec ask_with_config(GenServer.server(), String.t(), ConfiguredAgent.t(), keyword()) ::
          {:ok, %{request: term(), events: Enumerable.t()}} | {:error, term()}
  def ask_with_config(server, query, %ConfiguredAgent{} = configured_agent, opts \\ [])
      when is_binary(query) do
    skills = Skills.enabled_for_agent(configured_agent)

    with {:ok, _tools} <-
           Registry.resolve_modules(Skills.provisioned_tool_keys(configured_agent, skills)),
         {:ok, skill_integration} <- skill_runtime_integration(skills),
         {:ok, config} <- server_runtime_config(server, configured_agent),
         :ok <- ensure_native_skill_tools_registered(server, skill_integration),
         {:ok, opts} <-
           Registry.request_tools(
             server,
             configured_agent.enabled_tool_keys || [],
             opts
           ),
         prompt <- runtime_system_prompt(configured_agent, skill_integration),
         :ok <- ensure_system_prompt(server, prompt) do
      ask_opts =
        opts
        |> Keyword.put(:llm_opts, Map.get(config, :llm_opts, []))
        |> Keyword.put(:max_iterations, configured_agent.max_iterations || 10)
        |> Keyword.put_new(:timeout, 300_000)
        |> put_runtime_tool_context(skill_integration)
        |> put_context_window(config)
        |> put_execution_boundary(configured_agent.id, config[:execution_actor])

      ask_stream(server, query, ask_opts)
    end
  end

  defp put_execution_boundary(opts, configured_agent_id, runtime_actor) do
    root = Ecto.UUID.generate()
    refs = Map.put(Keyword.get(opts, :extra_refs, %{}), :execution_root, root)

    context =
      opts
      |> Keyword.get(:tool_context, %{})
      |> Map.put(:execution_root, root)

    context =
      case Map.get(context, :actor, runtime_actor) do
        %{} = actor ->
          actor =
            actor
            |> Map.delete("configured_agent_id")
            |> Map.put(:configured_agent_id, configured_agent_id)

          Map.put(context, :actor, actor)

        _ ->
          context
      end

    opts |> Keyword.put(:extra_refs, refs) |> Keyword.put(:tool_context, context)
  end

  defp context_window_config(%ConfiguredAgent{} = configured_agent, limits) do
    window = %{
      max_context_tokens: configured_agent.model_max_context_tokens || 5_000,
      tokens_per_character: 0.5,
      safety_margin: TokenBudget.safety_margin()
    }

    if limits.input, do: Map.put(window, :max_input_tokens, limits.input), else: window
  end

  @doc """
  Applies an idle history snapshot to one exact runtime PID and verifies Jido's
  applied-operation receipt. The lifecycle caller must hold exclusive admission
  through this operation; this helper does not acquire a scope lease. Active runs
  are rejected before dispatch, never deliberately queued for later replacement.
  """
  @spec apply_history_context(pid(), AIContext.t(), String.t()) :: :ok | {:error, atom()}
  def apply_history_context(pid, %AIContext{} = context, op_id)
      when is_pid(pid) and is_binary(op_id) and op_id != "" do
    with {:ok, %{raw_state: %{__strategy__: strategy}}} <- Jido.AgentServer.status(pid),
         :ok <- history_context_idle(strategy),
         signal <-
           Jido.Signal.new!(
             "ai.react.context.modify",
             %{
               op_id: op_id,
               operation: %{type: :replace, reason: :system, result_context: context}
             },
             source: "/zaq/agent/history"
           ),
         {:ok, agent} <- Jido.AgentServer.call(pid, signal, 5_000) do
      confirm_history_context(StrategyState.get(agent, %{}), context, op_id)
    else
      {:error, :runtime_busy} = error -> error
      _ -> {:error, :context_apply_failed}
    end
  catch
    :exit, _ -> {:error, :runtime_unavailable}
  end

  def apply_history_context(_pid, _context, _op_id), do: {:error, :invalid_context_operation}

  @doc "Checks actual native activity for an exact incarnation; callers perform it outside Manager."
  def history_runtime_idle(pid) when is_pid(pid) do
    with {:ok, %{raw_state: raw}} <- Jido.AgentServer.status(pid),
         strategy when is_map(strategy) <- raw[:__strategy__],
         do: history_context_idle(strategy)
  catch
    :exit, _ -> {:error, :native_state_unavailable}
  end

  defp history_context_idle(strategy) do
    if is_binary(strategy[:active_request_id]) or
         strategy[:status] in [:awaiting_llm, :awaiting_tool],
       do: {:error, :runtime_busy},
       else: :ok
  end

  defp confirm_history_context(strategy, context, op_id) do
    if op_id in Map.get(strategy, :applied_context_ops, []) and
         is_nil(strategy[:pending_context_op]) and strategy[:context] == context,
       do: :ok,
       else: {:error, :context_apply_unconfirmed}
  end

  defp put_context_window(opts, config) do
    context =
      opts
      |> Keyword.get(:tool_context, %{})
      |> case do
        %{} = context -> context
        _ -> %{}
      end
      |> Map.put(:context_window, Map.get(config, :context_window, %{}))

    context = Map.put(context, :tool_event_sink, {:pid, self()})
    Keyword.put(opts, :tool_context, context)
  end

  defp put_runtime_tool_context(opts, skill_integration) do
    runtime_context = Map.get(skill_integration, :tool_context, %{})

    context =
      opts
      |> Keyword.get(:tool_context, %{})
      |> case do
        %{} = context -> Map.merge(context, runtime_context)
        _ -> runtime_context
      end

    Keyword.put(opts, :tool_context, context)
  end

  @doc """
  Per-tool react execution timeout (ms) required by `tools`, or `nil` to use
  jido_ai's default (15s).

  A tool that needs longer than the default (e.g. browser automation, whose cold
  commands can exceed 15s and would otherwise abort the run) declares the minimum
  it requires via an optional `tool_timeout_ms/0` on its module. This maps
  generically over the enabled tool modules and takes the maximum — Factory holds
  no per-tool knowledge; tools that declare nothing keep the responsive default.

  Before each request, Factory applies this minimum to Jido's strategy config
  using the live registered tools. Removing the last declaring tool restores the
  inherited strategy default; ask options do not configure execution budgets.
  """
  @spec tool_timeout_ms([ToolAdapter.tool()]) :: pos_integer() | nil
  def tool_timeout_ms(tools) when is_list(tools) do
    tools
    |> Enum.flat_map(&tool_timeouts/1)
    |> Enum.max(fn -> nil end)
  end

  defp tool_timeouts(%Jido.Action.Catalog.Entry{timeout: timeout})
       when timeout > 0 and is_integer(timeout),
       do: [timeout]

  defp tool_timeouts(tool) do
    module = ToolAdapter.action_module(tool)

    if Code.ensure_loaded?(module) and function_exported?(module, :tool_timeout_ms, 0),
      do: [module.tool_timeout_ms()],
      else: []
  end

  @doc """
  Awaits a request handle or the stream envelope returned by `ask_with_config/4`.
  """
  @spec await(term(), keyword()) :: {:ok, term()} | {:error, term()}
  def await(%{request: request}, opts), do: await(request, opts)
  def await(request, opts), do: super(request, opts)

  defp server_runtime_config(server, _configured_agent) do
    case Jido.AgentServer.status(server) do
      {:ok, %{raw_state: %{runtime_config: %{} = config}}} ->
        {:ok, config}

      _ ->
        {:error, :missing_runtime_config}
    end
  end

  defp ensure_native_skill_tools_registered(_server, %{tools: tools}) when tools in [nil, []],
    do: :ok

  defp ensure_native_skill_tools_registered(server, %{tools: tools}) do
    case Jido.AI.list_tools(server) do
      {:ok, registered} when is_list(registered) ->
        missing = tools -- registered

        if missing == [] do
          :ok
        else
          {:error, {:runtime_sync_required, Enum.map(missing, & &1.name())}}
        end

      {:error, reason} ->
        {:error, {:runtime_sync_check_failed, reason}}
    end
  end

  defp ensure_system_prompt(_server, prompt) when prompt in [nil, ""], do: :ok

  defp ensure_system_prompt(server, prompt) when is_binary(prompt) do
    case current_system_prompt(server) do
      ^prompt ->
        :ok

      _other ->
        do_set_system_prompt(server, prompt, 4)
    end
  end

  defp current_system_prompt(server) do
    case Jido.AgentServer.status(server) do
      {:ok, %{raw_state: %{__strategy__: %{config: %{system_prompt: prompt}}}}}
      when is_binary(prompt) ->
        prompt

      _ ->
        nil
    end
  end

  defp do_set_system_prompt(_server, _prompt, 0), do: {:error, :system_prompt_config_failed}

  defp do_set_system_prompt(server, prompt, attempts_left) do
    case Jido.AI.set_system_prompt(server, prompt, timeout: 5_000) do
      {:ok, _agent} ->
        :ok

      {:error, _reason} ->
        Process.sleep(20)
        do_set_system_prompt(server, prompt, attempts_left - 1)
    end
  end
end
