defmodule Zaq.Agent.RuntimeSyncTest do
  use Zaq.DataCase, async: false

  alias Jido.Agent.Strategy.State
  alias Jido.MCP.JidoAI.ProxyRegistry
  alias Zaq.Agent
  alias Zaq.Agent.ConfiguredAgent
  alias Zaq.Agent.Factory
  alias Zaq.Agent.MCP.Endpoint
  alias Zaq.Agent.MCP.Runtime
  alias Zaq.Agent.MCP.SignalAdapter
  alias Zaq.Agent.RuntimeSync
  alias Zaq.Agent.ServerManager
  alias Zaq.Agent.Skills

  defmodule RecordingServerManager do
    alias Zaq.Agent.ConfiguredAgent

    def sync_runtime(%ConfiguredAgent{} = agent) do
      send(self(), {:sync_runtime_called, agent})

      {:ok,
       %{
         runtime: %{strategy: :stopped_pending_lazy_restart},
         stopped_server_ids: ["configured_agent_#{agent.id}"]
       }}
    end

    def stop_server(%ConfiguredAgent{} = agent) do
      send(self(), {:stop_server_called, agent})
      :ok
    end
  end

  defmodule RoutedRuntimeSync do
    alias Zaq.Agent.RuntimeSync
    alias Zaq.Agent.RuntimeSyncTest.RecordingServerManager

    def configured_agent_updated(agent_id, attrs) do
      RuntimeSync.configured_agent_updated(agent_id, attrs,
        server_manager_module: RecordingServerManager
      )
    end
  end

  # Persists a real MCP endpoint row with an explicit id so `Skills.create_skill`
  # existence validation passes while the tests keep using the literal ids their
  # runtime-id assertions (`:mcp_<id>`) depend on. The sync path never fetches the
  # endpoint, so seeding it does not affect behavior.
  defp seed_endpoint!(id) do
    Zaq.Repo.insert!(%Endpoint{
      id: id,
      name: "Seeded MCP #{id}",
      type: "remote",
      status: "enabled",
      timeout_ms: 5000,
      url: "http://localhost:8000/mcp"
    })
  end

  defp dispatch_agent_update(agent_id, attrs) do
    Zaq.Event.new(%{id: agent_id, attrs: attrs}, :agent,
      opts: [action: :configured_agent_updated, runtime_sync_module: RoutedRuntimeSync]
    )
    |> Zaq.NodeRouter.dispatch()
    |> Map.fetch!(:response)
  end

  defp create_runtime_sync_agent!(attrs) do
    credential =
      Zaq.SystemConfigFixtures.ai_credential_fixture(%{provider: attrs.provider})

    {:ok, agent} =
      Agent.create_agent(%{
        name: "Runtime sync #{System.unique_integer([:positive])}",
        job: "Test runtime refresh",
        active: true,
        model: attrs.model,
        credential_id: credential.id,
        model_max_context_tokens: 16_000,
        enabled_tool_keys: [],
        enabled_mcp_endpoint_ids: [],
        enabled_skill_ids: [],
        generation_max_tokens: attrs.generation_max_tokens,
        reasoning_effort: attrs.reasoning_effort,
        reasoning_budget_tokens: attrs.reasoning_budget_tokens
      })

    agent
  end

  defp assert_runtime_field_refresh(agent, field, initial_value, updated_value) do
    assert Map.fetch!(agent, field) == initial_value

    assert {:ok, %{agent: updated_agent} = result} =
             dispatch_agent_update(agent.id, %{field => updated_value})

    assert updated_agent.id == agent.id
    assert Map.fetch!(updated_agent, field) == updated_value
    persisted_agent = Agent.get_agent!(agent.id)
    assert persisted_agent.id == agent.id
    assert Map.fetch!(persisted_agent, field) == updated_value

    assert_received {:sync_runtime_called, synced_agent}
    assert synced_agent.id == agent.id
    assert Map.fetch!(synced_agent, field) == updated_value
    refute_received {:sync_runtime_called, _}
    refute_received {:stop_server_called, _}

    server_id = "configured_agent_#{agent.id}"

    assert result.runtime == %{
             strategy: :stopped_pending_lazy_restart,
             stopped_server_ids: [server_id],
             added_mcp_endpoint_ids: [],
             removed_mcp_endpoint_ids: [],
             unsync_results: []
           }

    assert {:ok, %{agent: unchanged_agent, runtime: %{strategy: :no_runtime_change}}} =
             dispatch_agent_update(agent.id, %{field => updated_value})

    assert unchanged_agent.id == agent.id
    assert Map.fetch!(unchanged_agent, field) == updated_value
    unchanged_persisted_agent = Agent.get_agent!(agent.id)
    assert unchanged_persisted_agent.id == agent.id
    assert Map.fetch!(unchanged_persisted_agent, field) == updated_value
    refute_received {:sync_runtime_called, _}
    refute_received {:stop_server_called, _}
  end

  defmodule StubMCP do
    def get_mcp_endpoint(id) when is_integer(id) do
      %Endpoint{
        id: id,
        type: "local",
        status: "enabled",
        command: "echo",
        args: ["ok"],
        environments: %{},
        secret_environments: %{},
        timeout_ms: 5000
      }
    end

    def get_mcp_endpoint!(id), do: get_mcp_endpoint(id)

    def delete_mcp_endpoint(%Endpoint{} = endpoint) do
      send(self(), {:delete_mcp_endpoint_called, endpoint.id})
      {:ok, endpoint}
    end
  end

  defmodule StubSignalAdapter do
    def register_endpoint(_server_ref, _endpoint_attrs, _opts), do: :ok

    def sync_tools(_server_ref, _runtime_endpoint_id, opts) do
      result = Keyword.get(opts, :stub_sync_result)

      if result,
        do: result,
        else:
          {:ok,
           %{discovered_count: 0, registered_count: 0, failed_count: 0, failed: [], warnings: []}}
    end

    def unsync_tools(_server_ref, _runtime_endpoint_id, _opts) do
      {:ok, %{removed_count: 0, failed_count: 0, removed_tools: [], failed: []}}
    end

    def unregister_endpoint(_server_ref, runtime_endpoint_id, _opts) do
      send(self(), {:unregister_endpoint_called, runtime_endpoint_id})
      :ok
    end
  end

  defmodule StubServerManager do
    def sync_runtime(%ConfiguredAgent{id: id}) do
      {:ok, %{server_ref: {:server, id}, runtime: %{mcp: %{results: []}}}}
    end
  end

  defmodule StubAgentModule do
    def list_agents_with_mcp_endpoint(_endpoint_id) do
      [%ConfiguredAgent{id: 77, active: true}]
    end
  end

  defmodule StubAgentLifecycleModule do
    def create_agent(attrs), do: {:ok, struct(ConfiguredAgent, Map.merge(%{id: 501}, attrs))}

    def get_agent!(id), do: %ConfiguredAgent{id: id, active: true, enabled_mcp_endpoint_ids: []}

    def update_agent(existing, attrs), do: {:ok, struct(existing, attrs)}

    def delete_agent(%ConfiguredAgent{} = agent), do: {:ok, agent}

    def list_agents_with_mcp_endpoint(_endpoint_id), do: []
  end

  defmodule StubAgentNoRuntimeChangeModule do
    def create_agent(attrs), do: {:ok, struct(ConfiguredAgent, Map.merge(%{id: 601}, attrs))}

    def get_agent!(id) do
      %ConfiguredAgent{
        id: id,
        model: "gpt-4.1-mini",
        credential_id: 1,
        enabled_tool_keys: ["files.read_file"],
        enabled_mcp_endpoint_ids: [1],
        advanced_options: %{"temperature" => 0.1},
        active: true,
        job: "job",
        strategy: "react",
        idle_time_seconds: 1800,
        model_max_context_tokens: 5000
      }
    end

    def update_agent(existing, attrs), do: {:ok, struct(existing, attrs)}
    def delete_agent(agent), do: {:ok, agent}
    def list_agents_with_mcp_endpoint(_endpoint_id), do: []
  end

  defmodule StubServerManagerForPatch do
    def sync_runtime(_agent) do
      {:ok,
       %{
         server_ref: :server_ref,
         runtime: %{tools: %{added_tools: []}, mcp: %{results: [], warnings: []}}
       }}
    end

    def stop_server(id) do
      send(self(), {:stop_server_called, id})
      :ok
    end
  end

  defmodule StubServerManagerError do
    def sync_runtime(_agent), do: {:error, :sync_runtime_failed}
    def stop_server(_id), do: :ok
  end

  defmodule StubServerManagerStoppedPending do
    def sync_runtime(_agent) do
      {:ok,
       %{
         runtime: %{strategy: :stopped_pending_lazy_restart},
         synced_servers: [],
         stopped_server_ids: ["configured_agent_79"]
       }}
    end

    def stop_server(_id), do: :ok
  end

  defmodule StubServerManagerNoRunning do
    def sync_runtime(_agent) do
      {:ok,
       %{
         runtime: %{strategy: :no_running_servers},
         synced_servers: [],
         stopped_server_ids: []
       }}
    end

    def stop_server(_id), do: :ok
  end

  defmodule StubSignalAdapterUnsyncError do
    def register_endpoint(_server_ref, _endpoint_attrs, _opts), do: :ok

    def sync_tools(_server_ref, _runtime_endpoint_id, _opts),
      do: {:ok, %{discovered_count: 1, registered_count: 1, failed_count: 0}}

    def unsync_tools(_server_ref, _runtime_endpoint_id, _opts), do: {:error, :unsync_failed}
    def unregister_endpoint(_server_ref, _runtime_endpoint_id, _opts), do: :ok
  end

  defmodule StubSignalAdapterUnsyncStatusError do
    def register_endpoint(_server_ref, _endpoint_attrs, _opts), do: :ok

    def sync_tools(_server_ref, _runtime_endpoint_id, _opts),
      do: {:ok, %{discovered_count: 1, registered_count: 1, failed_count: 0}}

    def unsync_tools(_server_ref, _runtime_endpoint_id, _opts), do: {:ok, %{status: :error}}
    def unregister_endpoint(_server_ref, _runtime_endpoint_id, _opts), do: :ok
  end

  defmodule StubSignalAdapterUnsyncInvalid do
    def register_endpoint(_server_ref, _endpoint_attrs, _opts), do: :ok

    def sync_tools(_server_ref, _runtime_endpoint_id, _opts),
      do: {:ok, %{discovered_count: 1, registered_count: 1, failed_count: 0}}

    def unsync_tools(_server_ref, _runtime_endpoint_id, _opts), do: {:ok, :invalid_payload}
    def unregister_endpoint(_server_ref, _runtime_endpoint_id, _opts), do: :ok
  end

  defmodule StubAgentLifecycleErrorModule do
    def create_agent(_attrs), do: {:error, :create_failed}
    def get_agent!(id), do: %ConfiguredAgent{id: id, active: true, enabled_mcp_endpoint_ids: []}
    def update_agent(_existing, _attrs), do: {:error, :update_failed}
    def delete_agent(_agent), do: {:error, :delete_failed}
    def list_agents_with_mcp_endpoint(_endpoint_id), do: []
  end

  defmodule StubAgentLifecycleActiveModule do
    def create_agent(attrs),
      do: {:ok, struct(ConfiguredAgent, Map.merge(%{id: 701, active: true}, attrs))}

    def get_agent!(id) do
      %ConfiguredAgent{
        id: id,
        model: "gpt-4.1-mini",
        credential_id: 1,
        enabled_tool_keys: [],
        enabled_mcp_endpoint_ids: [1],
        advanced_options: %{},
        active: true,
        job: "job",
        strategy: "react"
      }
    end

    def update_agent(existing, attrs), do: {:ok, struct(existing, attrs)}
    def delete_agent(agent), do: {:ok, agent}
    def list_agents_with_mcp_endpoint(_endpoint_id), do: []
  end

  defmodule StubMCPCreateUpdate do
    alias Zaq.Agent.MCP.Endpoint

    def create_mcp_endpoint(attrs) do
      id = Map.get(attrs, :id, Map.get(attrs, "id", 900))
      {:ok, struct(Endpoint, Map.merge(%{id: id, status: "enabled", type: "remote"}, attrs))}
    end

    def get_mcp_endpoint!(id),
      do: %Endpoint{id: id, status: "enabled", type: "remote", url: "http://localhost:8000/mcp"}

    def update_mcp_endpoint(endpoint, attrs), do: {:ok, struct(endpoint, attrs)}

    def get_mcp_endpoint(_id), do: nil
  end

  defmodule StubMCPDeleteError do
    alias Ecto.Changeset
    alias Zaq.Agent.MCP.Endpoint

    def get_mcp_endpoint!(id),
      do: %Endpoint{id: id, status: "enabled", type: "remote", url: "http://localhost:8000/mcp"}

    def delete_mcp_endpoint(%Endpoint{} = endpoint) do
      changeset = endpoint |> Changeset.change() |> Changeset.add_error(:base, "cannot delete")
      {:error, changeset}
    end
  end

  defmodule StubAgentImpactedModule do
    def list_agents_with_mcp_endpoint(_endpoint_id) do
      [
        %ConfiguredAgent{id: 41, active: true},
        %ConfiguredAgent{id: 42, active: false}
      ]
    end
  end

  defmodule StubAgentImpactedTwoActiveModule do
    def list_agents_with_mcp_endpoint(_endpoint_id) do
      [
        %ConfiguredAgent{id: 51, active: true},
        %ConfiguredAgent{id: 52, active: true}
      ]
    end
  end

  defmodule StubServerManagerRuntimeWithResult do
    def sync_runtime(%ConfiguredAgent{id: id}) do
      {:ok,
       %{
         server_ref: {:server, id},
         runtime: %{mcp: %{results: [%{endpoint_id: 55, status: :ok}]}, tools: %{added_tools: []}}
       }}
    end
  end

  defmodule StubServerManagerRuntimeNoResult do
    def sync_runtime(%ConfiguredAgent{id: id}) do
      {:ok,
       %{
         server_ref: {:server, id},
         runtime: %{mcp: %{results: []}, tools: %{added_tools: []}}
       }}
    end
  end

  defmodule StubServerManagerRuntimeWarningResult do
    def sync_runtime(%ConfiguredAgent{id: id}) do
      warning = %{
        endpoint_id: 55,
        status: :warning,
        reason: :partial_tool_sync,
        discovered_count: 2,
        registered_count: 1,
        failed_count: 1
      }

      {:ok,
       %{
         server_ref: {:server, id},
         runtime: %{mcp: %{results: [warning]}, tools: %{added_tools: []}}
       }}
    end
  end

  defmodule StubServerManagerRuntimeErrorForOne do
    def sync_runtime(%ConfiguredAgent{id: 51}) do
      {:ok,
       %{server_ref: {:server, 51}, runtime: %{mcp: %{results: []}, tools: %{added_tools: []}}}}
    end

    def sync_runtime(%ConfiguredAgent{id: 52}) do
      {:error, :agent_runtime_sync_failed}
    end
  end

  defmodule StubMCPCreateUpdateDeleteString do
    alias Zaq.Agent.MCP.Endpoint

    def create_mcp_endpoint(attrs),
      do: {:ok, struct(Endpoint, Map.merge(%{id: 901, status: "enabled", type: "remote"}, attrs))}

    def get_mcp_endpoint!(id),
      do: %Endpoint{id: id, status: "enabled", type: "remote", url: "http://localhost:8000/mcp"}

    def update_mcp_endpoint(endpoint, attrs), do: {:ok, struct(endpoint, attrs)}
    def delete_mcp_endpoint(%Endpoint{} = endpoint), do: {:ok, endpoint}
    def get_mcp_endpoint(_id), do: nil
  end

  defmodule RuntimeCustomTool do
    use Jido.Action,
      name: "runtime_custom_tool",
      description: "Custom runtime tool",
      schema: Zoi.object(%{})

    @impl true
    def run(_params, _context), do: {:ok, %{ok: true}}
  end

  test "sync_agent_configured_tools registers missing configured tools" do
    agent = %ConfiguredAgent{enabled_tool_keys: ["basic.sleep"], enabled_mcp_endpoint_ids: []}

    list_tools_fn = fn :server_ref -> {:ok, []} end

    register_tool_fn = fn :server_ref, module ->
      send(self(), {:register_tool_called, module})
      {:ok, :agent}
    end

    unregister_tool_fn = fn :server_ref, name ->
      send(self(), {:unregister_tool_called, name})
      {:ok, :agent}
    end

    assert {:ok, result} =
             RuntimeSync.sync_agent_configured_tools(agent, :server_ref,
               list_tools_fn: list_tools_fn,
               register_tool_fn: register_tool_fn,
               unregister_tool_fn: unregister_tool_fn
             )

    assert "sleep_action" in result.added_tools
    assert result.removed_tools == []
    assert_receive {:register_tool_called, Jido.Tools.Basic.Sleep}
    refute_receive {:unregister_tool_called, _}
  end

  test "sync_agent_configured_tools installs load_skill when the first skill is attached" do
    {:ok, skill} =
      Skills.create_skill(%{
        name: "sync-skill",
        description: "A skill that triggers load_skill provisioning.",
        body: "Do the thing."
      })

    # A warm server that has no tools yet; attaching a skill must install native skill tools
    # without a restart (the fingerprint does not cover skills).
    agent = %ConfiguredAgent{enabled_tool_keys: [], enabled_skill_ids: [skill.id]}

    list_tools_fn = fn :server_ref -> {:ok, []} end

    register_tool_fn = fn :server_ref, module ->
      send(self(), {:register_tool_called, module})
      {:ok, :agent}
    end

    unregister_tool_fn = fn :server_ref, _name -> {:ok, :agent} end

    assert {:ok, result} =
             RuntimeSync.sync_agent_configured_tools(agent, :server_ref,
               list_tools_fn: list_tools_fn,
               register_tool_fn: register_tool_fn,
               unregister_tool_fn: unregister_tool_fn
             )

    assert "load_skill" in result.added_tools
    assert "load_skill_resource" in result.added_tools
    assert_receive {:register_tool_called, Jido.AI.Actions.Skill.LoadSkill}
    assert_receive {:register_tool_called, Jido.AI.Actions.Skill.LoadResource}
  end

  test "sync_agent_configured_tools removes native skill tools when the last skill is detached" do
    # Server still has native skill tools from when a skill was attached; the agent now has none,
    # so they must be torn down — proving they are managed runtime tools.
    agent = %ConfiguredAgent{enabled_tool_keys: [], enabled_skill_ids: []}

    list_tools_fn = fn :server_ref ->
      {:ok, [Jido.AI.Actions.Skill.LoadSkill, Jido.AI.Actions.Skill.LoadResource]}
    end

    register_tool_fn = fn :server_ref, _module -> {:ok, :agent} end

    unregister_tool_fn = fn :server_ref, name ->
      send(self(), {:unregister_tool_called, name})
      {:ok, :agent}
    end

    assert {:ok, result} =
             RuntimeSync.sync_agent_configured_tools(agent, :server_ref,
               list_tools_fn: list_tools_fn,
               register_tool_fn: register_tool_fn,
               unregister_tool_fn: unregister_tool_fn
             )

    assert "load_skill" in result.removed_tools
    assert "load_skill_resource" in result.removed_tools
    assert_receive {:unregister_tool_called, "load_skill"}
    assert_receive {:unregister_tool_called, "load_skill_resource"}
  end

  test "sync_agent_configured_tools ignores invalid skills without filesystem discovery" do
    {:ok, skill} =
      Skills.create_skill(%{name: "invalid-legacy", description: "Legacy skill.", body: "Body."})

    Repo.query!("UPDATE agent_skills SET name = 'Bad Name' WHERE id = $1", [skill.id])
    agent = %ConfiguredAgent{enabled_tool_keys: [], enabled_skill_ids: [skill.id]}

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:ok, %{added_tools: [], removed_tools: []}} =
               RuntimeSync.sync_agent_configured_tools(agent, :server_ref,
                 list_tools_fn: fn :server_ref -> {:ok, []} end
               )
    end)
  end

  test "sync_agent_configured_tools removes stale managed tools and keeps non-managed tools" do
    agent = %ConfiguredAgent{enabled_tool_keys: [], enabled_mcp_endpoint_ids: []}

    list_tools_fn = fn :server_ref -> {:ok, [Jido.Tools.Basic.Sleep, RuntimeCustomTool]} end

    register_tool_fn = fn :server_ref, module ->
      send(self(), {:register_tool_called, module})
      {:ok, :agent}
    end

    unregister_tool_fn = fn :server_ref, name ->
      send(self(), {:unregister_tool_called, name})
      {:ok, :agent}
    end

    assert {:ok, result} =
             RuntimeSync.sync_agent_configured_tools(agent, :server_ref,
               list_tools_fn: list_tools_fn,
               register_tool_fn: register_tool_fn,
               unregister_tool_fn: unregister_tool_fn
             )

    assert result.added_tools == []
    assert "sleep_action" in result.removed_tools
    assert_receive {:unregister_tool_called, "sleep_action"}
    refute_receive {:unregister_tool_called, "runtime_custom_tool"}
    refute_receive {:register_tool_called, _}
  end

  test "sync_agent_configured_tools returns error for unknown configured tool keys" do
    agent = %ConfiguredAgent{enabled_tool_keys: ["files.missing"], enabled_mcp_endpoint_ids: []}

    assert {:error, {:unknown_tools, ["files.missing"]}} =
             RuntimeSync.sync_agent_configured_tools(agent, :server_ref)
  end

  test "sync_agent_mcp_assignments returns warning when endpoint exposes zero tools" do
    agent = %ConfiguredAgent{id: 7, enabled_tool_keys: [], enabled_mcp_endpoint_ids: [1]}

    assert {:ok, result} =
             RuntimeSync.sync_agent_mcp_assignments(agent, :server_ref,
               mcp_module: StubMCP,
               endpoint_count_fn: fn -> 0 end,
               signal_adapter_module: StubSignalAdapter,
               stub_sync_result:
                 {:ok,
                  %{
                    discovered_count: 0,
                    registered_count: 0,
                    failed_count: 0,
                    failed: [],
                    warnings: []
                  }}
             )

    assert result.synced_endpoint_ids == [1]
    assert [%{status: :warning, reason: :no_tools_discovered}] = result.warnings
  end

  test "sync_agent_mcp_assignments errors when tools are discovered but none register" do
    agent = %ConfiguredAgent{id: 8, enabled_tool_keys: [], enabled_mcp_endpoint_ids: [1]}

    assert {:error, {:mcp_sync_failed, details}} =
             RuntimeSync.sync_agent_mcp_assignments(agent, :server_ref,
               mcp_module: StubMCP,
               endpoint_count_fn: fn -> 0 end,
               signal_adapter_module: StubSignalAdapter,
               stub_sync_result:
                 {:ok,
                  %{
                    discovered_count: 3,
                    registered_count: 0,
                    failed_count: 3,
                    failed: ["a"],
                    warnings: []
                  }}
             )

    assert details.endpoint_id == 1

    assert match?(
             {:mcp_tools_not_registered, %{endpoint_id: 1, discovered_count: 3, result: _}},
             details.reason
           )
  end

  test "mcp_endpoint_updated deletes endpoint and unsyncs impacted active agents" do
    assert {:ok, %{endpoint: endpoint, runtime: runtime}} =
             RuntimeSync.mcp_endpoint_updated(%{action: :delete, id: 12},
               mcp_module: StubMCP,
               agent_module: StubAgentModule,
               server_manager_module: StubServerManager,
               signal_adapter_module: StubSignalAdapter,
               endpoint_count_fn: fn -> 0 end,
               atom_count_fn: fn -> 100 end
             )

    assert endpoint.id == 12
    assert runtime.endpoint_id == 12
    assert runtime.endpoint_status == "disabled"
    assert runtime.impacted_agent_ids == [77]
    assert_received {:delete_mcp_endpoint_called, 12}
  end

  test "sync_agent_runtime returns tools and mcp payloads" do
    agent = %ConfiguredAgent{id: 15, enabled_tool_keys: [], enabled_mcp_endpoint_ids: []}

    assert {:ok, %{tools: tools, mcp: mcp}} =
             RuntimeSync.sync_agent_runtime(agent, :server_ref,
               list_tools_fn: fn _ -> {:ok, []} end
             )

    assert is_map(tools)
    assert is_map(mcp)
  end

  test "sync_agent_runtime returns error when list_tools returns invalid payload" do
    agent = %ConfiguredAgent{id: 16, enabled_tool_keys: [], enabled_mcp_endpoint_ids: []}

    assert {:error, {:invalid_list_tools_response, :bad}} =
             RuntimeSync.sync_agent_runtime(agent, :server_ref, list_tools_fn: fn _ -> :bad end)
  end

  test "sync_agent_mcp_assignments skips missing and disabled endpoints" do
    defmodule SkipMCP do
      alias Zaq.Agent.MCP.Endpoint

      def get_mcp_endpoint(1), do: nil
      def get_mcp_endpoint(2), do: %Endpoint{id: 2, status: "disabled", type: "local"}
    end

    agent = %ConfiguredAgent{id: 17, enabled_tool_keys: [], enabled_mcp_endpoint_ids: [1, 2]}

    assert {:ok, result} =
             RuntimeSync.sync_agent_mcp_assignments(agent, :server_ref,
               mcp_module: SkipMCP,
               signal_adapter_module: StubSignalAdapter
             )

    assert result.synced_endpoint_ids == []
    assert result.skipped_endpoint_ids == [1, 2]
  end

  test "sync_agent_mcp_assignments supports aggregated metrics from nested results" do
    defmodule MCPForNestedMetrics do
      alias Zaq.Agent.MCP.Endpoint

      def get_mcp_endpoint(1),
        do: %Endpoint{
          id: 1,
          type: "local",
          status: "enabled",
          command: "echo",
          args: ["ok"],
          environments: %{},
          secret_environments: %{},
          timeout_ms: 5000
        }
    end

    defmodule SignalAdapterNestedMetrics do
      def register_endpoint(_server_ref, _endpoint_attrs, _opts), do: :ok

      def sync_tools(_server_ref, _runtime_endpoint_id, _opts) do
        {:ok,
         %{
           results: [
             %{status: :ok, result: %{discovered_count: 1, registered_count: 1, failed_count: 0}},
             %{status: :ok, result: %{discovered_count: 2, registered_count: 1, failed_count: 1}}
           ]
         }}
      end

      def unsync_tools(_server_ref, _runtime_endpoint_id, _opts), do: {:ok, %{removed_count: 0}}
      def unregister_endpoint(_server_ref, _runtime_endpoint_id, _opts), do: :ok
    end

    agent = %ConfiguredAgent{id: 20, enabled_tool_keys: [], enabled_mcp_endpoint_ids: [1]}

    assert {:ok, result} =
             RuntimeSync.sync_agent_mcp_assignments(agent, :server_ref,
               mcp_module: MCPForNestedMetrics,
               signal_adapter_module: SignalAdapterNestedMetrics
             )

    assert [%{status: :warning, reason: :partial_tool_sync}] = result.warnings
  end

  test "sync_agent_mcp_assignments errors for invalid nested result entry" do
    defmodule MCPForInvalidNested do
      alias Zaq.Agent.MCP.Endpoint

      def get_mcp_endpoint(1),
        do: %Endpoint{
          id: 1,
          type: "local",
          status: "enabled",
          command: "echo",
          args: ["ok"],
          environments: %{},
          secret_environments: %{},
          timeout_ms: 5000
        }
    end

    defmodule SignalAdapterInvalidNested do
      def register_endpoint(_server_ref, _endpoint_attrs, _opts), do: :ok
      def unsync_tools(_server_ref, _runtime_endpoint_id, _opts), do: {:ok, %{removed_count: 0}}
      def unregister_endpoint(_server_ref, _runtime_endpoint_id, _opts), do: :ok

      def sync_tools(_server_ref, _runtime_endpoint_id, _opts) do
        {:ok, %{results: [%{status: :error, reason: :tool_failure}]}}
      end
    end

    agent = %ConfiguredAgent{id: 21, enabled_tool_keys: [], enabled_mcp_endpoint_ids: [1]}

    assert {:error, {:mcp_sync_failed, details}} =
             RuntimeSync.sync_agent_mcp_assignments(agent, :server_ref,
               mcp_module: MCPForInvalidNested,
               signal_adapter_module: SignalAdapterInvalidNested
             )

    assert details.endpoint_id == 1
    assert match?({:mcp_sync_failed, _}, details.reason)
  end

  test "sync_agent_mcp_assignments errors for invalid sync payload type" do
    defmodule MCPForInvalidSyncPayload do
      alias Zaq.Agent.MCP.Endpoint

      def get_mcp_endpoint(1),
        do: %Endpoint{
          id: 1,
          type: "local",
          status: "enabled",
          command: "echo",
          args: ["ok"],
          environments: %{},
          secret_environments: %{},
          timeout_ms: 5000
        }
    end

    defmodule SignalAdapterInvalidSyncPayload do
      def register_endpoint(_server_ref, _endpoint_attrs, _opts), do: :ok
      def unsync_tools(_server_ref, _runtime_endpoint_id, _opts), do: {:ok, %{removed_count: 0}}
      def unregister_endpoint(_server_ref, _runtime_endpoint_id, _opts), do: :ok
      def sync_tools(_server_ref, _runtime_endpoint_id, _opts), do: {:ok, :not_a_map}
    end

    agent = %ConfiguredAgent{id: 22, enabled_tool_keys: [], enabled_mcp_endpoint_ids: [1]}

    assert {:error, {:mcp_sync_failed, details}} =
             RuntimeSync.sync_agent_mcp_assignments(agent, :server_ref,
               mcp_module: MCPForInvalidSyncPayload,
               signal_adapter_module: SignalAdapterInvalidSyncPayload
             )

    assert details.endpoint_id == 1
    assert match?({:invalid_mcp_sync_result, _}, details.reason)
  end

  test "sync_agent_mcp_assignments handles direct signal adapter error" do
    defmodule MCPForDirectSyncError do
      alias Zaq.Agent.MCP.Endpoint

      def get_mcp_endpoint(1),
        do: %Endpoint{
          id: 1,
          type: "local",
          status: "enabled",
          command: "echo",
          args: ["ok"],
          environments: %{},
          secret_environments: %{},
          timeout_ms: 5000
        }
    end

    defmodule SignalAdapterDirectSyncError do
      def register_endpoint(_server_ref, _endpoint_attrs, _opts), do: :ok
      def unsync_tools(_server_ref, _runtime_endpoint_id, _opts), do: {:ok, %{removed_count: 0}}
      def unregister_endpoint(_server_ref, _runtime_endpoint_id, _opts), do: :ok
      def sync_tools(_server_ref, _runtime_endpoint_id, _opts), do: {:error, :transport_down}
    end

    agent = %ConfiguredAgent{id: 23, enabled_tool_keys: [], enabled_mcp_endpoint_ids: [1]}

    assert {:error, {:mcp_sync_failed, details}} =
             RuntimeSync.sync_agent_mcp_assignments(agent, :server_ref,
               mcp_module: MCPForDirectSyncError,
               signal_adapter_module: SignalAdapterDirectSyncError
             )

    assert details.endpoint_id == 1
    assert details.reason == :transport_down
  end

  test "configured agent generation token limit changes refresh runtime only once" do
    agent =
      create_runtime_sync_agent!(%{
        provider: "openai",
        model: "gpt-4.1-mini",
        generation_max_tokens: 4_096,
        reasoning_effort: nil,
        reasoning_budget_tokens: nil
      })

    assert_runtime_field_refresh(agent, :generation_max_tokens, 4_096, 5_120)
  end

  test "configured agent reasoning effort changes refresh runtime only once" do
    agent =
      create_runtime_sync_agent!(%{
        provider: "openai",
        model: "gpt-6.2-sol",
        generation_max_tokens: 4_096,
        reasoning_effort: "low",
        reasoning_budget_tokens: nil
      })

    assert_runtime_field_refresh(agent, :reasoning_effort, "low", "medium")
  end

  test "configured agent reasoning budget changes refresh runtime only once" do
    agent =
      create_runtime_sync_agent!(%{
        provider: "google",
        model: "gemini-2.5-flash-native-audio-latest",
        generation_max_tokens: 4_096,
        reasoning_effort: nil,
        reasoning_budget_tokens: 1_024
      })

    assert_runtime_field_refresh(agent, :reasoning_budget_tokens, 1_024, 2_048)
  end

  test "configured_agent lifecycle delegates and propagates failures" do
    assert {:ok, %{agent: %ConfiguredAgent{id: 501}}} =
             RuntimeSync.configured_agent_created(%{name: "A"},
               agent_module: StubAgentLifecycleModule,
               server_manager_module: StubServerManager
             )

    assert {:error, :create_failed} =
             RuntimeSync.configured_agent_created(%{name: "A"},
               agent_module: StubAgentLifecycleErrorModule
             )

    assert {:error, :update_failed} =
             RuntimeSync.configured_agent_updated(9, %{name: "B"},
               agent_module: StubAgentLifecycleErrorModule
             )

    assert {:error, :delete_failed} =
             RuntimeSync.configured_agent_deleted(9,
               agent_module: StubAgentLifecycleErrorModule
             )
  end

  test "mcp_endpoint_updated rejects invalid requests" do
    assert {:error, {:invalid_request, %{action: :unknown}}} =
             RuntimeSync.mcp_endpoint_updated(%{action: :unknown}, mcp_module: StubMCP)
  end

  test "mcp_endpoint_updated supports string action for enable_predefined" do
    defmodule EnableMCP do
      alias Zaq.Agent.MCP.Endpoint

      def enable_predefined("github_mcp") do
        {:ok,
         %Endpoint{id: 31, status: "enabled", type: "remote", url: "http://localhost:8123/mcp"}}
      end

      def get_mcp_endpoint(_), do: nil
    end

    assert {:ok, %{endpoint: endpoint, runtime: runtime}} =
             RuntimeSync.mcp_endpoint_updated(
               %{"action" => "enable_predefined", "predefined_id" => "github_mcp"},
               mcp_module: EnableMCP,
               agent_module: StubAgentLifecycleModule
             )

    assert endpoint.id == 31
    assert runtime.endpoint_status == "enabled"
  end

  test "configured_agent_updated returns no_runtime_change when tracked fields are unchanged" do
    assert {:ok, %{runtime: %{strategy: :no_runtime_change}}} =
             RuntimeSync.configured_agent_updated(
               77,
               %{
                 model: "gpt-4.1-mini",
                 credential_id: 1,
                 enabled_tool_keys: ["files.read_file"],
                 enabled_mcp_endpoint_ids: [1],
                 advanced_options: %{"temperature" => 0.1},
                 active: true,
                 job: "job",
                 strategy: "react",
                 idle_time_seconds: 1800,
                 model_max_context_tokens: 5000
               },
               agent_module: StubAgentNoRuntimeChangeModule,
               server_manager_module: StubServerManagerForPatch
             )
  end

  test "configured_agent_updated treats idle_time_seconds change as runtime change" do
    assert {:ok, %{runtime: %{strategy: :hot_runtime_patch}}} =
             RuntimeSync.configured_agent_updated(
               79,
               %{idle_time_seconds: 900},
               agent_module: StubAgentNoRuntimeChangeModule,
               server_manager_module: StubServerManagerForPatch,
               signal_adapter_module: StubSignalAdapter
             )
  end

  test "configured_agent_updated treats max_iterations change as no runtime change" do
    assert {:ok, %{runtime: %{strategy: :no_runtime_change}}} =
             RuntimeSync.configured_agent_updated(
               79,
               %{max_iterations: 2},
               agent_module: StubAgentNoRuntimeChangeModule,
               server_manager_module: StubServerManagerForPatch,
               signal_adapter_module: StubSignalAdapter
             )
  end

  test "configured_agent_updated treats model_max_context_tokens change as runtime change" do
    assert {:ok, %{runtime: %{strategy: :hot_runtime_patch}}} =
             RuntimeSync.configured_agent_updated(
               79,
               %{model_max_context_tokens: 3000},
               agent_module: StubAgentNoRuntimeChangeModule,
               server_manager_module: StubServerManagerForPatch,
               signal_adapter_module: StubSignalAdapter
             )
  end

  test "configured_agent_updated drains and stops when updated agent is inactive" do
    assert {:ok, %{runtime: %{strategy: :drain_and_stop}}} =
             RuntimeSync.configured_agent_updated(78, %{active: false},
               agent_module: StubAgentNoRuntimeChangeModule,
               server_manager_module: StubServerManagerForPatch
             )

    assert_received {:stop_server_called, %ConfiguredAgent{id: 78}}
  end

  test "configured_agent_updated returns hot_runtime_patch and unsync results" do
    assert {:ok, %{runtime: runtime}} =
             RuntimeSync.configured_agent_updated(
               79,
               %{
                 enabled_mcp_endpoint_ids: [],
                 advanced_options: %{"temperature" => 0.2}
               },
               agent_module: StubAgentNoRuntimeChangeModule,
               server_manager_module: StubServerManagerForPatch,
               signal_adapter_module: StubSignalAdapter
             )

    assert runtime.strategy == :hot_runtime_patch
    assert runtime.removed_mcp_endpoint_ids == [1]
    assert is_list(runtime.unsync_results)
  end

  test "configured_agent_updated propagates sync_runtime errors" do
    assert {:error, :sync_runtime_failed} =
             RuntimeSync.configured_agent_updated(80, %{model: "changed"},
               agent_module: StubAgentNoRuntimeChangeModule,
               server_manager_module: StubServerManagerError
             )
  end

  test "configured_agent_updated returns stopped_pending_lazy_restart when sync stops stale servers" do
    assert {:ok, %{runtime: runtime}} =
             RuntimeSync.configured_agent_updated(
               79,
               %{model: "gpt-4.1"},
               agent_module: StubAgentNoRuntimeChangeModule,
               server_manager_module: StubServerManagerStoppedPending
             )

    assert runtime.strategy == :stopped_pending_lazy_restart
    assert runtime.stopped_server_ids == ["configured_agent_79"]
    assert runtime.unsync_results == []
  end

  test "configured_agent_updated returns no_running_servers when no server is warm" do
    assert {:ok, %{runtime: runtime}} =
             RuntimeSync.configured_agent_updated(
               79,
               %{model: "gpt-4.1"},
               agent_module: StubAgentNoRuntimeChangeModule,
               server_manager_module: StubServerManagerNoRunning
             )

    assert runtime.strategy == :no_running_servers
    assert runtime.removed_mcp_endpoint_ids == []
    assert runtime.unsync_results == []
  end

  test "configured_agent_updated propagates unsync failures" do
    assert {:error, :unsync_failed} =
             RuntimeSync.configured_agent_updated(
               81,
               %{
                 enabled_mcp_endpoint_ids: [],
                 advanced_options: %{"temperature" => 0.2}
               },
               agent_module: StubAgentNoRuntimeChangeModule,
               server_manager_module: StubServerManagerForPatch,
               signal_adapter_module: StubSignalAdapterUnsyncError
             )
  end

  test "configured_agent_updated maps unsync status error payload to mcp_unsync_failed" do
    assert {:error, {:mcp_unsync_failed, %{endpoint_id: 1}}} =
             RuntimeSync.configured_agent_updated(
               82,
               %{
                 enabled_mcp_endpoint_ids: [],
                 advanced_options: %{"temperature" => 0.2}
               },
               agent_module: StubAgentNoRuntimeChangeModule,
               server_manager_module: StubServerManagerForPatch,
               signal_adapter_module: StubSignalAdapterUnsyncStatusError
             )
  end

  test "configured_agent_updated maps invalid unsync payload to invalid_mcp_unsync_result" do
    assert {:error, {:invalid_mcp_unsync_result, %{endpoint_id: 1}}} =
             RuntimeSync.configured_agent_updated(
               83,
               %{
                 enabled_mcp_endpoint_ids: [],
                 advanced_options: %{"temperature" => 0.2}
               },
               agent_module: StubAgentNoRuntimeChangeModule,
               server_manager_module: StubServerManagerForPatch,
               signal_adapter_module: StubSignalAdapterUnsyncInvalid
             )
  end

  test "configured_agent_deleted returns drain_and_stop strategy on success" do
    assert {:ok, %{agent: %ConfiguredAgent{id: 99}, runtime: %{strategy: :drain_and_stop}}} =
             RuntimeSync.configured_agent_deleted(99,
               agent_module: StubAgentLifecycleModule
             )
  end

  test "sync_agent_configured_tools propagates list_tools error" do
    agent = %ConfiguredAgent{id: 18, enabled_tool_keys: [], enabled_mcp_endpoint_ids: []}

    assert {:error, :list_failed} =
             RuntimeSync.sync_agent_configured_tools(agent, :server_ref,
               list_tools_fn: fn _ -> {:error, :list_failed} end
             )
  end

  test "sync_agent_configured_tools accepts bare list return from list_tools" do
    agent = %ConfiguredAgent{id: 19, enabled_tool_keys: [], enabled_mcp_endpoint_ids: []}

    assert {:ok, result} =
             RuntimeSync.sync_agent_configured_tools(agent, :server_ref,
               list_tools_fn: fn _ -> [] end
             )

    assert result.added_tools == []
    assert result.removed_tools == []
  end

  test "sync_agent_configured_tools errors when list_tools returns {:ok, non_list}" do
    agent = %ConfiguredAgent{id: 26, enabled_tool_keys: [], enabled_mcp_endpoint_ids: []}

    assert {:error, {:invalid_list_tools_response, {:ok, :not_a_list}}} =
             RuntimeSync.sync_agent_configured_tools(agent, :server_ref,
               list_tools_fn: fn _ -> {:ok, :not_a_list} end
             )
  end

  test "sync_agent_runtime propagates mcp sync failure after tools sync" do
    defmodule MCPForRuntimeFailure do
      alias Zaq.Agent.MCP.Endpoint

      def get_mcp_endpoint(1),
        do: %Endpoint{
          id: 1,
          type: "local",
          status: "enabled",
          command: "echo",
          args: ["ok"],
          environments: %{},
          secret_environments: %{},
          timeout_ms: 5000
        }
    end

    defmodule SignalAdapterRuntimeFailure do
      def register_endpoint(_server_ref, _endpoint_attrs, _opts), do: :ok
      def sync_tools(_server_ref, _runtime_endpoint_id, _opts), do: {:error, :transport_down}
      def unsync_tools(_server_ref, _runtime_endpoint_id, _opts), do: {:ok, %{removed_count: 0}}
      def unregister_endpoint(_server_ref, _runtime_endpoint_id, _opts), do: :ok
    end

    agent = %ConfiguredAgent{id: 24, enabled_tool_keys: [], enabled_mcp_endpoint_ids: [1]}

    assert {:error, {:mcp_sync_failed, %{endpoint_id: 1}}} =
             RuntimeSync.sync_agent_runtime(agent, :server_ref,
               list_tools_fn: fn _ -> {:ok, []} end,
               mcp_module: MCPForRuntimeFailure,
               signal_adapter_module: SignalAdapterRuntimeFailure
             )
  end

  test "sync_agent_runtime treats non-integer sync metrics as zeros" do
    defmodule MCPForStringMetrics do
      alias Zaq.Agent.MCP.Endpoint

      def get_mcp_endpoint(1),
        do: %Endpoint{
          id: 1,
          type: "local",
          status: "enabled",
          command: "echo",
          args: ["ok"],
          environments: %{},
          secret_environments: %{},
          timeout_ms: 5000
        }
    end

    defmodule SignalAdapterStringMetrics do
      def register_endpoint(_server_ref, _endpoint_attrs, _opts), do: :ok
      def unsync_tools(_server_ref, _runtime_endpoint_id, _opts), do: {:ok, %{removed_count: 0}}
      def unregister_endpoint(_server_ref, _runtime_endpoint_id, _opts), do: :ok

      def sync_tools(_server_ref, _runtime_endpoint_id, _opts) do
        {:ok, %{discovered_count: "x", registered_count: nil, failed_count: -1}}
      end
    end

    agent = %ConfiguredAgent{id: 25, enabled_tool_keys: [], enabled_mcp_endpoint_ids: [1]}

    assert {:ok, result} =
             RuntimeSync.sync_agent_runtime(agent, :server_ref,
               list_tools_fn: fn _ -> {:ok, []} end,
               mcp_module: MCPForStringMetrics,
               signal_adapter_module: SignalAdapterStringMetrics
             )

    assert [
             %{
               status: :warning,
               endpoint_id: 1,
               metrics: %{discovered_count: 0, registered_count: 0, failed_count: 0}
             }
           ] =
             result.mcp.warnings
  end

  test "sync_agent_mcp_assignments unwraps nested ok sync payloads" do
    defmodule MCPForNestedOkPayload do
      alias Zaq.Agent.MCP.Endpoint

      def get_mcp_endpoint(1),
        do: %Endpoint{
          id: 1,
          type: "local",
          status: "enabled",
          command: "echo",
          args: ["ok"],
          environments: %{},
          secret_environments: %{},
          timeout_ms: 5000
        }
    end

    defmodule SignalAdapterNestedOkPayload do
      def register_endpoint(_server_ref, _endpoint_attrs, _opts), do: :ok
      def unsync_tools(_server_ref, _runtime_endpoint_id, _opts), do: {:ok, %{removed_count: 0}}
      def unregister_endpoint(_server_ref, _runtime_endpoint_id, _opts), do: :ok

      def sync_tools(_server_ref, _runtime_endpoint_id, _opts),
        do: {:ok, {:ok, %{discovered_count: 1, registered_count: 1, failed_count: 0}}}
    end

    agent = %ConfiguredAgent{id: 27, enabled_tool_keys: [], enabled_mcp_endpoint_ids: [1]}

    assert {:ok, result} =
             RuntimeSync.sync_agent_mcp_assignments(agent, :server_ref,
               mcp_module: MCPForNestedOkPayload,
               signal_adapter_module: SignalAdapterNestedOkPayload
             )

    assert [%{status: :ok, endpoint_id: 1}] = result.results
  end

  test "sync_agent_mcp_assignments maps nested sync errors" do
    defmodule MCPForNestedSyncError do
      alias Zaq.Agent.MCP.Endpoint

      def get_mcp_endpoint(1),
        do: %Endpoint{
          id: 1,
          type: "local",
          status: "enabled",
          command: "echo",
          args: ["ok"],
          environments: %{},
          secret_environments: %{},
          timeout_ms: 5000
        }
    end

    defmodule SignalAdapterNestedSyncError do
      def register_endpoint(_server_ref, _endpoint_attrs, _opts), do: :ok
      def unsync_tools(_server_ref, _runtime_endpoint_id, _opts), do: {:ok, %{removed_count: 0}}
      def unregister_endpoint(_server_ref, _runtime_endpoint_id, _opts), do: :ok

      def sync_tools(_server_ref, _runtime_endpoint_id, _opts),
        do: {:ok, {:error, :tool_sync_failed}}
    end

    agent = %ConfiguredAgent{id: 28, enabled_tool_keys: [], enabled_mcp_endpoint_ids: [1]}

    assert {:error, {:mcp_sync_failed, details}} =
             RuntimeSync.sync_agent_mcp_assignments(agent, :server_ref,
               mcp_module: MCPForNestedSyncError,
               signal_adapter_module: SignalAdapterNestedSyncError
             )

    assert details.reason == {:mcp_sync_failed, %{endpoint_id: 1, reason: :tool_sync_failed}}
  end

  test "sync_agent_mcp_assignments rejects malformed nested result entries" do
    defmodule MCPForMalformedNestedEntry do
      alias Zaq.Agent.MCP.Endpoint

      def get_mcp_endpoint(1),
        do: %Endpoint{
          id: 1,
          type: "local",
          status: "enabled",
          command: "echo",
          args: ["ok"],
          environments: %{},
          secret_environments: %{},
          timeout_ms: 5000
        }
    end

    defmodule SignalAdapterMalformedNestedEntry do
      def register_endpoint(_server_ref, _endpoint_attrs, _opts), do: :ok
      def unsync_tools(_server_ref, _runtime_endpoint_id, _opts), do: {:ok, %{removed_count: 0}}
      def unregister_endpoint(_server_ref, _runtime_endpoint_id, _opts), do: :ok

      def sync_tools(_server_ref, _runtime_endpoint_id, _opts),
        do: {:ok, %{results: [:bad_entry]}}
    end

    agent = %ConfiguredAgent{id: 29, enabled_tool_keys: [], enabled_mcp_endpoint_ids: [1]}

    assert {:error, {:mcp_sync_failed, details}} =
             RuntimeSync.sync_agent_mcp_assignments(agent, :server_ref,
               mcp_module: MCPForMalformedNestedEntry,
               signal_adapter_module: SignalAdapterMalformedNestedEntry
             )

    assert match?(
             {:mcp_sync_failed, %{reason: {:invalid_sync_entry, :bad_entry}}},
             details.reason
           )
  end

  test "configured_agent_created returns hot_runtime_patch for active agent" do
    assert {:ok, %{agent: %ConfiguredAgent{id: 701}, runtime: %{strategy: :hot_runtime_patch}}} =
             RuntimeSync.configured_agent_created(%{name: "Active"},
               agent_module: StubAgentLifecycleActiveModule,
               server_manager_module: StubServerManagerForPatch,
               signal_adapter_module: StubSignalAdapter
             )
  end

  test "configured_agent_created propagates runtime sync errors" do
    assert {:error, :sync_runtime_failed} =
             RuntimeSync.configured_agent_created(%{name: "Active"},
               agent_module: StubAgentLifecycleActiveModule,
               server_manager_module: StubServerManagerError
             )
  end

  test "mcp_endpoint_updated supports create and update actions" do
    assert {:ok, %{endpoint: %Endpoint{id: 900}}} =
             RuntimeSync.mcp_endpoint_updated(%{action: :create, attrs: %{name: "Created"}},
               mcp_module: StubMCPCreateUpdate,
               agent_module: StubAgentLifecycleModule
             )

    assert {:ok, %{endpoint: %Endpoint{id: 12, name: "Updated"}}} =
             RuntimeSync.mcp_endpoint_updated(
               %{action: :update, id: 12, attrs: %{name: "Updated"}},
               mcp_module: StubMCPCreateUpdate,
               agent_module: StubAgentLifecycleModule
             )
  end

  test "mcp_endpoint_updated collects warning results from impacted agents" do
    assert {:ok, %{runtime: runtime}} =
             RuntimeSync.mcp_endpoint_updated(
               %{
                 action: :create,
                 attrs: %{name: "Enabled Warning", id: 55, status: "enabled", type: "remote"}
               },
               mcp_module: StubMCPCreateUpdate,
               agent_module: StubAgentImpactedModule,
               server_manager_module: StubServerManagerRuntimeWarningResult
             )

    assert [%{status: :warning, reason: :partial_tool_sync} = warning] = runtime.warnings
    assert runtime.results == [{:ok, warning}]
  end

  test "mcp_endpoint_updated supports string actions for create update and delete" do
    assert {:ok, %{endpoint: %Endpoint{id: 901}}} =
             RuntimeSync.mcp_endpoint_updated(
               %{"action" => "create", "attrs" => %{"name" => "Created"}},
               mcp_module: StubMCPCreateUpdateDeleteString,
               agent_module: StubAgentLifecycleModule
             )

    assert {:ok, %{endpoint: %Endpoint{id: 22}}} =
             RuntimeSync.mcp_endpoint_updated(
               %{"action" => "update", "id" => 22, "attrs" => %{"name" => "Updated String"}},
               mcp_module: StubMCPCreateUpdateDeleteString,
               agent_module: StubAgentLifecycleModule
             )

    assert {:ok, %{endpoint: %Endpoint{id: 22, status: "disabled"}}} =
             RuntimeSync.mcp_endpoint_updated(%{"action" => "delete", "id" => 22},
               mcp_module: StubMCPCreateUpdateDeleteString,
               agent_module: StubAgentLifecycleModule
             )
  end

  test "mcp_endpoint_updated propagates delete changeset errors" do
    assert {:error, %Ecto.Changeset{}} =
             RuntimeSync.mcp_endpoint_updated(%{action: :delete, id: 17},
               mcp_module: StubMCPDeleteError,
               agent_module: StubAgentLifecycleModule
             )
  end

  test "mcp_endpoint_updated filters inactive impacted agents for enabled endpoint" do
    assert {:ok, %{runtime: runtime}} =
             RuntimeSync.mcp_endpoint_updated(
               %{
                 action: :create,
                 attrs: %{name: "Enabled", id: 55, status: "enabled", type: "remote"}
               },
               mcp_module: StubMCPCreateUpdate,
               agent_module: StubAgentImpactedModule,
               server_manager_module: StubServerManagerRuntimeWithResult
             )

    assert runtime.impacted_agent_ids == [41]
    assert runtime.results == [{:ok, %{endpoint_id: 55, status: :ok}}]
  end

  test "mcp_endpoint_updated returns default endpoint result when runtime has no endpoint match" do
    assert {:ok, %{runtime: runtime}} =
             RuntimeSync.mcp_endpoint_updated(
               %{
                 action: :create,
                 attrs: %{name: "Enabled No Match", id: 99, status: "enabled", type: "remote"}
               },
               mcp_module: StubMCPCreateUpdate,
               agent_module: StubAgentImpactedModule,
               server_manager_module: StubServerManagerRuntimeNoResult
             )

    assert runtime.results == [{:ok, %{endpoint_id: 99, status: :ok}}]
  end

  test "mcp_endpoint_updated halts when one impacted agent patch fails" do
    assert {:error, :agent_runtime_sync_failed} =
             RuntimeSync.mcp_endpoint_updated(
               %{
                 action: :create,
                 attrs: %{id: 55, name: "Enabled", status: "enabled", type: "remote"}
               },
               mcp_module: StubMCPCreateUpdate,
               agent_module: StubAgentImpactedTwoActiveModule,
               server_manager_module: StubServerManagerRuntimeErrorForOne
             )
  end

  test "mcp_endpoint_updated supports enable_predefined action" do
    defmodule StubMCPEnablePredefined do
      alias Zaq.Agent.MCP.Endpoint

      def enable_predefined(_predefined_id),
        do: {:ok, %Endpoint{id: 333, status: "disabled", type: "predefined"}}
    end

    assert {:ok, %{endpoint: %Endpoint{id: 333, status: "disabled"}, runtime: runtime}} =
             RuntimeSync.mcp_endpoint_updated(
               %{action: :enable_predefined, predefined_id: "filesystem"},
               mcp_module: StubMCPEnablePredefined,
               agent_module: StubAgentLifecycleModule
             )

    assert runtime.impacted_agent_ids == []
    assert runtime.results == []
  end

  test "mcp_endpoint_updated returns invalid_request for unknown action" do
    assert {:error, {:invalid_request, %{"action" => "unknown", "attrs" => %{}}}} =
             RuntimeSync.mcp_endpoint_updated(%{"action" => "unknown", "attrs" => %{}},
               mcp_module: StubMCPCreateUpdate,
               agent_module: StubAgentLifecycleModule
             )
  end

  test "mcp_endpoint_updated returns invalid_request when action is missing" do
    assert {:error, {:invalid_request, %{}}} =
             RuntimeSync.mcp_endpoint_updated(%{},
               mcp_module: StubMCPCreateUpdate,
               agent_module: StubAgentLifecycleModule
             )
  end

  test "mcp_endpoint_updated returns invalid_request for non string or atom action" do
    assert {:error, {:invalid_request, %{action: 123}}} =
             RuntimeSync.mcp_endpoint_updated(%{action: 123},
               mcp_module: StubMCPCreateUpdate,
               agent_module: StubAgentLifecycleModule
             )
  end

  test "mcp_endpoint_updated unsyncs endpoint for active impacted agents when disabled" do
    defmodule StubDisabledImpactedAgentModule do
      def list_agents_with_mcp_endpoint(_endpoint_id),
        do: [%ConfiguredAgent{id: 88, active: true}]
    end

    defmodule StubServerManagerDisabledPatch do
      def sync_runtime(%ConfiguredAgent{id: 88}) do
        {:ok,
         %{server_ref: :server_ref, runtime: %{mcp: %{results: []}, tools: %{added_tools: []}}}}
      end
    end

    defmodule StubSignalAdapterDisabledPatch do
      def register_endpoint(_server_ref, _endpoint_attrs, _opts), do: :ok

      def sync_tools(_server_ref, _runtime_endpoint_id, _opts),
        do: {:ok, %{discovered_count: 0, registered_count: 0, failed_count: 0}}

      def unregister_endpoint(_server_ref, _runtime_endpoint_id, _opts), do: :ok

      def unsync_tools(_server_ref, _runtime_endpoint_id, _opts),
        do: {:ok, %{removed_count: 1, failed_count: 0}}
    end

    assert {:ok, %{runtime: runtime}} =
             RuntimeSync.mcp_endpoint_updated(
               %{
                 action: :create,
                 attrs: %{id: 66, name: "Disabled", status: "disabled", type: "remote"}
               },
               mcp_module: StubMCPCreateUpdate,
               agent_module: StubDisabledImpactedAgentModule,
               server_manager_module: StubServerManagerDisabledPatch,
               signal_adapter_module: StubSignalAdapterDisabledPatch
             )

    assert runtime.impacted_agent_ids == [88]
    assert runtime.results == [{:ok, %{removed_count: 1, failed_count: 0}}]
  end

  defmodule StubServerManagerForSkillPatch do
    def sync_runtime(%ConfiguredAgent{id: id}) do
      send(self(), {:skill_sync_runtime_called, id})

      {:ok,
       %{
         server_ref: :server_ref,
         runtime: %{tools: %{added_tools: []}, mcp: %{results: [], warnings: []}}
       }}
    end
  end

  defmodule StubAgentWithSkillModule do
    def list_agents_with_skill(skill_id) do
      [
        %ConfiguredAgent{id: 91, active: true, enabled_skill_ids: [skill_id]},
        %ConfiguredAgent{id: 92, active: false, enabled_skill_ids: [skill_id]}
      ]
    end
  end

  defmodule StubServerManagerSkillError do
    def sync_runtime(_agent), do: {:error, :sync_runtime_failed}
  end

  test "sync_agent_configured_tools registers tools contributed by attached skills" do
    {:ok, skill} =
      Skills.create_skill(%{
        name: "sleepy-skill",
        description: "What this skill does, and when to use it.",
        body: "Use the sleep tool.",
        provided_tool_keys: ["basic.sleep"]
      })

    agent = %ConfiguredAgent{
      enabled_tool_keys: [],
      enabled_mcp_endpoint_ids: [],
      enabled_skill_ids: [skill.id]
    }

    list_tools_fn = fn :server_ref -> {:ok, []} end

    register_tool_fn = fn :server_ref, module ->
      send(self(), {:register_tool_called, module})
      {:ok, :agent}
    end

    assert {:ok, result} =
             RuntimeSync.sync_agent_configured_tools(agent, :server_ref,
               list_tools_fn: list_tools_fn,
               register_tool_fn: register_tool_fn
             )

    assert "sleep_action" in result.added_tools
    assert_receive {:register_tool_called, Jido.Tools.Basic.Sleep}
  end

  test "agent_skill_updated persists changes and re-syncs active agents using the skill" do
    {:ok, skill} =
      Skills.create_skill(%{
        name: "updatable-skill",
        description: "What this skill does, and when to use it.",
        body: "Old body."
      })

    assert {:ok, %{skill: updated, runtime: runtime}} =
             RuntimeSync.agent_skill_updated(
               skill.id,
               %{body: "New body."},
               agent_module: StubAgentWithSkillModule,
               server_manager_module: StubServerManagerForSkillPatch
             )

    assert updated.body == "New body."
    assert runtime.strategy == :hot_runtime_patch
    assert runtime.skill_id == skill.id
    assert runtime.impacted_agent_ids == [91]
    assert_receive {:skill_sync_runtime_called, 91}
    refute_receive {:skill_sync_runtime_called, 92}
  end

  test "agent_skill_updated returns changeset error without touching runtime" do
    {:ok, skill} =
      Skills.create_skill(%{
        name: "stays-put",
        description: "What this skill does, and when to use it.",
        body: "b"
      })

    assert {:error, %Ecto.Changeset{}} =
             RuntimeSync.agent_skill_updated(
               skill.id,
               %{name: "INVALID NAME"},
               agent_module: StubAgentWithSkillModule,
               server_manager_module: StubServerManagerForSkillPatch
             )

    refute_receive {:skill_sync_runtime_called, _}
  end

  test "agent_skill_updated propagates sync_runtime failures" do
    {:ok, skill} =
      Skills.create_skill(%{
        name: "sync-fails",
        description: "What this skill does, and when to use it.",
        body: "b"
      })

    assert {:error, {:skill_sync_failed, %{agent_id: 91, reason: :sync_runtime_failed}}} =
             RuntimeSync.agent_skill_updated(
               skill.id,
               %{body: "changed"},
               agent_module: StubAgentWithSkillModule,
               server_manager_module: StubServerManagerSkillError
             )
  end

  test "agent_skill_deleted removes the skill and re-syncs active agents" do
    {:ok, skill} =
      Skills.create_skill(%{
        name: "doomed-skill",
        description: "What this skill does, and when to use it.",
        body: "b"
      })

    assert {:ok, %{skill: deleted, runtime: runtime}} =
             RuntimeSync.agent_skill_deleted(
               skill.id,
               agent_module: StubAgentWithSkillModule,
               server_manager_module: StubServerManagerForSkillPatch
             )

    assert deleted.id == skill.id
    assert Skills.get_skill(skill.id) == nil
    assert runtime.impacted_agent_ids == [91]
    assert_receive {:skill_sync_runtime_called, 91}
  end

  test "sync_agent_mcp_assignments syncs endpoints contributed by attached skills" do
    seed_endpoint!(2)

    {:ok, skill} =
      Skills.create_skill(%{
        name: "mcp-contributing-skill",
        description: "What this skill does, and when to use it.",
        body: "Use the endpoint.",
        enabled_mcp_endpoint_ids: [2]
      })

    agent = %ConfiguredAgent{
      id: 7,
      enabled_tool_keys: [],
      enabled_mcp_endpoint_ids: [1],
      enabled_skill_ids: [skill.id]
    }

    assert {:ok, result} =
             RuntimeSync.sync_agent_mcp_assignments(agent, :server_ref,
               mcp_module: StubMCP,
               endpoint_count_fn: fn -> 0 end,
               signal_adapter_module: StubSignalAdapter,
               stub_sync_result:
                 {:ok,
                  %{
                    discovered_count: 1,
                    registered_count: 1,
                    failed_count: 0,
                    failed: [],
                    warnings: []
                  }}
             )

    assert result.synced_endpoint_ids == [1, 2]
  end

  defmodule StubSignalAdapterSkillUnsync do
    def unsync_tools(_server_ref, runtime_endpoint_id, _opts) do
      send(self(), {:unsync_tools_called, runtime_endpoint_id})
      {:ok, %{removed_count: 1, failed_count: 0}}
    end

    def unregister_endpoint(_server_ref, _runtime_endpoint_id, _opts), do: :ok
  end

  defmodule AgentWithAttachedSkill do
    def get_agent!(id) do
      %ConfiguredAgent{id: id, active: true, enabled_skill_ids: [1]}
    end

    def update_agent(agent, %{enabled_skill_ids: []}),
      do: {:ok, %{agent | enabled_skill_ids: []}}
  end

  defmodule AttachedSkillEndpoints do
    def enabled_for_agent(agent), do: agent.enabled_skill_ids
    def provisioned_mcp_endpoint_ids(_agent, [1]), do: [42]
    def provisioned_mcp_endpoint_ids(_agent, []), do: []
  end

  test "detaching a skill unsyncs its endpoint from every live session" do
    defmodule TwoSyncedServers do
      def sync_runtime(_agent) do
        {:ok,
         %{
           server_ref: :first_session,
           runtime: %{},
           synced_servers: [%{server_ref: :first_session}, %{server_ref: :second_session}]
         }}
      end
    end

    defmodule RecordUnsyncedSession do
      def unsync_tools(server_ref, id, _opts) do
        send(self(), {:unsynced, server_ref, id})
        {:ok, %{removed_count: 1}}
      end

      def unregister_endpoint(_server_ref, _id, _opts), do: :ok
    end

    assert {:ok, %{runtime: %{removed_mcp_endpoint_ids: [42], unsync_results: results}}} =
             RuntimeSync.configured_agent_updated(1, %{enabled_skill_ids: []},
               agent_module: AgentWithAttachedSkill,
               skills_module: AttachedSkillEndpoints,
               server_manager_module: TwoSyncedServers,
               signal_adapter_module: RecordUnsyncedSession
             )

    assert length(results) == 2
    assert_received {:unsynced, :first_session, :mcp_42}
    assert_received {:unsynced, :second_session, :mcp_42}
    refute_received {:unsynced, _, _}
  end

  test "a vanished session and a hard error do not prevent a later session from unsyncing" do
    runtime_id = :mcp_42
    gone = {:global, {:gone_mcp_session, make_ref()}}
    {dead, monitor} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^monitor, :process, ^dead, :normal}
    ProxyRegistry.put(gone, runtime_id, [List])
    ProxyRegistry.subscribe(gone, runtime_id)

    on_exit(fn ->
      ProxyRegistry.delete(gone, runtime_id)
      ProxyRegistry.unsubscribe(gone, runtime_id)
    end)

    defmodule RemovalSyncTargets do
      def sync_runtime(_agent) do
        {gone_ref, dead_pid} = Process.get(:gone_mcp_target)

        {:ok,
         %{
           server_ref: gone_ref,
           runtime: %{},
           synced_servers: [
             %{server_ref: gone_ref, server_pid: dead_pid},
             %{server_ref: :failing_session},
             %{server_ref: :healthy_session}
           ]
         }}
      end
    end

    defmodule FailingSessionUnsync do
      def unsync_tools(:failing_session, id, _opts) do
        send(self(), {:attempted, :failing_session, id})
        {:error, :unresponsive}
      end

      def unsync_tools(:healthy_session, id, _opts) do
        send(self(), {:attempted, :healthy_session, id})
        {:ok, %{removed_count: 1}}
      end

      def unregister_endpoint(_server_ref, _id, _opts), do: :ok
    end

    Process.put(:gone_mcp_target, {gone, dead})

    assert {:error, :unresponsive} =
             RuntimeSync.configured_agent_updated(1, %{enabled_skill_ids: []},
               agent_module: __MODULE__.AgentWithAttachedSkill,
               skills_module: __MODULE__.AttachedSkillEndpoints,
               server_manager_module: __MODULE__.RemovalSyncTargets,
               signal_adapter_module: __MODULE__.FailingSessionUnsync
             )

    assert_received {:attempted, :failing_session, ^runtime_id}
    assert_received {:attempted, :healthy_session, ^runtime_id}
    assert ProxyRegistry.get(gone, runtime_id) == []
  end

  test "an identical save retries stale MCP proxies without removing reattached assignments" do
    agent =
      create_runtime_sync_agent!(%{
        provider: "openai",
        model: "gpt-4.1-mini",
        generation_max_tokens: 1024,
        reasoning_effort: nil,
        reasoning_budget_tokens: nil
      })

    endpoint = seed_endpoint!(66)
    {:ok, runtime_id} = Runtime.runtime_endpoint_id(endpoint.id)
    {:ok, attrs} = Runtime.build_endpoint_attrs(runtime_id, %{endpoint | timeout_ms: 60_000})

    {:ok, server} =
      ServerManager.ensure_server(agent, "#{agent.name}:retry", nil,
        actor: %{kind: :system, subject: "mcp-cleanup-test"}
      )

    on_exit(fn ->
      ProxyRegistry.delete(server, runtime_id)
      ProxyRegistry.unsubscribe(server, runtime_id)
      ServerManager.stop_server(agent)
    end)

    assert :ok = SignalAdapter.register_endpoint(server, attrs)
    proxy = Zaq.MCPFixtures.generated_mcp_proxy(runtime_id, "stale")
    assert {:ok, _} = Jido.AI.register_tool(server, proxy)
    ProxyRegistry.put(server, runtime_id, [proxy])
    ProxyRegistry.subscribe(server, runtime_id)
    assert Runtime.live_tool_timeout_ms(server, [proxy]) == 65_000

    assert {:ok, _} = Agent.update_agent(agent, %{enabled_mcp_endpoint_ids: [endpoint.id]})

    assert {:ok, %{runtime: %{strategy: :no_runtime_change}}} =
             RuntimeSync.configured_agent_updated(agent.id, %{
               enabled_mcp_endpoint_ids: [endpoint.id]
             })

    assert ProxyRegistry.get(server, runtime_id) == [proxy]
    {:ok, _} = Agent.update_agent(agent, %{enabled_mcp_endpoint_ids: []})

    assert {:ok, %{runtime: %{unsync_results: [%{removed_count: 1}]}}} =
             RuntimeSync.configured_agent_updated(agent.id, %{enabled_mcp_endpoint_ids: []})

    assert ProxyRegistry.get(server, runtime_id) == []
    {:ok, %{agent: current}} = Jido.AgentServer.state(server)
    {started, _directives} = Factory.cmd(current, {:ai_react_start, %{query: "test"}})
    assert State.get(started).pending_worker_start.config.tool_exec.timeout_ms == 15_000
  end

  defmodule StubSignalAdapterNestedUnsyncOk do
    def unsync_tools(_server_ref, runtime_endpoint_id, _opts) do
      send(self(), {:unsync_tools_called, runtime_endpoint_id})
      {:ok, {:ok, %{removed_count: 1, failed_count: 0}}}
    end

    def unregister_endpoint(_server_ref, runtime_endpoint_id, _opts) do
      send(self(), {:unregister_endpoint_called, runtime_endpoint_id})
      :ok
    end
  end

  defmodule StubSignalAdapterNestedUnsyncError do
    def unsync_tools(_server_ref, _runtime_endpoint_id, _opts),
      do: {:ok, {:error, :tool_unsync_failed}}

    def unregister_endpoint(_server_ref, _runtime_endpoint_id, _opts), do: :ok
  end

  defmodule StubServerManagerSkillNoServerRef do
    def sync_runtime(%ConfiguredAgent{id: id}) do
      send(self(), {:skill_sync_runtime_called, id})
      {:ok, %{runtime: %{strategy: :no_running_servers}}}
    end
  end

  defmodule StubAgentWithSkillOwningEndpoint do
    def list_agents_with_skill(skill_id) do
      [
        %ConfiguredAgent{
          id: 91,
          active: true,
          enabled_skill_ids: [skill_id],
          enabled_mcp_endpoint_ids: [66]
        }
      ]
    end
  end

  test "agent_skill_updated unsyncs MCP endpoints the skill stopped providing" do
    seed_endpoint!(66)

    {:ok, skill} =
      Skills.create_skill(%{
        name: "mcp-shrinking",
        description: "What this skill does, and when to use it.",
        body: "b",
        enabled_mcp_endpoint_ids: [66]
      })

    assert {:ok, %{skill: updated, runtime: runtime}} =
             RuntimeSync.agent_skill_updated(
               skill.id,
               %{enabled_mcp_endpoint_ids: []},
               agent_module: StubAgentWithSkillModule,
               server_manager_module: StubServerManagerForSkillPatch,
               signal_adapter_module: StubSignalAdapterSkillUnsync
             )

    assert updated.enabled_mcp_endpoint_ids == []
    assert runtime.impacted_agent_ids == [91]
    assert_receive {:unsync_tools_called, :mcp_66}
  end

  test "agent_skill_updated skips removed MCP unsync when runtime has no server ref" do
    seed_endpoint!(66)

    {:ok, skill} =
      Skills.create_skill(%{
        name: "mcp-no-server-ref",
        description: "What this skill does, and when to use it.",
        body: "b",
        enabled_mcp_endpoint_ids: [66]
      })

    assert {:ok, %{runtime: runtime}} =
             RuntimeSync.agent_skill_updated(
               skill.id,
               %{enabled_mcp_endpoint_ids: []},
               agent_module: StubAgentWithSkillModule,
               server_manager_module: StubServerManagerSkillNoServerRef,
               signal_adapter_module: StubSignalAdapterSkillUnsync
             )

    assert [{91, result}] = runtime.results
    assert result.unsync_results == []
    assert_receive {:skill_sync_runtime_called, 91}
    refute_receive {:unsync_tools_called, _}
  end

  test "deactivating a skill unsyncs its MCP endpoints even when the skill retains their IDs" do
    seed_endpoint!(66)

    {:ok, skill} =
      Skills.create_skill(%{
        name: "mcp-deactivated-skill",
        description: "Provides an MCP endpoint.",
        body: "Use the endpoint tools.",
        enabled_mcp_endpoint_ids: [66]
      })

    assert {:ok, %{skill: %{active: false, enabled_mcp_endpoint_ids: [66]}}} =
             RuntimeSync.agent_skill_updated(skill.id, %{active: false},
               agent_module: StubAgentWithSkillModule,
               server_manager_module: StubServerManagerForSkillPatch,
               signal_adapter_module: StubSignalAdapterSkillUnsync
             )

    assert_received {:unsync_tools_called, :mcp_66}
  end

  test "configured_agent_updated unwraps nested ok unsync payloads" do
    assert {:ok, %{runtime: runtime}} =
             RuntimeSync.configured_agent_updated(
               84,
               %{
                 enabled_mcp_endpoint_ids: [],
                 advanced_options: %{"temperature" => 0.2}
               },
               agent_module: StubAgentNoRuntimeChangeModule,
               server_manager_module: StubServerManagerForPatch,
               signal_adapter_module: StubSignalAdapterNestedUnsyncOk
             )

    assert runtime.unsync_results == [%{removed_count: 1, failed_count: 0}]
    assert_receive {:unsync_tools_called, :mcp_1}
  end

  test "configured_agent_updated maps nested unsync errors" do
    assert {:error, {:mcp_unsync_failed, %{endpoint_id: 1, reason: :tool_unsync_failed}}} =
             RuntimeSync.configured_agent_updated(
               85,
               %{
                 enabled_mcp_endpoint_ids: [],
                 advanced_options: %{"temperature" => 0.2}
               },
               agent_module: StubAgentNoRuntimeChangeModule,
               server_manager_module: StubServerManagerForPatch,
               signal_adapter_module: StubSignalAdapterNestedUnsyncError
             )
  end

  test "configured_agent_updated keeps globally subscribed endpoint registered" do
    ProxyRegistry.subscribe(:another_server, :mcp_1, %{})

    on_exit(fn ->
      ProxyRegistry.unsubscribe(:another_server, :mcp_1)
    end)

    assert {:ok, %{runtime: runtime}} =
             RuntimeSync.configured_agent_updated(
               86,
               %{
                 enabled_mcp_endpoint_ids: [],
                 advanced_options: %{"temperature" => 0.2}
               },
               agent_module: StubAgentNoRuntimeChangeModule,
               server_manager_module: StubServerManagerForPatch,
               signal_adapter_module: StubSignalAdapterNestedUnsyncOk
             )

    assert runtime.unsync_results == [%{removed_count: 1, failed_count: 0}]
    refute_receive {:unregister_endpoint_called, :mcp_1}
  end

  test "agent_skill_updated does not unsync an endpoint the agent still provides itself" do
    seed_endpoint!(66)

    {:ok, skill} =
      Skills.create_skill(%{
        name: "overlap-skill",
        description: "What this skill does, and when to use it.",
        body: "b",
        enabled_mcp_endpoint_ids: [66]
      })

    assert {:ok, _} =
             RuntimeSync.agent_skill_updated(
               skill.id,
               %{enabled_mcp_endpoint_ids: []},
               agent_module: StubAgentWithSkillOwningEndpoint,
               server_manager_module: StubServerManagerForSkillPatch,
               signal_adapter_module: StubSignalAdapterSkillUnsync
             )

    refute_receive {:unsync_tools_called, :mcp_66}
  end

  test "agent_skill_deleted unsyncs the deleted skill's MCP endpoints from active agents" do
    seed_endpoint!(66)

    {:ok, skill} =
      Skills.create_skill(%{
        name: "mcp-doomed",
        description: "What this skill does, and when to use it.",
        body: "b",
        enabled_mcp_endpoint_ids: [66]
      })

    assert {:ok, %{runtime: runtime}} =
             RuntimeSync.agent_skill_deleted(
               skill.id,
               agent_module: StubAgentWithSkillModule,
               server_manager_module: StubServerManagerForSkillPatch,
               signal_adapter_module: StubSignalAdapterSkillUnsync
             )

    assert runtime.impacted_agent_ids == [91]
    assert_receive {:unsync_tools_called, :mcp_66}
  end

  test "configured_agent_updated treats enabled_skill_ids change as runtime change" do
    assert {:ok, %{runtime: %{strategy: :hot_runtime_patch}}} =
             RuntimeSync.configured_agent_updated(
               79,
               %{enabled_skill_ids: [123]},
               agent_module: StubAgentNoRuntimeChangeModule,
               server_manager_module: StubServerManagerForPatch,
               signal_adapter_module: StubSignalAdapter
             )
  end
end
