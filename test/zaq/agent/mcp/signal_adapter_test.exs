defmodule Zaq.Agent.MCP.SignalAdapterTest do
  use Zaq.DataCase, async: false

  doctest Zaq.Agent.MCP.SignalAdapter

  import Zaq.MCPFixtures
  import Zaq.SystemConfigFixtures

  alias Jido.Agent.Strategy.State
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

  test "orphan cleanup unregisters an endpoint and is idempotent" do
    {id, attrs} = endpoint_attrs_fixture()
    {:ok, endpoint} = ClientEndpoint.new(id, attrs.endpoint)
    assert {:ok, _} = ClientPool.register_endpoint(endpoint)
    on_exit(fn -> ClientPool.unregister_endpoint(id) end)

    assert :ok = SignalAdapter.unregister_orphan_endpoint(id)
    assert {:error, :unknown_endpoint} = ClientPool.fetch_endpoint(id)
    assert :ok = SignalAdapter.unregister_orphan_endpoint(id)
  end

  test "orphan cleanup reports an unavailable pool" do
    {id, attrs} = endpoint_attrs_fixture()
    {:ok, endpoint} = ClientEndpoint.new(id, attrs.endpoint)
    assert {:ok, _} = ClientPool.register_endpoint(endpoint)
    on_exit(fn -> ClientPool.unregister_endpoint(id) end)
    :sys.suspend(ClientPool)

    try do
      assert {:error, :orphan_endpoint_unregistration_failed} =
               SignalAdapter.unregister_orphan_endpoint(id)
    after
      :sys.resume(ClientPool)
    end

    assert {:ok, ^endpoint} = ClientPool.fetch_endpoint(id)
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

  test "a replacement settles after the caller times out and its agent exits" do
    {id, attrs} = endpoint_attrs_fixture()
    previous = put_in(attrs.endpoint, [:timeouts, :request_ms], 300_000)
    {:ok, endpoint} = ClientEndpoint.new(id, previous)
    assert {:ok, _} = ClientPool.register_endpoint(endpoint)
    on_exit(fn -> ClientPool.unregister_endpoint(id) end)

    configured = configured_agent_fixture()
    unrelated = configured_agent_fixture()
    actor = %{kind: :system, subject: "mcp-replacement-exit-test"}

    {:ok, server} =
      ServerManager.ensure_server(configured, "#{configured.name}:edit", nil, actor: actor)

    {:ok, other} =
      ServerManager.ensure_server(unrelated, "#{unrelated.name}:edit", nil, actor: actor)

    on_exit(fn ->
      ServerManager.stop_server(configured)
      ServerManager.stop_server(unrelated)
    end)

    manager = Process.whereis(ServerManager)
    other_pid = GenServer.whereis(other)
    agent_pid = GenServer.whereis(server)
    desired_timeout = attrs.endpoint.timeouts.request_ms
    {gate, pool} = gate_pool_registration(id, desired_timeout, :accept)
    edit = Task.async(fn -> SignalAdapter.register_endpoint(server, attrs, timeout: 200) end)

    assert_receive {:registration_waiting, ^gate}, 2_000
    assert {:error, :unknown_endpoint} = GenServer.call(pool, {:fetch_endpoint, id})
    assert {:error, :mcp_endpoint_replacement_timeout} = Task.await(edit)
    assert [{owner, 300_000}] = transition_owners(id)

    assert {:error, :mcp_timeout_transition_in_progress} =
             SignalAdapter.register_endpoint(server, attrs)

    ref = Process.monitor(owner)
    :erlang.trace(owner, true, [:send])
    :ok = GenServer.stop(agent_pid)
    refute Process.alive?(agent_pid)

    assert_receive {:trace, ^owner, :send, {:"$gen_call", _, {:fetch_endpoint, ^id}}, _}, 6_000
    assert TimeoutTransition.lookup(id) == 300_000

    send(gate, :continue_registration)
    assert_receive {:DOWN, ^ref, :process, ^owner, :normal}, 2_000
    assert Process.whereis(ServerManager) == manager
    assert GenServer.whereis(other) == other_pid
    assert {:ok, %{timeouts: %{request_ms: ^desired_timeout}}} = ClientPool.fetch_endpoint(id)
    assert TimeoutTransition.lookup(id) == nil
  end

  for {before_edit, after_edit, rollback?} <- [
        {60_000, 300_000, false},
        {300_000, 60_000, false},
        {60_000, 300_000, true}
      ] do
    expected_result = if rollback?, do: {:error, :endpoint_registration_not_applied}, else: :ok
    settled_timeout = if rollback?, do: before_edit, else: after_edit
    mode = if rollback?, do: :reject, else: :accept

    test "keeps a second session's budget during #{before_edit} → #{after_edit} (rollback: #{rollback?})" do
      before_edit = unquote(before_edit)
      after_edit = unquote(after_edit)
      {id, attrs} = endpoint_attrs_fixture()
      original = put_in(attrs, [:endpoint, :timeouts, :request_ms], before_edit)
      desired = put_in(attrs, [:endpoint, :timeouts, :request_ms], after_edit)
      {:ok, endpoint} = ClientEndpoint.new(id, original.endpoint)
      assert {:ok, _} = ClientPool.register_endpoint(endpoint)

      configured = configured_agent_fixture()

      {:ok, subscriber} =
        ServerManager.ensure_server(configured, "#{configured.name}:transition", nil,
          actor: %{kind: :system, subject: "mcp-transition-test"}
        )

      proxy = generated_mcp_proxy(id, "subscriber")
      assert {:ok, _} = Jido.AI.register_tool(subscriber, proxy)
      ProxyRegistry.put(subscriber, id, [proxy])
      ProxyRegistry.subscribe(subscriber, id)

      on_exit(fn ->
        ClientPool.unregister_endpoint(id)
        ProxyRegistry.delete(subscriber, id)
        ProxyRegistry.unsubscribe(subscriber, id)
        ServerManager.stop_server(configured)
      end)

      {gate, pool} = gate_pool_registration(id, after_edit, unquote(mode))
      edit = Task.async(fn -> SignalAdapter.register_endpoint(subscriber, desired) end)

      assert_receive {:registration_waiting, ^gate}, 2_000
      assert {:error, :unknown_endpoint} = GenServer.call(pool, {:fetch_endpoint, id})
      assert nil == Runtime.live_tool_timeout_ms({:unrelated, make_ref()}, [proxy])

      {:ok, %{agent: agent}} = Jido.AgentServer.state(subscriber)
      assert worker_timeout(agent) == max(before_edit, after_edit) + 5_000
      send(gate, :continue_registration)

      assert Task.await(edit) == unquote(expected_result)
      assert TimeoutTransition.lookup(id) == nil
      assert worker_timeout(agent) == unquote(settled_timeout) + 5_000
    end
  end

  test "an abandoned caller leaves the timeout in place until the replacement finishes" do
    parent = self()
    id = :mcp_abandoned_marker_test

    task =
      Task.Supervisor.async_nolink(Zaq.TaskSupervisor, fn ->
        TimeoutTransition.run(id, 300_000, 5_000, fn ->
          send(parent, {:marker_ready, self()})

          receive do
            :finish -> :ok
          end
        end)
      end)

    assert_receive {:marker_ready, owner}, 2_000
    assert [{^owner, 300_000}] = transition_owners(id)
    monitor = Process.monitor(owner)
    Process.exit(task.pid, :kill)
    assert {:exit, :killed} = Task.yield(task, 2_000)
    assert TimeoutTransition.lookup(id) == 300_000
    send(owner, :finish)
    assert_receive {:DOWN, ^monitor, :process, ^owner, :normal}, 2_000
    assert TimeoutTransition.lookup(id) == nil
  end

  defp transition_owners(id) do
    Registry.lookup(Jido.registry_name(Zaq.Agent.Jido), {TimeoutTransition, id})
  end

  defp gate_pool_registration(id, timeout, mode) do
    pool = Process.whereis(ClientPool)
    Process.unregister(ClientPool)
    on_exit(fn -> Process.register(pool, ClientPool) end)

    gate = start_supervised!({__MODULE__.PoolRegistrationGate, {pool, self(), id, timeout, mode}})
    {gate, pool}
  end

  defp worker_timeout(agent) do
    {started, _directives} = Factory.cmd(agent, {:ai_react_start, %{query: "test"}})
    State.get(started).pending_worker_start.config.tool_exec.timeout_ms
  end

  defmodule PoolRegistrationGate do
    use GenServer, restart: :temporary

    def start_link(state), do: GenServer.start_link(__MODULE__, state, name: ClientPool)

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call(
          {:register_endpoint, %{id: id, timeouts: %{request_ms: timeout}}} = request,
          _,
          {pool, test, id, timeout, mode} = state
        ) do
      send(test, {:registration_waiting, self()})

      receive do
        :continue_registration ->
          result =
            case mode do
              :accept -> GenServer.call(pool, request)
              :reject -> {:error, :registration_rejected}
            end

          {:reply, result, state}
      after
        10_000 -> {:reply, {:error, :registration_barrier_timeout}, state}
      end
    end

    def handle_call(request, _, {pool, _, _, _, _} = state) do
      {:reply, GenServer.call(pool, request), state}
    end
  end
end
