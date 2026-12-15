defmodule Zaq.Agent.RuntimeSync do
  @moduledoc """
  Bridges configuration changes to live agent runtime state on the executor node.

  Handles three concerns:

  - **Agent lifecycle** — `configured_agent_created/2`, `configured_agent_updated/3`,
    and `configured_agent_deleted/2` persist DB changes and synchronously apply the
    corresponding runtime effect (start, hot-patch tools/MCP, or drain-and-stop).

  - **MCP endpoint lifecycle** — `mcp_endpoint_updated/2` persists endpoint changes
    (create, update, enable predefined, delete) and fans out the runtime effect to
    all active agents that reference the endpoint.

  - **Skill lifecycle** — `agent_skill_updated/3` and `agent_skill_deleted/2` persist
    skill changes and fan out a tool + MCP re-sync to all active agents that reference the
    skill. MCP endpoints a skill stops providing are unsynced per agent (overlap-safe —
    endpoints still supplied by the agent or another skill are left in place). Skill prompt
    changes need no fan-out: the effective system prompt is recomputed on every ask by
    `Zaq.Agent.Factory`.

  - **Runtime sync primitives** — `sync_agent_runtime/3`,
    `sync_agent_configured_tools/3`, and `sync_agent_mcp_assignments/3` reconcile
    a live agent server's tool set and MCP endpoint registrations against the current
    DB configuration.
  """

  require Logger

  alias Jido.AI.Skill.AgentIntegration
  alias Jido.MCP.JidoAI.ProxyRegistry
  alias Zaq.Agent
  alias Zaq.Agent.ConfiguredAgent
  alias Zaq.Agent.MCP
  alias Zaq.Agent.MCP.Runtime
  alias Zaq.Agent.MCP.SignalAdapter
  alias Zaq.Agent.MCP.TimeoutTransition
  alias Zaq.Agent.ServerManager
  alias Zaq.Agent.Skills
  alias Zaq.Agent.Tools.Registry

  @doc """
  Syncs both configured tools and MCP endpoint assignments for a running agent server.

  Returns `{:ok, %{tools: tools_result, mcp: mcp_result}}` on success, or
  `{:error, reason}` if either sync step fails.
  """
  @spec sync_agent_runtime(ConfiguredAgent.t(), GenServer.server(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def sync_agent_runtime(%ConfiguredAgent{} = agent, server_ref, opts \\ []) do
    with {:ok, tools} <- sync_agent_configured_tools(agent, server_ref, opts),
         {:ok, mcp} <- sync_agent_mcp_assignments(agent, server_ref, opts) do
      {:ok, %{tools: tools, mcp: mcp}}
    end
  end

  @doc """
  Syncs MCP endpoint assignments to a running server from the agent's
  `enabled_mcp_endpoint_ids` unioned with the endpoint ids of its attached skills
  (`Skills.provisioned_mcp_endpoint_ids/2`).

  Iterates each endpoint ID and registers + syncs tools for enabled endpoints, skipping
  disabled or missing ones. This path is additive; removals are handled by the diff-driven
  unsync in `patch_agent_runtime/3` (agent edits) and `patch_skill_runtime/3` (skill edits).
  Returns `{:ok, map}` with `synced_endpoint_ids`, `skipped_endpoint_ids`, `warnings`, and
  `results`. Halts and returns `{:error, reason}` on the first hard failure.
  """
  @spec sync_agent_mcp_assignments(ConfiguredAgent.t(), GenServer.server(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def sync_agent_mcp_assignments(%ConfiguredAgent{} = agent, server_ref, opts \\ []) do
    skills_module = Keyword.get(opts, :skills_module, Skills)

    endpoint_ids =
      skills_module.provisioned_mcp_endpoint_ids(agent, skills_module.enabled_for_agent(agent))

    mcp_module = Keyword.get(opts, :mcp_module, MCP)

    reduce_result =
      Enum.reduce_while(endpoint_ids, {[], [], [], []}, fn endpoint_id,
                                                           {synced_acc, skipped_acc, warnings_acc,
                                                            results_acc} ->
        case sync_added_endpoint(server_ref, endpoint_id, opts, mcp_module) do
          {:ok, %{status: :ok} = result} ->
            {:cont,
             {[endpoint_id | synced_acc], skipped_acc, warnings_acc, [result | results_acc]}}

          {:ok, %{status: :warning} = result} ->
            {:cont,
             {[endpoint_id | synced_acc], skipped_acc, [result | warnings_acc],
              [result | results_acc]}}

          {:ok, %{status: :skipped} = result} ->
            {:cont,
             {synced_acc, [endpoint_id | skipped_acc], warnings_acc, [result | results_acc]}}

          {:error, reason} ->
            {:halt,
             {:error,
              {:mcp_sync_failed,
               %{endpoint_id: endpoint_id, reason: reason, results: Enum.reverse(results_acc)}}}}
        end
      end)

    case reduce_result do
      {:error, _reason} = error ->
        error

      {synced, skipped, warnings, results} ->
        if warnings != [] do
          Logger.warning("MCP sync warnings for agent #{agent.id}: #{inspect(warnings)}")
        end

        {:ok,
         %{
           synced_endpoint_ids: Enum.reverse(synced),
           skipped_endpoint_ids: Enum.reverse(skipped),
           warnings: Enum.reverse(warnings),
           results: Enum.reverse(results)
         }}
    end
  end

  @doc """
  Reconciles the tool set on a running agent server against the runtime config that
  `Factory` would install for the agent, including native Jido skill tools.

  Adds tools that are desired but not registered, and removes tools that are registered but
  no longer desired (only those owned by the managed registry). Returns `{:ok, map}` with
  `added_tools`, `removed_tools`, `add_results`, and `remove_results`.
  """
  @spec sync_agent_configured_tools(ConfiguredAgent.t(), GenServer.server(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def sync_agent_configured_tools(%ConfiguredAgent{} = agent, server_ref, opts \\ []) do
    with {:ok, desired_tools} <- desired_tool_modules(agent, opts),
         {:ok, current_tools} <- list_tools(server_ref, opts) do
      managed_tools = managed_tool_modules()

      desired_set = MapSet.new(desired_tools)
      current_set = MapSet.new(current_tools)

      to_add = MapSet.difference(desired_set, current_set) |> MapSet.to_list()

      to_remove =
        current_tools
        |> Enum.filter(&MapSet.member?(managed_tools, &1))
        |> Enum.reject(&MapSet.member?(desired_set, &1))

      added_results = Enum.map(to_add, &register_tool(server_ref, &1, opts))
      removed_results = Enum.map(to_remove, &unregister_tool(server_ref, &1, opts))

      {:ok,
       %{
         added_tools: Enum.map(to_add, &tool_name/1),
         removed_tools: Enum.map(to_remove, &tool_name/1),
         add_results: added_results,
         remove_results: removed_results
       }}
    end
  end

  defp desired_tool_modules(agent, opts) do
    skills_module = Keyword.get(opts, :skills_module, Skills)
    skills = skills_module.enabled_for_agent(agent)
    desired_keys = skills_module.provisioned_tool_keys(agent, skills)

    with {:ok, registry_tools} <- Registry.resolve_modules(desired_keys),
         {:ok, integration} <- native_skill_integration(skills_module, skills) do
      {:ok, Enum.uniq(registry_tools ++ integration.tools)}
    end
  end

  defp native_skill_integration(Skills, []), do: {:ok, %{tools: []}}

  defp native_skill_integration(Skills, skills) do
    AgentIntegration.prepare(
      specs: Skills.to_specs(skills),
      paths: [],
      resource_provider: {Zaq.Agent.Skill.ResourceProvider, :handle}
    )
  end

  defp native_skill_integration(_skills_module, _skills), do: {:ok, %{tools: []}}

  @doc """
  Persists a new configured agent and starts its runtime.

  Returns `{:ok, %{agent: agent, runtime: runtime}}` or `{:error, reason}`.
  """
  @spec configured_agent_created(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def configured_agent_created(attrs, opts \\ []) when is_map(attrs) do
    agent_module = Keyword.get(opts, :agent_module, Agent)

    with {:ok, agent} <- agent_module.create_agent(attrs),
         {:ok, runtime} <- patch_agent_runtime(nil, agent, opts) do
      {:ok, %{agent: agent, runtime: runtime}}
    end
  end

  @doc """
  Persists updates to a configured agent and hot-patches its runtime.

  Skips the runtime patch if no runtime-relevant fields changed. Stops the server if the
  agent is set to inactive. Returns `{:ok, %{agent: updated, runtime: runtime}}` or
  `{:error, reason}`.
  """
  @spec configured_agent_updated(integer(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def configured_agent_updated(id, attrs, opts \\ []) when is_integer(id) and is_map(attrs) do
    agent_module = Keyword.get(opts, :agent_module, Agent)
    existing = agent_module.get_agent!(id)

    with {:ok, updated} <- agent_module.update_agent(existing, attrs),
         {:ok, runtime} <- patch_agent_runtime(existing, updated, opts) do
      {:ok, %{agent: updated, runtime: runtime}}
    end
  end

  @doc """
  Deletes a configured agent from the database and signals its server to drain and stop.

  Returns `{:ok, %{agent: deleted, runtime: %{strategy: :drain_and_stop}}}` or
  `{:error, reason}`.
  """
  @spec configured_agent_deleted(integer(), keyword()) :: {:ok, map()} | {:error, term()}
  def configured_agent_deleted(id, opts \\ []) when is_integer(id) do
    agent_module = Keyword.get(opts, :agent_module, Agent)
    agent = agent_module.get_agent!(id)

    case agent_module.delete_agent(agent) do
      {:ok, deleted} -> {:ok, %{agent: deleted, runtime: %{strategy: :drain_and_stop}}}
      other -> other
    end
  end

  @doc """
  Persists updates to an agent skill and re-syncs tools on all active agents using it.

  Prompt-only changes (body, description) also go through here — the fan-out is a no-op
  for tools and the effective system prompt self-heals on each agent's next ask.
  Returns `{:ok, %{skill: updated, runtime: runtime}}` or `{:error, reason}`.
  """
  @spec agent_skill_updated(integer(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def agent_skill_updated(id, attrs, opts \\ []) when is_integer(id) and is_map(attrs) do
    skills_module = Keyword.get(opts, :skills_module, Skills)
    skill = skills_module.get_skill!(id)
    previous_mcp_ids = active_skill_endpoint_ids(skill)

    with {:ok, updated} <- skills_module.update_skill(skill, attrs),
         removed_mcp_ids <- previous_mcp_ids -- active_skill_endpoint_ids(updated),
         {:ok, runtime} <- patch_skill_runtime(updated.id, removed_mcp_ids, opts) do
      {:ok, %{skill: updated, runtime: runtime}}
    end
  end

  @doc """
  Deletes an agent skill and re-syncs tools on all active agents that referenced it.

  Agents keep the ghost id in `enabled_skill_ids`; runtime resolution drops it, so the
  fan-out removes the skill's tools from live servers. Returns
  `{:ok, %{skill: deleted, runtime: runtime}}` or `{:error, reason}`.
  """
  @spec agent_skill_deleted(integer(), keyword()) :: {:ok, map()} | {:error, term()}
  def agent_skill_deleted(id, opts \\ []) when is_integer(id) do
    skills_module = Keyword.get(opts, :skills_module, Skills)
    skill = skills_module.get_skill!(id)
    removed_mcp_ids = skill.enabled_mcp_endpoint_ids || []

    with {:ok, deleted} <- skills_module.delete_skill(skill),
         {:ok, runtime} <- patch_skill_runtime(skill.id, removed_mcp_ids, opts) do
      {:ok, %{skill: deleted, runtime: runtime}}
    end
  end

  @doc """
  Persists an MCP endpoint change and propagates it to all active agents using that endpoint.

  `request` must include an `:action` key (`:create`, `:update`, `:enable_predefined`, or
  `:delete`) plus any required `:id` / `:attrs` fields. Returns
  `{:ok, %{endpoint: endpoint, runtime: runtime}}` or `{:error, reason}`.
  """
  @spec mcp_endpoint_updated(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def mcp_endpoint_updated(request, opts \\ []) when is_map(request) do
    with {:ok, endpoint} <- persist_mcp_endpoint_update(request, opts),
         {:ok, runtime} <- patch_mcp_endpoint_runtime(endpoint, opts) do
      {:ok, %{endpoint: endpoint, runtime: runtime}}
    end
  end

  defp persist_mcp_endpoint_update(request, opts) do
    mcp_module = Keyword.get(opts, :mcp_module, MCP)

    action = normalize_action(map_get(request, :action))

    case action do
      :create ->
        mcp_module.create_mcp_endpoint(map_get(request, :attrs, %{}))

      :update ->
        id = map_get(request, :id)
        endpoint = mcp_module.get_mcp_endpoint!(id)
        mcp_module.update_mcp_endpoint(endpoint, map_get(request, :attrs, %{}))

      :enable_predefined ->
        mcp_module.enable_predefined(map_get(request, :predefined_id))

      :delete ->
        id = map_get(request, :id)
        endpoint = mcp_module.get_mcp_endpoint!(id)

        case mcp_module.delete_mcp_endpoint(endpoint) do
          {:ok, deleted} -> {:ok, %{deleted | status: "disabled"}}
          other -> other
        end

      _ ->
        {:error, {:invalid_request, request}}
    end
  end

  defp patch_agent_runtime(previous, agent, opts) do
    server_manager = Keyword.get(opts, :server_manager_module, ServerManager)

    cond do
      previous != nil and no_runtime_change?(previous, agent) ->
        retry_stale_mcp_assignments(agent, opts)

      agent.active != true ->
        _ = server_manager.stop_server(agent)
        {:ok, %{strategy: :drain_and_stop}}

      true ->
        {added, removed} = mcp_assignment_diff(previous, agent, opts)

        case server_manager.sync_runtime(agent) do
          {:ok, %{server_ref: _, runtime: runtime} = sync_result} ->
            build_hot_runtime_patch_result(runtime, sync_result, added, removed, opts)

          {:ok, %{runtime: %{strategy: :stopped_pending_lazy_restart}} = sync_result} ->
            {:ok,
             %{
               strategy: :stopped_pending_lazy_restart,
               added_mcp_endpoint_ids: added,
               removed_mcp_endpoint_ids: removed,
               unsync_results: [],
               stopped_server_ids: map_get(sync_result, :stopped_server_ids, [])
             }}

          {:ok, %{runtime: %{strategy: :no_running_servers}} = sync_result} ->
            {:ok,
             %{
               strategy: :no_running_servers,
               added_mcp_endpoint_ids: added,
               removed_mcp_endpoint_ids: removed,
               unsync_results: [],
               stopped_server_ids: map_get(sync_result, :stopped_server_ids, [])
             }}

          {:error, _reason} = error ->
            error
        end
    end
  end

  defp build_hot_runtime_patch_result(runtime, sync_result, added, removed, opts) do
    with {:ok, unsync_results} <- unsync_removed_endpoints(sync_result, removed, opts) do
      {:ok,
       %{
         strategy: :hot_runtime_patch,
         tools_runtime: map_get(runtime, :tools, %{}),
         mcp_runtime: map_get(runtime, :mcp, %{}),
         added_mcp_endpoint_ids: added,
         removed_mcp_endpoint_ids: removed,
         unsync_results: unsync_results,
         stopped_server_ids: map_get(sync_result, :stopped_server_ids, [])
       }}
    end
  end

  defp patch_skill_runtime(skill_id, removed_mcp_endpoint_ids, opts) do
    agent_module = Keyword.get(opts, :agent_module, Agent)
    server_manager = Keyword.get(opts, :server_manager_module, ServerManager)
    skills_module = Keyword.get(opts, :skills_module, Skills)

    impacted_agents =
      agent_module.list_agents_with_skill(skill_id)
      |> Enum.filter(&(&1.active == true))

    Enum.reduce_while(impacted_agents, {:ok, []}, fn agent, {:ok, acc} ->
      with {:ok, result} <- server_manager.sync_runtime(agent),
           {:ok, unsync_results} <-
             unsync_skill_removed_endpoints(
               agent,
               result,
               removed_mcp_endpoint_ids,
               skills_module,
               opts
             ) do
        {:cont, {:ok, [{agent.id, Map.put(result, :unsync_results, unsync_results)} | acc]}}
      else
        {:error, reason} ->
          {:halt, {:error, {:skill_sync_failed, %{agent_id: agent.id, reason: reason}}}}
      end
    end)
    |> case do
      {:ok, results} ->
        {:ok,
         %{
           strategy: :hot_runtime_patch,
           skill_id: skill_id,
           impacted_agent_ids: Enum.map(impacted_agents, & &1.id),
           results: Enum.reverse(results)
         }}

      error ->
        error
    end
  end

  defp patch_mcp_endpoint_runtime(endpoint, opts) do
    agent_module = Keyword.get(opts, :agent_module, Agent)

    impacted_agents =
      agent_module.list_agents_with_mcp_endpoint(endpoint.id)
      |> Enum.filter(&(&1.active == true))

    status = endpoint.status || "disabled"

    case patch_impacted_agents(impacted_agents, endpoint.id, status, opts) do
      {:ok, results} ->
        warnings =
          Enum.flat_map(results, fn
            {:ok, %{status: :warning} = warning} -> [warning]
            _ -> []
          end)

        {:ok,
         %{
           strategy: :hot_runtime_patch,
           endpoint_id: endpoint.id,
           endpoint_status: status,
           impacted_agent_ids: Enum.map(impacted_agents, & &1.id),
           warnings: warnings,
           results: results
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp unsync_removed_endpoints(sync_result, endpoint_ids, opts) do
    removals =
      for server <- synced_server_targets(sync_result),
          endpoint_id <- Enum.uniq(endpoint_ids),
          do: {server, endpoint_id}

    run_mcp_removals(removals, opts, fn _id -> true end)
  end

  defp synced_server_targets(%{server_ref: server_ref} = result) do
    servers = Map.get(result, :synced_servers, [])
    primary = Enum.find(servers, %{server_ref: server_ref}, &(&1.server_ref == server_ref))
    Enum.uniq_by([primary | servers], & &1.server_ref)
  end

  defp run_mcp_removals(removals, opts, still_removed?) do
    {results, failures} =
      Enum.reduce(removals, {[], []}, fn {server, id}, {results, failures} ->
        case unsync_endpoint_for_agent(server, id, opts, still_removed?) do
          {:ok, :session_gone} -> {results, failures}
          {:ok, :assignment_kept} -> {results, failures}
          {:ok, result} -> {[result | results], failures}
          {:error, reason} -> {results, [{server.server_ref, id, reason} | failures]}
        end
      end)

    case failures do
      [] -> {:ok, Enum.reverse(results)}
      [{_server_ref, _id, reason}] -> {:error, reason}
      _ -> {:error, {:mcp_unsync_failures, Enum.reverse(failures)}}
    end
  end

  defp retry_stale_mcp_assignments(%{active: false}, _opts),
    do: {:ok, %{strategy: :no_runtime_change}}

  defp retry_stale_mcp_assignments(agent, opts) do
    case ServerManager.live_servers(agent.id) do
      [] -> {:ok, %{strategy: :no_runtime_change}}
      servers -> reconcile_stale_mcp_assignments(agent, servers, opts)
    end
  end

  defp reconcile_stale_mcp_assignments(agent, servers, opts) do
    assignments = still_effective_mcp_endpoint_ids(agent, opts)

    with {:ok, entries} <- Runtime.proxy_entries() do
      removals = stale_mcp_targets(servers, entries, assignments)
      still_removed? = &still_removed?(agent.id, &1, opts)

      case run_mcp_removals(removals, opts, still_removed?) do
        {:ok, []} -> {:ok, %{strategy: :no_runtime_change}}
        {:ok, results} -> {:ok, %{strategy: :hot_runtime_patch, unsync_results: results}}
        {:error, _reason} = error -> error
      end
    end
  end

  defp stale_mcp_targets(servers, entries, assignments) do
    for server <- servers,
        identity = ProxyRegistry.agent_identity(server.server_ref),
        {{^identity, runtime_id}, [_ | _]} <- entries,
        {:ok, id} <- [Runtime.db_endpoint_id(runtime_id)],
        id not in assignments,
        do: {server, id}
  end

  defp still_removed?(agent_id, endpoint_id, opts) do
    case Agent.get_agent(agent_id) do
      %{active: true} = current ->
        endpoint_id not in still_effective_mcp_endpoint_ids(current, opts)

      _ ->
        false
    end
  end

  defp mcp_assignment_diff(nil, agent, opts),
    do: {still_effective_mcp_endpoint_ids(agent, opts), []}

  defp mcp_assignment_diff(previous, agent, opts) do
    previous_ids = still_effective_mcp_endpoint_ids(previous, opts)
    current_ids = still_effective_mcp_endpoint_ids(agent, opts)
    {current_ids -- previous_ids, previous_ids -- current_ids}
  end

  defp still_effective_mcp_endpoint_ids(agent, opts) do
    skills_module = Keyword.get(opts, :skills_module, Skills)
    skills_module.provisioned_mcp_endpoint_ids(agent, skills_module.enabled_for_agent(agent))
  end

  defp active_skill_endpoint_ids(%{active: true, enabled_mcp_endpoint_ids: ids}), do: ids || []
  defp active_skill_endpoint_ids(_skill), do: []

  # Unsyncs the endpoints a skill stopped providing from an impacted agent's live server,
  # but only those no longer in that agent's effective set (still-provided endpoints — via the
  # agent itself or another attached skill — are left in place).
  defp unsync_skill_removed_endpoints(_agent, _result, [], _skills_module, _opts), do: {:ok, []}

  defp unsync_skill_removed_endpoints(
         agent,
         %{server_ref: _} = sync_result,
         removed_ids,
         skills_module,
         opts
       ) do
    still_effective =
      skills_module.provisioned_mcp_endpoint_ids(agent, skills_module.enabled_for_agent(agent))

    unsync_removed_endpoints(sync_result, removed_ids -- still_effective, opts)
  end

  defp unsync_skill_removed_endpoints(_agent, _result, _removed_ids, _skills_module, _opts),
    do: {:ok, []}

  defp no_runtime_change?(previous, current) do
    fields = [
      :model,
      :credential_id,
      :enabled_tool_keys,
      :enabled_mcp_endpoint_ids,
      :enabled_skill_ids,
      :advanced_options,
      :temperature,
      :top_p,
      :active,
      :job,
      :strategy,
      :idle_time_seconds,
      :model_max_context_tokens,
      :generation_max_tokens,
      :reasoning_effort,
      :reasoning_budget_tokens
    ]

    Enum.all?(fields, fn field -> Map.get(previous, field) == Map.get(current, field) end)
  end

  defp patch_impacted_agent(agent, endpoint_id, status, opts) do
    server_manager = Keyword.get(opts, :server_manager_module, ServerManager)

    case server_manager.sync_runtime(agent) do
      {:ok, %{server_ref: _, runtime: runtime}} when status == "enabled" ->
        {:ok, endpoint_runtime_result(runtime, endpoint_id)}

      {:ok, %{server_ref: _} = sync_result} ->
        case unsync_removed_endpoints(sync_result, [endpoint_id], opts) do
          {:ok, [result | _]} -> {:ok, result}
          {:ok, []} -> {:ok, %{endpoint_id: endpoint_id, status: :skipped, reason: :session_gone}}
          {:error, _reason} = error -> error
        end

      {:ok,
       %{runtime: %{strategy: :stopped_pending_lazy_restart}, stopped_server_ids: stopped_ids}} ->
        {:ok,
         %{
           endpoint_id: endpoint_id,
           status: :skipped,
           reason: :server_stopped_pending_lazy_restart,
           stopped_server_ids: stopped_ids
         }}

      {:ok, %{runtime: %{strategy: :no_running_servers}}} ->
        {:ok,
         %{
           endpoint_id: endpoint_id,
           status: :skipped,
           reason: :no_running_servers
         }}

      {:error, _reason} = error ->
        error
    end
  end

  defp endpoint_runtime_result(runtime, endpoint_id) when is_map(runtime) do
    runtime
    |> map_get(:mcp, %{})
    |> map_get(:results, [])
    |> Enum.find(%{endpoint_id: endpoint_id, status: :ok}, fn result ->
      map_get(result, :endpoint_id, nil) == endpoint_id
    end)
  end

  defp patch_impacted_agents(agents, endpoint_id, status, opts) do
    Enum.reduce_while(agents, {:ok, []}, fn agent, {:ok, acc} ->
      case patch_impacted_agent(agent, endpoint_id, status, opts) do
        {:ok, result} -> {:cont, {:ok, [{:ok, result} | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, results} -> {:ok, Enum.reverse(results)}
      error -> error
    end
  end

  defp sync_added_endpoint(server_ref, endpoint_id, opts, mcp_module) do
    case mcp_module.get_mcp_endpoint(endpoint_id) do
      %{status: "enabled"} = endpoint ->
        sync_enabled_endpoint(server_ref, endpoint, opts)

      nil ->
        {:ok, %{endpoint_id: endpoint_id, status: :skipped, reason: :endpoint_not_found}}

      _endpoint ->
        {:ok, %{endpoint_id: endpoint_id, status: :skipped, reason: :endpoint_disabled}}
    end
  end

  defp sync_enabled_endpoint(server_ref, endpoint, opts),
    do: sync_endpoint_for_agent(server_ref, endpoint, opts)

  defp sync_endpoint_for_agent(server_ref, endpoint, opts) do
    with {:ok, runtime_endpoint_id} <- Runtime.runtime_endpoint_id(endpoint.id, opts),
         {:ok, endpoint_attrs} <- Runtime.build_endpoint_attrs(runtime_endpoint_id, endpoint) do
      with_endpoint_lock(runtime_endpoint_id, fn ->
        register_and_sync_tools(server_ref, endpoint.id, endpoint_attrs, opts)
      end)
    end
  end

  defp register_and_sync_tools(server_ref, endpoint_id, endpoint_attrs, opts) do
    signal_adapter = Keyword.get(opts, :signal_adapter_module, SignalAdapter)

    with :ok <- signal_adapter.register_endpoint(server_ref, endpoint_attrs, opts),
         {:ok, result} <- signal_adapter.sync_tools(server_ref, endpoint_attrs.endpoint_id, opts) do
      classify_sync_result(endpoint_id, result)
    end
  end

  defp unsync_endpoint_for_agent(server, endpoint_id, opts, still_removed?) do
    with {:ok, runtime_endpoint_id} <- Runtime.runtime_endpoint_id(endpoint_id, opts) do
      with_endpoint_lock(runtime_endpoint_id, fn ->
        remove_if_current(server, endpoint_id, runtime_endpoint_id, opts, still_removed?)
      end)
    end
  end

  defp remove_if_current(server, endpoint_id, runtime_id, opts, still_removed?) do
    with true <- still_removed?.(endpoint_id),
         nil <- TimeoutTransition.lookup(runtime_id) do
      unsync_registered_tools(server, endpoint_id, runtime_id, opts)
    else
      false -> {:ok, :assignment_kept}
      {:error, _reason} = error -> error
      _timeout -> {:error, :mcp_timeout_transition_in_progress}
    end
  end

  defp unsync_registered_tools(%{server_ref: ref} = server, endpoint_id, runtime_id, opts) do
    pid = Map.get(server, :server_pid)
    signal_adapter = Keyword.get(opts, :signal_adapter_module, SignalAdapter)

    case removal_target(ref, pid) do
      :gone ->
        cleanup_vanished_subscription(ref, runtime_id)

      :replaced ->
        {:ok, :session_gone}

      :live ->
        opts = Keyword.put(opts, :target_pid, pid)
        result = signal_adapter.unsync_tools(ref, runtime_id, opts)
        finish_unsync(result, server, endpoint_id, runtime_id, opts)
    end
  end

  defp removal_target(_ref, nil), do: :live

  defp removal_target(ref, pid) do
    case GenServer.whereis(ref) do
      ^pid -> if Process.alive?(pid), do: :live, else: :gone
      nil -> if Process.alive?(pid), do: :live, else: :gone
      _other -> :replaced
    end
  end

  defp finish_unsync({:ok, result}, server, endpoint_id, runtime_id, opts) do
    with {:ok, report} <- classify_unsync_result(endpoint_id, result) do
      case maybe_unregister_endpoint_globally(server.server_ref, runtime_id, opts) do
        :ok -> {:ok, report}
        {:error, _reason} = error -> finish_unsync(error, server, endpoint_id, runtime_id, opts)
      end
    end
  end

  defp finish_unsync({:error, reason}, server, _endpoint_id, runtime_id, _opts) do
    case removal_target(server.server_ref, Map.get(server, :server_pid)) do
      :gone -> cleanup_vanished_subscription(server.server_ref, runtime_id)
      :replaced -> {:ok, :session_gone}
      :live -> {:error, reason}
    end
  end

  defp cleanup_vanished_subscription(server_ref, runtime_id) do
    with :ok <- delete_proxy_subscription(server_ref, runtime_id),
         :ok <-
           unregister_if_unsubscribed(runtime_id, fn ->
             SignalAdapter.unregister_orphan_endpoint(runtime_id)
           end) do
      {:ok, :session_gone}
    end
  end

  defp delete_proxy_subscription(server_ref, runtime_id) do
    Runtime.mcp_call(:proxy_registry_unavailable, fn ->
      ProxyRegistry.delete(server_ref, runtime_id)
      ProxyRegistry.unsubscribe(server_ref, runtime_id)
    end)
  end

  defp maybe_unregister_endpoint_globally(server_ref, runtime_endpoint_id, opts) do
    signal_adapter = Keyword.get(opts, :signal_adapter_module, SignalAdapter)

    unregister_if_unsubscribed(runtime_endpoint_id, fn ->
      signal_adapter.unregister_endpoint(server_ref, runtime_endpoint_id, opts)
    end)
  end

  defp unregister_if_unsubscribed(runtime_endpoint_id, unregister) do
    Runtime.mcp_call(:proxy_registry_unavailable, fn ->
      case ProxyRegistry.subscribers_for(runtime_endpoint_id) do
        [] -> unregister.()
        _ -> :ok
      end
    end)
  end

  defp with_endpoint_lock(endpoint_id, sync) do
    # The client pool is shared across servers on this node, as is the last-subscriber check.
    case :global.trans({{__MODULE__, endpoint_id}, self()}, sync, [node()]) do
      :aborted -> {:error, :endpoint_sync_lock_aborted}
      result -> result
    end
  end

  defp classify_sync_result(endpoint_id, result) when is_map(result) do
    metrics_result = sync_metrics_from_result(result)

    case metrics_result do
      {:error, reason} ->
        {:error, {:mcp_sync_failed, %{endpoint_id: endpoint_id, reason: reason}}}

      {:ok,
       %{
         discovered_count: discovered_count,
         registered_count: registered_count,
         failed_count: failed_count
       } = metrics} ->
        cond do
          discovered_count == 0 ->
            {:ok,
             %{
               endpoint_id: endpoint_id,
               status: :warning,
               reason: :no_tools_discovered,
               discovered_count: discovered_count,
               registered_count: registered_count,
               failed_count: failed_count,
               result: result,
               metrics: metrics
             }}

          registered_count == 0 ->
            {:error,
             {:mcp_tools_not_registered,
              %{endpoint_id: endpoint_id, discovered_count: discovered_count, result: result}}}

          failed_count > 0 ->
            {:ok,
             %{
               endpoint_id: endpoint_id,
               status: :warning,
               reason: :partial_tool_sync,
               discovered_count: discovered_count,
               registered_count: registered_count,
               failed_count: failed_count,
               result: result,
               metrics: metrics
             }}

          true ->
            {:ok,
             %{
               endpoint_id: endpoint_id,
               status: :ok,
               discovered_count: discovered_count,
               registered_count: registered_count,
               failed_count: failed_count,
               result: result,
               metrics: metrics
             }}
        end
    end
  end

  defp classify_sync_result(endpoint_id, {:ok, result}) when is_map(result) do
    classify_sync_result(endpoint_id, result)
  end

  defp classify_sync_result(endpoint_id, {:error, reason}) do
    {:error, {:mcp_sync_failed, %{endpoint_id: endpoint_id, reason: reason}}}
  end

  defp classify_sync_result(endpoint_id, other) do
    {:error, {:invalid_mcp_sync_result, %{endpoint_id: endpoint_id, result: other}}}
  end

  defp classify_unsync_result(endpoint_id, %{status: :error} = result) do
    {:error, {:mcp_unsync_failed, %{endpoint_id: endpoint_id, result: result}}}
  end

  defp classify_unsync_result(endpoint_id, %{failed_count: count} = result)
       when is_integer(count) and count > 0 do
    {:error, {:mcp_unsync_failed, %{endpoint_id: endpoint_id, result: result}}}
  end

  defp classify_unsync_result(_endpoint_id, result) when is_map(result), do: {:ok, result}

  defp classify_unsync_result(endpoint_id, {:ok, result}) when is_map(result) do
    classify_unsync_result(endpoint_id, result)
  end

  defp classify_unsync_result(endpoint_id, {:error, reason}) do
    {:error, {:mcp_unsync_failed, %{endpoint_id: endpoint_id, reason: reason}}}
  end

  defp classify_unsync_result(endpoint_id, other) do
    {:error, {:invalid_mcp_unsync_result, %{endpoint_id: endpoint_id, result: other}}}
  end

  defp sync_metrics_from_result(%{results: results}) when is_list(results) do
    Enum.reduce_while(
      results,
      {:ok, %{discovered_count: 0, registered_count: 0, failed_count: 0}},
      fn entry, {:ok, acc} ->
        case sync_metrics_from_entry(entry) do
          {:ok, metrics} ->
            {:cont,
             {:ok,
              %{
                discovered_count: acc.discovered_count + metrics.discovered_count,
                registered_count: acc.registered_count + metrics.registered_count,
                failed_count: acc.failed_count + metrics.failed_count
              }}}

          {:error, reason} ->
            {:halt, {:error, reason}}
        end
      end
    )
  end

  defp sync_metrics_from_result(result) when is_map(result) do
    {:ok,
     %{
       discovered_count: map_get_int(result, :discovered_count),
       registered_count: map_get_int(result, :registered_count),
       failed_count: map_get_int(result, :failed_count)
     }}
  end

  defp sync_metrics_from_entry(%{status: :error, reason: reason}), do: {:error, reason}

  defp sync_metrics_from_entry(%{status: :ok, result: result}) when is_map(result) do
    {:ok,
     %{
       discovered_count: map_get_int(result, :discovered_count),
       registered_count: map_get_int(result, :registered_count),
       failed_count: map_get_int(result, :failed_count)
     }}
  end

  defp sync_metrics_from_entry(other), do: {:error, {:invalid_sync_entry, other}}

  defp map_get(map, key, default \\ nil) do
    Map.get(map, key, Map.get(map, to_string(key), default))
  end

  defp map_get_int(map, key) when is_map(map) do
    case map_get(map, key, 0) do
      value when is_integer(value) and value >= 0 -> value
      _ -> 0
    end
  end

  defp normalize_action(action) when is_atom(action), do: action

  defp normalize_action(action) when is_binary(action) do
    case action do
      "create" -> :create
      "update" -> :update
      "enable_predefined" -> :enable_predefined
      "delete" -> :delete
      _ -> :invalid
    end
  end

  defp normalize_action(_), do: :invalid

  defp list_tools(server_ref, opts) do
    list_tools_fn = Keyword.get(opts, :list_tools_fn, &Jido.AI.list_tools/1)

    case list_tools_fn.(server_ref) do
      {:ok, tools} when is_list(tools) -> {:ok, tools}
      tools when is_list(tools) -> {:ok, tools}
      {:error, reason} -> {:error, reason}
      other -> {:error, {:invalid_list_tools_response, other}}
    end
  end

  defp register_tool(server_ref, tool_module, opts) do
    register_tool_fn = Keyword.get(opts, :register_tool_fn, &Jido.AI.register_tool/2)
    register_tool_fn.(server_ref, tool_module)
  end

  defp unregister_tool(server_ref, tool_module, opts) do
    unregister_tool_fn = Keyword.get(opts, :unregister_tool_fn, &Jido.AI.unregister_tool/2)
    unregister_tool_fn.(server_ref, tool_name(tool_module))
  end

  defp tool_name(tool_module) when is_atom(tool_module), do: tool_module.name()

  defp managed_tool_modules do
    registry_tools = Enum.map(Registry.tools(), & &1.module)
    native_skill_tools = [Jido.AI.Actions.Skill.LoadSkill, Jido.AI.Actions.Skill.LoadResource]

    MapSet.new(registry_tools ++ native_skill_tools)
  end
end
