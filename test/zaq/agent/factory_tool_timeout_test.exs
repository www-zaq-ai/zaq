defmodule Zaq.Agent.FactoryToolTimeoutTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Zaq.MCPFixtures

  alias Jido.Agent.Strategy.State
  alias Jido.MCP.ClientPool
  alias Jido.MCP.Endpoint
  alias Jido.MCP.JidoAI.ProxyRegistry
  alias Zaq.Agent.Factory
  alias Zaq.Agent.Tools.SearchKnowledgeBase
  alias Zaq.Agent.Tools.Web.Browsing

  test "the effective worker config receives the declared budget" do
    agent = Factory.new(state: %{model: "openai:gpt-4.1-mini"})
    {agent, _} = Factory.cmd(agent, {:ai_react_register_tool, %{tool_module: Browsing}})
    {agent, _} = Factory.cmd(agent, {:ai_react_start, %{query: "hello", request_id: "budget"}})

    assert State.get(agent).pending_worker_start.config.tool_exec.timeout_ms ==
             Browsing.tool_timeout_ms()

    assert agent.state.requests["budget"].status == :pending
  end

  property "live tool registration order and duplicates do not change the required budget" do
    check all(tools <- list_of(member_of([Browsing, SearchKnowledgeBase]), max_length: 8)) do
      expected =
        Enum.reduce(tools, 15_000, fn tool, budget ->
          max(tool.tool_timeout_ms(), budget)
        end)

      reordered = tools |> Enum.reverse() |> Enum.uniq()

      for registrations <- [tools, reordered] do
        started = start_with_tools(registrations)
        assert State.get(started).pending_worker_start.config.tool_exec.timeout_ms == expected
      end
    end
  end

  test "removing the last declaring tool restores the ordinary budget on the next request" do
    agent = Factory.new(state: %{model: "openai:gpt-4.1-mini"})
    {agent, _} = Factory.cmd(agent, {:ai_react_register_tool, %{tool_module: Browsing}})
    {:ok, agent, _} = Factory.on_before_cmd(agent, {:ai_react_start, %{query: "first"}})
    assert Jido.AI.get_strategy_config(agent).tool_timeout_ms == Browsing.tool_timeout_ms()

    {agent, _} = Factory.cmd(agent, {:ai_react_unregister_tool, %{tool_name: Browsing.name()}})
    {agent, _} = Factory.cmd(agent, {:ai_react_start, %{query: "second"}})
    assert State.get(agent).pending_worker_start.config.tool_exec.timeout_ms == 15_000
  end

  test "removing the highest declaring tool falls back to the remaining budget before the default" do
    agent = Factory.new(state: %{model: "openai:gpt-4.1-mini"})
    {agent, _} = Factory.cmd(agent, {:ai_react_register_tool, %{tool_module: Browsing}})

    {agent, _} =
      Factory.cmd(agent, {:ai_react_register_tool, %{tool_module: SearchKnowledgeBase}})

    {:ok, agent, _} = Factory.on_before_cmd(agent, {:ai_react_start, %{query: "first"}})
    assert Jido.AI.get_strategy_config(agent).tool_timeout_ms == 120_000

    {agent, _} =
      Factory.cmd(agent, {:ai_react_unregister_tool, %{tool_name: SearchKnowledgeBase.name()}})

    {:ok, agent, _} = Factory.on_before_cmd(agent, {:ai_react_start, %{query: "second"}})
    assert Jido.AI.get_strategy_config(agent).tool_timeout_ms == Browsing.tool_timeout_ms()

    {agent, _} = Factory.cmd(agent, {:ai_react_unregister_tool, %{tool_name: Browsing.name()}})
    {agent, _} = Factory.cmd(agent, {:ai_react_start, %{query: "third"}})
    assert State.get(agent).pending_worker_start.config.tool_exec.timeout_ms == 15_000
  end

  test "the next worker uses the largest live endpoint budget and falls back after removal" do
    server_ref = {:session, make_ref()}
    short_proxy = generated_mcp_proxy(:factory_timeout_short, "short")
    long_proxy = generated_mcp_proxy(:factory_timeout_long, "long")

    for {id, timeout, proxy} <- [
          {:factory_timeout_short, 60_000, short_proxy},
          {:factory_timeout_long, 300_000, long_proxy}
        ] do
      {:ok, endpoint} =
        Endpoint.new(id,
          transport: {:streamable_http, [url: "http://localhost/mcp"]},
          client_info: %{name: "factory-budget-test"},
          timeouts: %{request_ms: timeout}
        )

      assert {:ok, _} = ClientPool.register_endpoint(endpoint)
      ProxyRegistry.put(server_ref, id, [proxy])

      on_exit(fn ->
        ProxyRegistry.delete(server_ref, id)
        ClientPool.unregister_endpoint(id)
      end)
    end

    agent = Factory.new(state: %{model: "openai:gpt-4.1-mini", mcp_server_ref: server_ref})

    agent =
      Enum.reduce([SearchKnowledgeBase, short_proxy, long_proxy], agent, fn tool, agent ->
        {agent, _} = Factory.cmd(agent, {:ai_react_register_tool, %{tool_module: tool}})
        agent
      end)

    for {removed, budget} <- [
          {nil, 305_000},
          {long_proxy, 120_000},
          {SearchKnowledgeBase, 65_000},
          {short_proxy, 15_000}
        ],
        reduce: agent do
      agent ->
        agent =
          if removed do
            {agent, _} =
              Factory.cmd(agent, {:ai_react_unregister_tool, %{tool_name: removed.name()}})

            agent
          else
            agent
          end

        assert {:ok, updated, _} =
                 Factory.on_before_cmd(agent, {:ai_react_start, %{query: "test"}})

        assert Jido.AI.get_strategy_config(updated).tool_timeout_ms == budget

        {started, _} = Factory.cmd(updated, {:ai_react_start, %{query: "test"}})
        assert State.get(started).pending_worker_start.config.tool_exec.timeout_ms == budget
        updated
    end
  end

  defp start_with_tools(tools) do
    agent = Factory.new(state: %{model: "openai:gpt-4.1-mini"})

    agent =
      Enum.reduce(tools, agent, fn tool, agent ->
        {agent, _} = Factory.cmd(agent, {:ai_react_register_tool, %{tool_module: tool}})
        agent
      end)

    {started, _} = Factory.cmd(agent, {:ai_react_start, %{query: "hello"}})
    started
  end
end
