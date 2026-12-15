defmodule Zaq.Agent.MCP.SignalAdapterTest do
  use Zaq.DataCase, async: false

  doctest Zaq.Agent.MCP.SignalAdapter

  import Zaq.SystemConfigFixtures

  alias Jido.Agent.Strategy.State
  alias Jido.MCP.Actions.ListTools
  alias Jido.MCP.ClientPool
  alias Jido.MCP.Endpoint, as: ClientEndpoint
  alias Jido.MCP.JidoAI.ProxyRegistry
  alias Zaq.Agent
  alias Zaq.Agent.ConfiguredAgent
  alias Zaq.Agent.Factory
  alias Zaq.Agent.MCP
  alias Zaq.Agent.MCP.Runtime
  alias Zaq.Agent.MCP.SignalAdapter
  alias Zaq.Agent.MCP.TimeoutTransition
  alias Zaq.Agent.RuntimeSync
  alias Zaq.Agent.ServerManager

  defp configured_agent_fixture do
    credential =
      ai_credential_fixture(%{
        name: "Signal Adapter Credential #{System.unique_integer([:positive, :monotonic])}",
        provider: "openai",
        endpoint: "https://api.openai.com/v1",
        api_key: "x"
      })

    {:ok, configured_agent} =
      Agent.create_agent(%{
        name: "Signal Adapter Agent #{System.unique_integer([:positive])}",
        description: "",
        job: "signal adapter",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    configured_agent
  end

  defp endpoint_attrs_fixture do
    {:ok, endpoint} =
      MCP.create_mcp_endpoint(%{
        name: "Signal Adapter Endpoint #{System.unique_integer([:positive])}",
        type: "local",
        status: "enabled",
        timeout_ms: 5000,
        command: "echo",
        args: ["ok"],
        environments: %{},
        secret_environments: %{}
      })

    {:ok, runtime_endpoint_id} = Runtime.runtime_endpoint_id(endpoint.id)
    {:ok, endpoint_attrs} = Runtime.build_endpoint_attrs(runtime_endpoint_id, endpoint)
    {runtime_endpoint_id, endpoint_attrs}
  end

  test "register/sync/unsync/refresh/unregister succeed against running server" do
    %ConfiguredAgent{} = configured_agent = configured_agent_fixture()
    server_id = "configured_agent_#{configured_agent.id}:signal_adapter"

    assert {:ok, server_ref} =
             ServerManager.ensure_server(configured_agent, server_id, nil,
               actor: %{kind: :system, subject: "signal-adapter-test"}
             )

    {runtime_endpoint_id, endpoint_attrs} = endpoint_attrs_fixture()

    assert :ok = SignalAdapter.register_endpoint(server_ref, endpoint_attrs)

    assert {:ok, sync_result} =
             SignalAdapter.sync_tools(server_ref, runtime_endpoint_id,
               timeout: 5_000,
               mcp_tool_prefix: "",
               mcp_tool_replace_existing: true
             )

    assert is_map(sync_result)
    assert sync_result.endpoint_id == runtime_endpoint_id

    assert {:ok, unsync_result} = SignalAdapter.unsync_tools(server_ref, runtime_endpoint_id)
    assert is_map(unsync_result)
    assert unsync_result.endpoint_id == runtime_endpoint_id

    assert :ok = SignalAdapter.refresh_endpoint(server_ref, runtime_endpoint_id)
    assert :ok = SignalAdapter.unregister_endpoint(server_ref, runtime_endpoint_id)
  end

  test "operations return errors when target server is not available" do
    dead_ref =
      {:via, Registry,
       {Jido.registry_name(Zaq.Agent.Jido), "missing_#{System.unique_integer([:positive])}"}}

    runtime_endpoint_id = :nonexistent_endpoint

    assert {:error, _reason} =
             SignalAdapter.sync_tools(dead_ref, runtime_endpoint_id, timeout: 20)

    assert {:error, _reason} =
             SignalAdapter.unsync_tools(dead_ref, runtime_endpoint_id, timeout: 20)

    assert {:error, _reason} =
             SignalAdapter.register_endpoint(dead_ref, %{endpoint_id: runtime_endpoint_id},
               timeout: 20
             )

    assert {:error, _reason} =
             SignalAdapter.refresh_endpoint(dead_ref, runtime_endpoint_id, timeout: 20)

    assert {:error, _reason} =
             SignalAdapter.unregister_endpoint(dead_ref, runtime_endpoint_id, timeout: 20)
  end

  test "reconciles an edited timeout in the shared client pool without restarting either agent" do
    configured_agent = configured_agent_fixture()

    [first, second] =
      for scope <- ["first", "second"] do
        {:ok, ref} =
          ServerManager.ensure_server(configured_agent, "#{configured_agent.id}:#{scope}", nil,
            actor: %{kind: :system, subject: "signal-adapter-test"}
          )

        ref
      end

    pids = Enum.map([first, second], &GenServer.whereis/1)
    {id, attrs} = endpoint_attrs_fixture()
    on_exit(fn -> ClientPool.unregister_endpoint(id) end)

    assert :ok = SignalAdapter.register_endpoint(first, attrs)
    assert :ok = SignalAdapter.register_endpoint(second, attrs)

    for timeout <- [300_000, 20_000] do
      updated = put_in(attrs, [:endpoint, :timeouts, :request_ms], timeout)
      assert :ok = SignalAdapter.register_endpoint(second, updated)
      assert {:ok, %{timeouts: %{request_ms: ^timeout}}} = ClientPool.fetch_endpoint(id)
    end

    invalid = put_in(attrs, [:endpoint, :timeouts, :request_ms], 0)
    assert {:error, _} = SignalAdapter.register_endpoint(first, invalid)
    assert {:ok, %{timeouts: %{request_ms: 20_000}}} = ClientPool.fetch_endpoint(id)
    assert Enum.map([first, second], &GenServer.whereis/1) == pids
  end

  test "a pool read timeout during hydration leaves the manager and unrelated session alive" do
    configured = configured_agent_fixture()
    unrelated = configured_agent_fixture()
    actor = %{kind: :system, subject: "mcp-pool-timeout-test"}

    {:ok, _server} =
      ServerManager.ensure_server(configured, "#{configured.name}:pool", nil, actor: actor)

    {:ok, other} =
      ServerManager.ensure_server(unrelated, "#{unrelated.name}:pool", nil, actor: actor)

    on_exit(fn ->
      ServerManager.stop_server(configured)
      ServerManager.stop_server(unrelated)
    end)

    manager = Process.whereis(ServerManager)
    other_pid = GenServer.whereis(other)

    {runtime_id, _attrs} = endpoint_attrs_fixture()
    {:ok, id} = Runtime.db_endpoint_id(runtime_id)
    {:ok, configured} = Agent.update_agent(configured, %{enabled_mcp_endpoint_ids: [id]})

    :sys.suspend(ClientPool)

    try do
      assert {:error, {:mcp_sync_failed, %{reason: {:client_pool_unavailable, :timeout}}}} =
               ServerManager.sync_runtime(configured)

      assert Process.whereis(ServerManager) == manager
      assert GenServer.whereis(other) == other_pid
    after
      :sys.resume(ClientPool)
    end
  end

  test "a replacement recipient exiting after unregistering does not restart the manager" do
    {id, attrs} = endpoint_attrs_fixture()
    {:ok, endpoint_id} = Runtime.db_endpoint_id(id)
    previous = put_in(attrs.endpoint, [:timeouts, :request_ms], 300_000)
    {:ok, endpoint} = ClientEndpoint.new(id, previous)
    assert {:ok, _} = ClientPool.register_endpoint(endpoint)
    on_exit(fn -> ClientPool.unregister_endpoint(id) end)

    configured = configured_agent_fixture()
    unrelated = configured_agent_fixture()
    actor = %{kind: :system, subject: "mcp-replacement-exit-test"}

    {:ok, _server} =
      ServerManager.ensure_server(configured, "#{configured.name}:edit", nil, actor: actor)

    {:ok, other} =
      ServerManager.ensure_server(unrelated, "#{unrelated.name}:edit", nil, actor: actor)

    on_exit(fn ->
      ServerManager.stop_server(configured)
      ServerManager.stop_server(unrelated)
    end)

    {:ok, configured} = Agent.update_agent(configured, %{enabled_mcp_endpoint_ids: [endpoint_id]})
    manager = Process.whereis(ServerManager)
    other_pid = GenServer.whereis(other)
    recipient = start_supervised!({__MODULE__.ReplacementSignalAgent, :exit_after_unregister})

    old_opts = Application.get_env(:zaq, :agent_runtime_sync_opts, [])
    on_exit(fn -> Application.put_env(:zaq, :agent_runtime_sync_opts, old_opts) end)

    Application.put_env(:zaq, :agent_runtime_sync_opts,
      signal_adapter_module: __MODULE__.ReplacementRecipient,
      recipient: recipient
    )

    assert {:error, {:mcp_sync_failed, %{reason: {:endpoint_restore_failed, _, _}}}} =
             ServerManager.sync_runtime(configured)

    assert Process.whereis(ServerManager) == manager
    assert GenServer.whereis(other) == other_pid
    assert {:error, :unknown_endpoint} = ClientPool.fetch_endpoint(id)
    refute Process.alive?(recipient)
  end

  test "a late registration is verified before considering rollback" do
    {id, attrs} = endpoint_attrs_fixture()
    {:ok, endpoint} = ClientEndpoint.new(id, attrs.endpoint)
    assert {:ok, _} = ClientPool.register_endpoint(endpoint)
    on_exit(fn -> ClientPool.unregister_endpoint(id) end)
    target = start_supervised!({__MODULE__.ReplacementSignalAgent, {:late_registration, self()}})
    updated = put_in(attrs, [:endpoint, :timeouts, :request_ms], 300_000)

    assert :ok = SignalAdapter.register_endpoint(target, updated, timeout: 100)
    assert_received :completed_while_verifying
    assert {:ok, %{timeouts: %{request_ms: 300_000}}} = ClientPool.fetch_endpoint(id)
    assert TimeoutTransition.lookup(id) == nil
  end

  for {before_edit, after_edit, rollback?} <- [
        {60_000, 300_000, false},
        {300_000, 60_000, false},
        {60_000, 300_000, true}
      ] do
    expected_result = if rollback?, do: {:error, :endpoint_registration_not_applied}, else: :ok
    settled_timeout = if rollback?, do: before_edit, else: after_edit

    test "keeps a second session's budget during #{before_edit} → #{after_edit} (rollback: #{rollback?})" do
      before_edit = unquote(before_edit)
      after_edit = unquote(after_edit)
      rollback? = unquote(rollback?)
      {id, attrs} = endpoint_attrs_fixture()
      original = put_in(attrs, [:endpoint, :timeouts, :request_ms], before_edit)
      desired = put_in(attrs, [:endpoint, :timeouts, :request_ms], after_edit)
      {:ok, endpoint} = ClientEndpoint.new(id, original.endpoint)
      assert {:ok, _} = ClientPool.register_endpoint(endpoint)

      writer =
        start_supervised!(
          {__MODULE__.ReplacementSignalAgent, {:pause, self(), rollback?, after_edit}}
        )

      configured = configured_agent_fixture()

      {:ok, subscriber} =
        ServerManager.ensure_server(configured, "#{configured.name}:transition", nil,
          actor: %{kind: :system, subject: "mcp-transition-test"}
        )

      assert {:ok, _} = Jido.AI.register_tool(subscriber, ListTools)
      ProxyRegistry.put(subscriber, id, [ListTools])
      ProxyRegistry.subscribe(subscriber, id)

      on_exit(fn ->
        ClientPool.unregister_endpoint(id)
        ProxyRegistry.delete(subscriber, id)
        ProxyRegistry.unsubscribe(subscriber, id)
        ServerManager.stop_server(configured)
      end)

      edit =
        Task.async(fn ->
          :global.trans(
            {{RuntimeSync, id}, self()},
            fn -> SignalAdapter.register_endpoint(writer, desired) end,
            [node()]
          )
        end)

      assert_receive {:endpoint_unregistered, ^writer}, 2_000
      assert {:error, :unknown_endpoint} = ClientPool.fetch_endpoint(id)
      assert nil == Runtime.live_tool_timeout_ms({:unrelated, make_ref()}, [ListTools])

      {:ok, %{agent: agent}} = Jido.AgentServer.state(subscriber)
      assert worker_timeout(agent) == max(before_edit, after_edit) + 5_000
      send(writer, :continue_replacement)

      assert Task.await(edit) == unquote(expected_result)
      assert TimeoutTransition.lookup(id) == nil
      assert worker_timeout(agent) == unquote(settled_timeout) + 5_000
    end
  end

  test "an abandoned writer does not leave a stale transition" do
    parent = self()
    id = :mcp_abandoned_marker_test

    task =
      Task.Supervisor.async_nolink(Zaq.TaskSupervisor, fn ->
        TimeoutTransition.run(id, 300_000, self(), fn ->
          send(parent, :marker_ready)

          receive do
            :finish -> :ok
          end
        end)
      end)

    assert_receive :marker_ready, 2_000
    registry = Jido.registry_name(Zaq.Agent.Jido)
    [{holder, 300_000}] = Registry.lookup(registry, {TimeoutTransition, id})
    monitor = Process.monitor(holder)
    Process.exit(task.pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^holder, _reason}, 2_000
    assert TimeoutTransition.lookup(id) == nil
  end

  defp worker_timeout(agent) do
    {started, _directives} = Factory.cmd(agent, {:ai_react_start, %{query: "test"}})
    State.get(started).pending_worker_start.config.tool_exec.timeout_ms
  end

  defmodule ReplacementRecipient do
    def register_endpoint(_server, attrs, opts) do
      SignalAdapter.register_endpoint(Keyword.fetch!(opts, :recipient), attrs, opts)
    end
  end

  defmodule ReplacementSignalAgent do
    use GenServer, restart: :temporary

    def start_link(mode), do: GenServer.start_link(__MODULE__, mode)

    @impl true
    def init(mode), do: {:ok, mode}

    @impl true
    def handle_call(
          {:signal, %{type: "mcp.endpoint.unregister", data: %{endpoint_id: id}}},
          _,
          :exit_after_unregister = mode
        ) do
      {:ok, _} = ClientPool.unregister_endpoint(id)
      {:stop, :normal, {:ok, %{}}, mode}
    end

    def handle_call(
          {:signal, %{type: "mcp.endpoint.unregister", data: %{endpoint_id: id}}},
          _,
          {:pause, test, _, _} = mode
        ) do
      {:ok, _} = ClientPool.unregister_endpoint(id)
      send(test, {:endpoint_unregistered, self()})

      receive do
        :continue_replacement -> {:reply, {:ok, %{}}, mode}
      after
        5_000 -> {:stop, :barrier_timeout, mode}
      end
    end

    def handle_call(
          {:signal, %{type: "mcp.endpoint.register", data: data}},
          _,
          {:pause, _, rollback?, rejected} = mode
        ) do
      {:ok, endpoint} = ClientEndpoint.new(data.endpoint_id, data.endpoint)

      unless rollback? and endpoint.timeouts.request_ms == rejected do
        {:ok, _} = ClientPool.register_endpoint(endpoint)
      end

      {:reply, {:ok, %{}}, mode}
    end

    def handle_call(
          {:signal, %{type: "mcp.endpoint.unregister", data: %{endpoint_id: id}}},
          _,
          {:late_registration, _test} = mode
        ) do
      {:ok, _} = ClientPool.unregister_endpoint(id)
      {:reply, {:ok, %{}}, mode}
    end

    def handle_call(
          {:signal, %{type: "mcp.endpoint.register", data: data}},
          _,
          {:late_registration, test}
        ) do
      {:ok, endpoint} = ClientEndpoint.new(data.endpoint_id, data.endpoint)
      {:noreply, {:pending_registration, test, endpoint}}
    end

    def handle_call(:get_state, _, {:pending_registration, test, endpoint} = mode) do
      {:ok, _} = ClientPool.register_endpoint(endpoint)
      send(test, :completed_while_verifying)
      {:reply, {:ok, %{}}, mode}
    end
  end
end
