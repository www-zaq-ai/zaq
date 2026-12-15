defmodule Zaq.Agent.FactoryToolTimeoutIntegrationTest do
  use Zaq.DataCase, async: false

  alias Jido.MCP.ClientPool
  alias Jido.MCP.JidoAI.ProxyRegistry
  alias Zaq.Agent.{Factory, MCP, RuntimeSync, ServerManager, Skills}
  alias Zaq.Agent.MCP.Runtime
  alias Zaq.Agent.Tools.Web.Browsing
  alias Zaq.TestSupport.{BudgetProbeTool, IntegrationAgent, ToolCallingLLMStub}

  test "real tool continuation uses live budgets after hot tool reconfiguration" do
    routes = [
      %{match: fn _ -> true end, tool: "budget_probe", arguments: fn _ -> %{value: "done"} end}
    ]

    {child, endpoint} =
      ToolCallingLLMStub.server(routes, max_interactions: 3, final_response: "Probe completed.")

    start_supervised!(child)
    scope = "budget-#{Ecto.UUID.generate()}"
    configured = IntegrationAgent.create!(endpoint, scope, "Use the probe tool.", [])

    {:ok, server} =
      ServerManager.ensure_server(configured, "#{configured.name}:#{scope}", nil,
        actor: %{kind: :system, subject: "timeout-test"}
      )

    assert {:ok, _} = Jido.AI.register_tool(server, BudgetProbeTool)

    browser_budget = max(Browsing.tool_timeout_ms(), BudgetProbeTool.tool_timeout_ms())

    for {keys, expected_budget} <- [
          {[], 45_000},
          {["web.browsing"], browser_budget},
          {[], 45_000}
        ] do
      updated = %{configured | enabled_tool_keys: keys}
      assert {:ok, _} = ServerManager.sync_runtime(updated)

      assert {:ok, request} =
               Factory.ask_with_config(server, "Run the probe", updated,
                 tool_context: %{test_pid: self()},
                 timeout: 10_000
               )

      assert_receive {:budget_probe_started, tool_pid, "done"}, 5_000
      assert {:ok, status} = Jido.AgentServer.status(server)
      assert status.raw_state.__strategy__.config.tool_timeout_ms == expected_budget
      send(tool_pid, :release)
      assert {:ok, "Probe completed."} = Factory.await(request, timeout: 10_000)

      assert_received {:llm_tool_result, "budget_probe",
                       %{"ok" => true, "result" => %{"value" => "done"}}}

      assert {:ok, %{status: :completed}} =
               Jido.AgentServer.await_completion(server,
                 status_path: [:__strategy__, :status],
                 timeout: 5_000
               )
    end

    refute_received {:llm_stub_error, _}
  end

  test "a live MCP tool outlasts the old ReAct budget and reports its own timeout after an edit" do
    tool = "mcp_timeout_probe"

    mcp_server =
      start_supervised!(
        {Bandit, plug: {__MODULE__.MCPProbePlug, {self(), tool}}, ip: {127, 0, 0, 1}, port: 0}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(mcp_server)
    old_budget = Keyword.fetch!(Factory.strategy_opts(), :tool_timeout_ms)
    endpoint_timeout = old_budget + 10_000

    {:ok, mcp_endpoint} =
      MCP.create_mcp_endpoint(%{
        name: "Timeout probe",
        type: "remote",
        status: "enabled",
        url: "http://127.0.0.1:#{port}/mcp",
        timeout_ms: endpoint_timeout
      })

    {:ok, runtime_id} = Runtime.runtime_endpoint_id(mcp_endpoint.id)
    on_exit(fn -> ClientPool.unregister_endpoint(runtime_id) end)

    proxy_name = "mcp_#{runtime_id}_#{tool}"
    route = %{match: fn _ -> true end, tool: proxy_name, arguments: fn _ -> %{} end}

    {child, endpoint} =
      ToolCallingLLMStub.server([route], max_interactions: 2, final_response: "Done.")

    start_supervised!(child)

    scope = "mcp-budget-#{Ecto.UUID.generate()}"
    configured = IntegrationAgent.create!(endpoint, scope, "Use the MCP timeout probe.", [])

    {:ok, skill} =
      Skills.create_skill(%{
        name: "timeout-probe",
        description: "Run the timeout probe.",
        body: "Use the MCP timeout probe.",
        enabled_mcp_endpoint_ids: [mcp_endpoint.id]
      })

    {:ok, configured} = Zaq.Agent.update_agent(configured, %{enabled_skill_ids: [skill.id]})

    {:ok, server} =
      ServerManager.ensure_server(configured, "#{configured.name}:#{scope}", nil,
        actor: %{kind: :system, subject: "timeout-test"}
      )

    on_exit(fn ->
      ProxyRegistry.delete(server, runtime_id)
      ProxyRegistry.unsubscribe(server, runtime_id)
    end)

    assert [proxy] = ProxyRegistry.get(server, runtime_id)
    assert proxy.name() == proxy_name
    server_pid = GenServer.whereis(server)
    assert {:ok, request} = Factory.ask_with_config(server, "Run the probe", configured)
    assert_receive {:mcp_tool_call, handler}, 5_000
    assert {:ok, status} = Jido.AgentServer.status(server)
    assert status.raw_state.__strategy__.config.tool_timeout_ms == endpoint_timeout + 5_000

    Process.send_after(handler, :reply, old_budget + 100)
    assert {:ok, "Done."} = Factory.await(request, timeout: endpoint_timeout + 5_000)

    assert_received {:llm_tool_result, ^proxy_name,
                     %{"ok" => true, "result" => %{"content" => [%{"text" => "probe completed"}]}}}

    assert {:ok, _} =
             RuntimeSync.mcp_endpoint_updated(%{
               action: :update,
               id: mcp_endpoint.id,
               attrs: %{timeout_ms: 500}
             })

    assert GenServer.whereis(server) == server_pid
    assert {:ok, %{timeouts: %{request_ms: 500}}} = ClientPool.fetch_endpoint(runtime_id)

    observe_mcp_receive_timeout(port)
    observe_mcp_client_deadline(runtime_id, port)
    assert {:ok, request} = Factory.ask_with_config(server, "Run the probe again", configured)
    assert_receive {:mcp_tool_call, handler}, 5_000
    assert {:ok, status} = Jido.AgentServer.status(server)
    assert status.raw_state.__strategy__.config.tool_timeout_ms == old_budget
    assert {:ok, "Done."} = Factory.await(request, timeout: 10_000)
    send(handler, :reply)

    assert_received {:llm_tool_result, ^proxy_name, %{"ok" => false}}
    assert_receive {:mcp_receive_timeout, ^port}, 1_000

    assert {:ok, _} =
             RuntimeSync.mcp_endpoint_updated(%{
               action: :update,
               id: mcp_endpoint.id,
               attrs: %{status: "disabled"}
             })

    assert ProxyRegistry.get(server, runtime_id) == []
    assert GenServer.whereis(server) == server_pid
    refute_received {:llm_stub_error, _}
  end

  defp observe_mcp_receive_timeout(port) do
    handler = make_ref()

    :ok =
      :telemetry.attach(
        handler,
        [:finch, :recv, :stop],
        &__MODULE__.record_mcp_receive_timeout/4,
        {self(), port}
      )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  def record_mcp_receive_timeout(_event, _measurements, metadata, {test_pid, port}) do
    # A transport timeout can shut down the client before it returns an error tuple.
    with %{request: %{port: ^port, body: body}, error: %{reason: :timeout}} <- metadata,
         {:ok, %{"method" => "tools/call"}} <- Jason.decode(body) do
      send(test_pid, {:mcp_receive_timeout, port})
    end
  end

  defp observe_mcp_client_deadline(runtime_id, port) do
    {:ok, _endpoint, %{client: client, transport: transport}} =
      ClientPool.ensure_client(runtime_id)

    client_pid = GenServer.whereis(client)
    parent = self()

    start_supervised!({Task,
     fn ->
       monitor = Process.monitor(client_pid)
       send(parent, :mcp_client_monitored)

       # Finch and the caller of the Anubis transport share the deadline.
       # If the caller exits first, Finch may never emit its receive event.
       receive do
         {:DOWN, ^monitor, :process, ^client_pid,
          {:timeout, {GenServer, :call, [^transport, {:send, body, 500}, 500]}}} ->
           if match?({:ok, %{"method" => "tools/call"}}, Jason.decode(body)) do
             send(parent, {:mcp_receive_timeout, port})
           end
       end
     end})

    assert_receive :mcp_client_monitored
  end

  defmodule MCPProbePlug do
    import Plug.Conn

    def init(opts), do: opts

    def call(%Plug.Conn{method: "POST"} = conn, {test_pid, tool}) do
      {:ok, body, conn} = read_body(conn)
      request = Jason.decode!(body)

      case request do
        %{"method" => "initialize", "id" => id} ->
          respond(conn, id, %{
            protocolVersion: request["params"]["protocolVersion"],
            serverInfo: %{name: "timeout-probe", version: "1.0.0"},
            capabilities: %{tools: %{}}
          })

        %{"method" => "tools/list", "id" => id} ->
          respond(conn, id, %{
            tools: [%{name: tool, description: "Timeout probe", inputSchema: %{type: "object"}}]
          })

        %{"method" => "tools/call", "id" => id} ->
          send(test_pid, {:mcp_tool_call, self()})

          receive do
            :reply -> respond(conn, id, %{content: [%{type: "text", text: "probe completed"}]})
          after
            27_000 -> send_resp(conn, 504, "")
          end

        _notification ->
          send_resp(conn, 202, "")
      end
    end

    def call(conn, _opts), do: send_resp(conn, 405, "")

    defp respond(conn, id, result) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(%{jsonrpc: "2.0", id: id, result: result}))
    end
  end
end
