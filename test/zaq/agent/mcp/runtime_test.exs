defmodule Zaq.Agent.MCP.RuntimeTest do
  use Zaq.DataCase, async: false
  use ExUnitProperties

  doctest Zaq.Agent.MCP.Runtime

  import Zaq.MCPFixtures

  alias Anubis.MCP.Error, as: MCPError
  alias Jido.Agent.Strategy.State
  alias Jido.MCP.ClientPool
  alias Jido.MCP.JidoAI.ProxyRegistry
  alias Zaq.Agent.Factory
  alias Zaq.Agent.MCP.Endpoint
  alias Zaq.Agent.MCP.Runtime
  alias Zaq.Agent.Tools.SearchKnowledgeBase
  alias Zaq.Types.EncryptedString

  setup do
    prev_secret = Application.get_env(:zaq, Zaq.System.SecretConfig, [])

    Application.put_env(:zaq, Zaq.System.SecretConfig,
      encryption_key: Base.encode64(:crypto.strong_rand_bytes(32)),
      key_id: "test-v1"
    )

    on_exit(fn ->
      Application.put_env(:zaq, Zaq.System.SecretConfig, prev_secret)
    end)

    :ok
  end

  describe "live_tool_timeout_ms/2" do
    setup do
      server_ref = {:session, make_ref()}
      other_server_ref = {:session, make_ref()}
      endpoints = [mcp_budget_short: 60_000, mcp_budget_long: 300_000, mcp_budget_other: 900_000]

      for {id, timeout} <- endpoints do
        {:ok, endpoint} =
          Jido.MCP.Endpoint.new(id,
            transport: {:streamable_http, [url: "http://localhost/mcp"]},
            client_info: %{name: "runtime-budget-test"},
            timeouts: %{request_ms: timeout}
          )

        assert {:ok, _} = ClientPool.register_endpoint(endpoint)

        on_exit(fn ->
          ClientPool.unregister_endpoint(id)
          ProxyRegistry.delete(server_ref, id)
          ProxyRegistry.delete(other_server_ref, id)
        end)
      end

      short = generated_mcp_proxy(:mcp_budget_short, "short")
      long = generated_mcp_proxy(:mcp_budget_long, "long")
      second_long = generated_mcp_proxy(:mcp_budget_long, "second_long")
      other = generated_mcp_proxy(:mcp_budget_other, "other")
      missing = generated_mcp_proxy(:mcp_budget_missing, "missing")

      ProxyRegistry.put(server_ref, :mcp_budget_short, [short])
      ProxyRegistry.put(server_ref, :mcp_budget_long, [long, second_long])
      ProxyRegistry.put(server_ref, :mcp_budget_other, [])
      ProxyRegistry.put(other_server_ref, :mcp_budget_other, [other])
      ProxyRegistry.put(server_ref, :mcp_budget_missing, [missing])
      on_exit(fn -> ProxyRegistry.delete(server_ref, :mcp_budget_missing) end)

      %{
        server_ref: server_ref,
        other_server_ref: other_server_ref,
        short: short,
        long: long,
        second_long: second_long,
        other: other,
        missing: missing
      }
    end

    test "only live proxies on the current server contribute", %{
      server_ref: server,
      other_server_ref: other_server,
      short: short,
      long: long,
      second_long: second_long,
      other: other,
      missing: missing
    } do
      assert Runtime.live_tool_timeout_ms(server, [short, long, second_long, other]) == 305_000
      assert Runtime.live_tool_timeout_ms(server, [short, second_long]) == 305_000
      assert Runtime.live_tool_timeout_ms(server, [short, other, missing]) == 65_000
      assert Runtime.live_tool_timeout_ms(server, [other, missing]) == nil
      assert Runtime.live_tool_timeout_ms(server, []) == nil
      assert Runtime.live_tool_timeout_ms(other_server, [other]) == 905_000

      assert {:ok, %{timeouts: %{request_ms: 300_000}}} =
               ClientPool.fetch_endpoint(:mcp_budget_long)
    end

    property "ordering and duplicate proxies do not affect the largest live budget", context do
      %{short: short, long: long, second_long: second_long, other: other} = context

      check all(
              modules <-
                list_of(member_of([short, long, second_long, other, SearchKnowledgeBase]))
            ) do
        timeout = Runtime.live_tool_timeout_ms(context.server_ref, modules)

        assert timeout ==
                 Runtime.live_tool_timeout_ms(
                   context.server_ref,
                   Enum.reverse(modules) ++ modules
                 )

        assert timeout ==
                 Enum.max(
                   for(
                     {module, budget} <- [
                       {short, 65_000},
                       {long, 305_000},
                       {second_long, 305_000}
                     ],
                     module in modules,
                     do: budget
                   ),
                   fn -> nil end
                 )
      end
    end
  end

  test "an unavailable proxy registry rejects the request before starting a worker" do
    proxy = generated_mcp_proxy(:unavailable_mcp_budget, "unavailable")
    agent = Factory.new(state: %{model: "openai:gpt-4.1-mini", mcp_server_ref: make_ref()})
    {agent, _} = Factory.cmd(agent, {:ai_react_register_tool, %{tool_module: proxy}})
    :sys.suspend(ProxyRegistry)

    try do
      {agent, _} =
        Factory.cmd(agent, {:ai_react_start, %{query: "test", request_id: "unavailable"}})

      refute State.get(agent).pending_worker_start
      assert agent.state.requests["unavailable"].status == :failed
      assert {:rejected, :mcp_budget_unavailable, _} = agent.state.requests["unavailable"].error
    after
      :sys.resume(ProxyRegistry)
    end
  end

  test "a native-only request keeps its budget when the MCP proxy registry is unavailable" do
    agent = Factory.new(state: %{model: "openai:gpt-4.1-mini", mcp_server_ref: make_ref()})

    {agent, _} =
      Factory.cmd(agent, {:ai_react_register_tool, %{tool_module: SearchKnowledgeBase}})

    :sys.suspend(ProxyRegistry)

    try do
      {agent, _} =
        Factory.cmd(agent, {:ai_react_start, %{query: "test", request_id: "native-only"}})

      assert State.get(agent).pending_worker_start.config.tool_exec.timeout_ms ==
               SearchKnowledgeBase.tool_timeout_ms()
    after
      :sys.resume(ProxyRegistry)
    end
  end

  test "build_endpoint builds local stdio endpoint and decrypts secret env vars" do
    {:ok, encrypted_token} = EncryptedString.encrypt("top-secret")

    endpoint = %Endpoint{
      name: "Local",
      type: "local",
      status: "enabled",
      timeout_ms: 4321,
      command: "npx",
      args: ["-y", "@modelcontextprotocol/server-filesystem"],
      environments: %{"HOME" => "/tmp"},
      secret_environments: %{"API_TOKEN" => encrypted_token}
    }

    assert {:ok, runtime_endpoint} = Runtime.build_endpoint(:local_test, endpoint)
    assert runtime_endpoint.id == :local_test
    assert runtime_endpoint.timeouts.request_ms == 4321

    assert {:stdio, opts} = runtime_endpoint.transport
    assert opts[:command] == "npx"
    assert opts[:args] == ["-y", "@modelcontextprotocol/server-filesystem"]
    assert opts[:env]["HOME"] == "/tmp"
    assert opts[:env]["API_TOKEN"] == "top-secret"
  end

  test "runtime endpoint id maps to and from deterministic atom" do
    assert {:ok, :mcp_42} = Runtime.runtime_endpoint_id(42)
    assert {:ok, 42} = Runtime.db_endpoint_id(:mcp_42)
  end

  test "runtime endpoint id parsing rejects invalid atoms" do
    assert {:error, :invalid_runtime_endpoint_id} = Runtime.db_endpoint_id(:mcp_bad)
    assert {:error, :invalid_runtime_endpoint_id} = Runtime.db_endpoint_id(:zaq_mcp_test)
  end

  test "runtime endpoint id rejects new atom creation when atom budget is exhausted" do
    assert {:error, {:atom_budget_exceeded, _details}} =
             Runtime.runtime_endpoint_id(9_999,
               atom_count_fn: fn -> 90 end,
               atom_limit_fn: fn -> 100 end,
               endpoint_count_fn: fn -> 0 end
             )
  end

  test "runtime endpoint id rejects registration when endpoint cap is reached" do
    assert {:error, {:endpoint_cap_reached, %{max: 2000, current: 2000}}} =
             Runtime.runtime_endpoint_id(8_888,
               atom_count_fn: fn -> 10 end,
               atom_limit_fn: fn -> 100 end,
               endpoint_count_fn: fn -> 2000 end
             )
  end

  test "runtime endpoint id uses the default endpoint count when creating a new atom" do
    id = System.unique_integer([:positive]) + 1_000_000

    assert {:ok, endpoint_id} =
             Runtime.runtime_endpoint_id(id,
               atom_count_fn: fn -> 10 end,
               atom_limit_fn: fn -> 100_000 end
             )

    assert endpoint_id == String.to_atom("mcp_#{id}")
  end

  test "build_endpoint builds remote streamable_http endpoint and decrypts secret headers" do
    {:ok, encrypted_auth} = EncryptedString.encrypt("Bearer abc")

    endpoint = %Endpoint{
      name: "Remote",
      type: "remote",
      status: "enabled",
      timeout_ms: 5000,
      url: "https://example.com:8443/mcp",
      headers: %{"X-App" => "zaq"},
      secret_headers: %{"Authorization" => encrypted_auth}
    }

    assert {:ok, runtime_endpoint} = Runtime.build_endpoint(:remote_test, endpoint)
    assert {:streamable_http, opts} = runtime_endpoint.transport
    assert opts[:base_url] == "https://example.com:8443"
    assert opts[:mcp_path] == "/mcp"
    assert opts[:headers]["X-App"] == "zaq"
    assert opts[:headers]["Authorization"] == "Bearer abc"
  end

  test "build_endpoint_attrs builds registration payloads for remote endpoints" do
    endpoint = %Endpoint{
      name: "Remote",
      type: "remote",
      timeout_ms: 5000,
      url: "https://example.com/mcp",
      headers: %{"X-App" => "zaq"}
    }

    assert {:ok, attrs} = Runtime.build_endpoint_attrs(:remote_attrs, endpoint)

    assert attrs.endpoint_id == :remote_attrs

    assert attrs.endpoint.transport ==
             {:streamable_http,
              base_url: "https://example.com", mcp_path: "/mcp", headers: %{"X-App" => "zaq"}}

    assert attrs.endpoint.timeouts.request_ms == 5000
  end

  test "build_endpoint_attrs returns unsupported type errors" do
    endpoint = %Endpoint{type: "other", timeout_ms: 5000}
    assert {:error, :unsupported_type} = Runtime.build_endpoint_attrs(:bad_attrs, endpoint)
  end

  test "build_endpoint returns error for invalid remote url" do
    endpoint = %Endpoint{type: "remote", timeout_ms: 5000, url: "not a valid url"}
    assert {:error, :invalid_url} = Runtime.build_endpoint(:remote_bad, endpoint)
  end

  test "build_endpoint returns unsupported type error" do
    endpoint = %Endpoint{type: "other", timeout_ms: 5000}
    assert {:error, :unsupported_type} = Runtime.build_endpoint(:unsupported, endpoint)
  end

  test "build_endpoint normalizes default port and default path for remote urls" do
    endpoint = %Endpoint{type: "remote", timeout_ms: nil, url: "https://example.com:443"}

    assert {:ok, runtime_endpoint} = Runtime.build_endpoint(:remote_default_port, endpoint)
    assert {:streamable_http, opts} = runtime_endpoint.transport
    assert opts[:base_url] == "https://example.com"
    assert opts[:mcp_path] == "/"
    assert runtime_endpoint.timeouts.request_ms == 5000
  end

  test "build_endpoint preserves an explicit root path for remote urls" do
    endpoint = %Endpoint{type: "remote", timeout_ms: 60_000, url: "https://mcp.apify.com/"}

    assert {:ok, runtime_endpoint} = Runtime.build_endpoint(:remote_root_path, endpoint)
    assert {:streamable_http, opts} = runtime_endpoint.transport
    assert opts[:base_url] == "https://mcp.apify.com"
    assert opts[:mcp_path] == "/"
  end

  test "build_endpoint preserves an explicit non-root path for remote urls" do
    endpoint = %Endpoint{
      type: "remote",
      timeout_ms: 5000,
      url: "https://mcp.firecrawl.dev/v2/mcp"
    }

    assert {:ok, runtime_endpoint} = Runtime.build_endpoint(:remote_explicit_path, endpoint)
    assert {:streamable_http, opts} = runtime_endpoint.transport
    assert opts[:base_url] == "https://mcp.firecrawl.dev"
    assert opts[:mcp_path] == "/v2/mcp"
  end

  test "build_endpoint supports http default port and nil port urls" do
    endpoint_http = %Endpoint{type: "remote", timeout_ms: 5000, url: "http://example.com:80/mcp"}
    endpoint_nil = %Endpoint{type: "remote", timeout_ms: 5000, url: "http://example.org/mcp"}

    assert {:ok, runtime_http} = Runtime.build_endpoint(:remote_http_port, endpoint_http)
    assert {:streamable_http, http_opts} = runtime_http.transport
    assert http_opts[:base_url] == "http://example.com"

    assert {:ok, runtime_nil} = Runtime.build_endpoint(:remote_nil_port, endpoint_nil)
    assert {:streamable_http, nil_opts} = runtime_nil.transport
    assert nil_opts[:base_url] == "http://example.org"
  end

  test "build_endpoint treats non-map header and environment fields as empty maps" do
    remote_endpoint = %Endpoint{
      type: "remote",
      timeout_ms: 5000,
      url: "https://example.org/mcp",
      headers: nil,
      secret_headers: ["bad"]
    }

    local_endpoint = %Endpoint{
      type: "local",
      timeout_ms: 5000,
      command: "npx",
      environments: nil,
      secret_environments: ["bad"]
    }

    assert {:ok, remote_runtime} = Runtime.build_endpoint(:remote_non_maps, remote_endpoint)
    assert {:streamable_http, remote_opts} = remote_runtime.transport
    assert remote_opts[:headers] == %{}

    assert {:ok, local_runtime} = Runtime.build_endpoint(:local_non_maps, local_endpoint)
    assert {:stdio, local_opts} = local_runtime.transport
    assert local_opts[:env] == %{}
  end

  test "build_endpoint returns invalid url for non-binary remote url" do
    endpoint = %Endpoint{type: "remote", timeout_ms: 5000, url: nil}
    assert {:error, :invalid_url} = Runtime.build_endpoint(:remote_non_binary, endpoint)
  end

  test "build_endpoint ignores invalid secret values and non-string keys" do
    endpoint = %Endpoint{
      type: "remote",
      timeout_ms: 5000,
      url: "http://localhost:8000",
      headers: %{"X-App" => "zaq", :bad => "x"},
      secret_headers: %{"Authorization" => "not-encrypted", "Token" => "enc:bad"}
    }

    assert {:ok, runtime_endpoint} = Runtime.build_endpoint(:remote_filtered_headers, endpoint)
    assert {:streamable_http, opts} = runtime_endpoint.transport
    assert opts[:headers]["X-App"] == "zaq"
    assert opts[:headers]["Authorization"] == "not-encrypted"
    refute Map.has_key?(opts[:headers], :bad)
    refute Map.has_key?(opts[:headers], "Token")
  end

  test "test_list_tools registers, calls list tools, and unregisters endpoint" do
    endpoint = %Endpoint{
      type: "remote",
      timeout_ms: 2000,
      url: "http://localhost:8000/mcp",
      headers: %{},
      secret_headers: %{}
    }

    register_fn = fn runtime_endpoint ->
      send(self(), {:registered, runtime_endpoint.id})
      :ok
    end

    unregister_fn = fn endpoint_id ->
      send(self(), {:unregistered, endpoint_id})
      :ok
    end

    list_tools_fn = fn endpoint_id, timeout ->
      send(self(), {:listed_tools, endpoint_id, timeout})
      {:ok, %{status: :ok, endpoint: endpoint_id}}
    end

    ensure_client_fn = fn _endpoint_id -> {:error, :no_client} end

    assert {:ok, %{status: :ok, endpoint: :zaq_mcp_test}} =
             Runtime.test_list_tools(endpoint,
               timeout: 1234,
               register_fn: register_fn,
               unregister_fn: unregister_fn,
               ensure_client_fn: ensure_client_fn,
               list_tools_fn: list_tools_fn
             )

    assert_received {:registered, :zaq_mcp_test}
    assert_received {:listed_tools, :zaq_mcp_test, 1234}
    assert_received {:unregistered, :zaq_mcp_test}
  end

  test "test_list_tools catches outer rescue from register and still unregisters" do
    endpoint = %Endpoint{type: "remote", timeout_ms: 2000, url: "http://localhost:8000/mcp"}

    register_fn = fn _runtime_endpoint -> raise "register boom" end

    unregister_fn = fn endpoint_id ->
      send(self(), {:unregistered, endpoint_id})
      :ok
    end

    assert {:error, {:mcp_runtime_exception, _}} =
             Runtime.test_list_tools(endpoint,
               register_fn: register_fn,
               unregister_fn: unregister_fn
             )

    assert_received {:unregistered, :zaq_mcp_test}
  end

  test "test_list_tools handles default list_tools function path" do
    endpoint = %Endpoint{type: "remote", timeout_ms: 1000, url: "http://localhost:8000/mcp"}

    register_fn = fn _runtime_endpoint -> {:ok, :registered} end
    unregister_fn = fn _endpoint_id -> :ok end
    ensure_client_fn = fn _endpoint_id -> {:error, :no_client} end

    assert {:error, _} =
             Runtime.test_list_tools(endpoint,
               register_fn: register_fn,
               unregister_fn: unregister_fn,
               ensure_client_fn: ensure_client_fn
             )
  end

  test "test_list_tools catches non-exit throw from list_tools function" do
    endpoint = %Endpoint{type: "remote", timeout_ms: 1000, url: "http://localhost:8000/mcp"}
    register_fn = fn _runtime_endpoint -> :ok end
    unregister_fn = fn _endpoint_id -> :ok end
    ensure_client_fn = fn _endpoint_id -> {:error, :no_client} end
    list_tools_fn = fn _endpoint_id, _timeout -> throw(:boom) end

    assert {:error, {:mcp_runtime_exit, {:throw, :boom}}} =
             Runtime.test_list_tools(endpoint,
               register_fn: register_fn,
               unregister_fn: unregister_fn,
               ensure_client_fn: ensure_client_fn,
               list_tools_fn: list_tools_fn
             )
  end

  test "test_list_tools retries once when capabilities are not ready" do
    endpoint = %Endpoint{type: "remote", timeout_ms: 2000, url: "http://localhost:8000/mcp"}

    register_fn = fn _runtime_endpoint -> :ok end

    unregister_fn = fn endpoint_id ->
      send(self(), {:unregistered, endpoint_id})
      :ok
    end

    first_error =
      {:error,
       %{
         message: "Internal error",
         status: :error,
         type: :protocol,
         details: MCPError.protocol(:internal_error, %{message: "Server capabilities not set"})
       }}

    list_tools_fn = fn endpoint_id, _timeout ->
      send(self(), {:listed_tools, endpoint_id})

      case Process.get(:listed_once) do
        true ->
          {:ok, %{status: :ok, endpoint: endpoint_id}}

        _ ->
          Process.put(:listed_once, true)
          first_error
      end
    end

    ensure_client_fn = fn _endpoint_id -> {:error, :no_client} end

    assert {:ok, %{status: :ok, endpoint: :zaq_mcp_test}} =
             Runtime.test_list_tools(endpoint,
               register_fn: register_fn,
               unregister_fn: unregister_fn,
               ensure_client_fn: ensure_client_fn,
               list_tools_fn: list_tools_fn,
               retry_sleep_ms: 1
             )

    assert_received {:listed_tools, :zaq_mcp_test}
    assert_received {:listed_tools, :zaq_mcp_test}
    assert_received {:unregistered, :zaq_mcp_test}
  end

  test "test_list_tools retries capability errors reported in alternate shapes" do
    endpoint = %Endpoint{type: "remote", timeout_ms: 2000, url: "http://localhost:8000/mcp"}

    first_errors = [
      {:error,
       %{
         details: %MCPError{
           reason: :internal_error,
           message: "Server capabilities not set",
           data: nil
         }
       }},
      {:error, %{details: %{"message" => "Server capabilities not set"}}}
    ]

    for {first_error, index} <- Enum.with_index(first_errors) do
      test_pid = self()
      process_key = {:listed_once_alt_capability, index}

      list_tools_fn = fn endpoint_id, _timeout ->
        send(test_pid, {:listed_tools, index, endpoint_id})

        case Process.get(process_key) do
          true ->
            {:ok, %{status: :ok, endpoint: endpoint_id}}

          _ ->
            Process.put(process_key, true)
            first_error
        end
      end

      assert {:ok, %{status: :ok, endpoint: :zaq_mcp_test}} =
               Runtime.test_list_tools(endpoint,
                 register_fn: fn _runtime_endpoint -> :ok end,
                 unregister_fn: fn _endpoint_id -> :ok end,
                 ensure_client_fn: fn _endpoint_id -> {:error, :no_client} end,
                 list_tools_fn: list_tools_fn,
                 retry_sleep_ms: 1
               )

      assert_received {:listed_tools, ^index, :zaq_mcp_test}
      assert_received {:listed_tools, ^index, :zaq_mcp_test}
    end
  end

  test "test_list_tools does not retry non-binary capability messages" do
    endpoint = %Endpoint{type: "remote", timeout_ms: 2000, url: "http://localhost:8000/mcp"}
    first_error = {:error, %{details: %{message: nil}}}

    list_tools_fn = fn endpoint_id, _timeout ->
      send(self(), {:listed_tools, endpoint_id})
      first_error
    end

    assert ^first_error =
             Runtime.test_list_tools(endpoint,
               register_fn: fn _runtime_endpoint -> :ok end,
               unregister_fn: fn _endpoint_id -> :ok end,
               ensure_client_fn: fn _endpoint_id -> {:error, :no_client} end,
               list_tools_fn: list_tools_fn,
               retry_sleep_ms: 1
             )

    assert_received {:listed_tools, :zaq_mcp_test}
    refute_received {:listed_tools, :zaq_mcp_test}
  end

  test "build_endpoint ignores undecryptable secret values and keeps plain entries" do
    endpoint = %Endpoint{
      name: "Remote",
      type: "remote",
      status: "enabled",
      timeout_ms: 5000,
      url: "https://example.com/mcp",
      headers: %{"X-App" => "zaq"},
      secret_headers: %{"Authorization" => "enc:test-v1:invalid"}
    }

    assert {:ok, runtime_endpoint} = Runtime.build_endpoint(:remote_test, endpoint)
    assert {:streamable_http, opts} = runtime_endpoint.transport
    assert opts[:headers]["X-App"] == "zaq"
    refute Map.has_key?(opts[:headers], "Authorization")
  end

  test "test_list_tools retries after transient client call exit and returns second error" do
    endpoint = %Endpoint{type: "remote", timeout_ms: 2000, url: "http://localhost:8000/mcp"}

    register_fn = fn _runtime_endpoint -> :ok end

    unregister_fn = fn endpoint_id ->
      send(self(), {:unregistered, endpoint_id})
      :ok
    end

    unauthorized_error =
      {:error,
       %{
         message: "Send Failure",
         status: :error,
         type: :transport,
         details:
           "{:http_error, 401, \"unauthorized: unauthorized: AuthenticateToken authentication failed\\n\"}"
       }}

    list_tools_fn = fn endpoint_id, _timeout ->
      send(self(), {:listed_tools, endpoint_id})

      case Process.get(:listed_once_call_exit) do
        true ->
          unauthorized_error

        _ ->
          Process.put(:listed_once_call_exit, true)
          exit({:shutdown, {GenServer, :call, [:client, {:operation, :list_tools}, 6000]}})
      end
    end

    ensure_client_fn = fn _endpoint_id -> {:error, :no_client} end

    assert ^unauthorized_error =
             Runtime.test_list_tools(endpoint,
               register_fn: register_fn,
               unregister_fn: unregister_fn,
               ensure_client_fn: ensure_client_fn,
               list_tools_fn: list_tools_fn,
               retry_sleep_ms: 1
             )

    assert_received {:listed_tools, :zaq_mcp_test}
    assert_received {:listed_tools, :zaq_mcp_test}
    assert_received {:unregistered, :zaq_mcp_test}
  end

  test "test_list_tools converts raised errors and still unregisters endpoint" do
    endpoint = %Endpoint{type: "remote", timeout_ms: 2000, url: "http://localhost:8000/mcp"}

    register_fn = fn _runtime_endpoint -> :ok end

    unregister_fn = fn endpoint_id ->
      send(self(), {:unregistered, endpoint_id})
      :ok
    end

    list_tools_fn = fn _endpoint_id, _timeout -> raise "boom" end

    ensure_client_fn = fn _endpoint_id -> {:error, :no_client} end

    assert {:error, {:mcp_runtime_exception, _message}} =
             Runtime.test_list_tools(endpoint,
               register_fn: register_fn,
               unregister_fn: unregister_fn,
               ensure_client_fn: ensure_client_fn,
               list_tools_fn: list_tools_fn
             )

    assert_received {:unregistered, :zaq_mcp_test}
  end

  test "test_list_tools clears stale endpoint before registering" do
    endpoint = %Endpoint{type: "remote", timeout_ms: 2000, url: "http://localhost:8000/mcp"}

    register_fn = fn runtime_endpoint ->
      send(self(), {:registered, runtime_endpoint.id})
      :ok
    end

    unregister_fn = fn endpoint_id ->
      send(self(), {:unregistered, endpoint_id})
      {:error, :unknown_endpoint}
    end

    list_tools_fn = fn endpoint_id, _timeout -> {:ok, %{status: :ok, endpoint: endpoint_id}} end

    ensure_client_fn = fn _endpoint_id -> {:error, :no_client} end

    assert {:ok, %{status: :ok, endpoint: :zaq_mcp_test}} =
             Runtime.test_list_tools(endpoint,
               register_fn: register_fn,
               unregister_fn: unregister_fn,
               ensure_client_fn: ensure_client_fn,
               list_tools_fn: list_tools_fn
             )

    assert_received {:unregistered, :zaq_mcp_test}
    assert_received {:registered, :zaq_mcp_test}
  end

  test "test_list_tools returns register errors without calling list tools" do
    endpoint = %Endpoint{type: "remote", timeout_ms: 2000, url: "http://localhost:8000/mcp"}

    register_fn = fn _runtime_endpoint -> {:error, :register_failed} end
    unregister_fn = fn _endpoint_id -> :ok end

    list_tools_fn = fn _endpoint_id, _timeout ->
      send(self(), :listed)
      {:ok, %{status: :ok}}
    end

    assert {:error, :register_failed} =
             Runtime.test_list_tools(endpoint,
               register_fn: register_fn,
               unregister_fn: unregister_fn,
               list_tools_fn: list_tools_fn
             )

    refute_received :listed
  end

  test "test_list_tools catches throw from register function" do
    endpoint = %Endpoint{type: "remote", timeout_ms: 2000, url: "http://localhost:8000/mcp"}

    register_fn = fn _runtime_endpoint -> throw(:register_throw) end
    unregister_fn = fn _endpoint_id -> :ok end

    assert {:error, {:mcp_runtime_exit, {:throw, :register_throw}}} =
             Runtime.test_list_tools(endpoint,
               register_fn: register_fn,
               unregister_fn: unregister_fn
             )
  end

  test "test_list_tools handles transport down reason from monitored client" do
    endpoint = %Endpoint{type: "remote", timeout_ms: 2000, url: "http://localhost:8000/mcp"}

    client =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    list_tools_fn = fn _endpoint_id, _timeout ->
      send(client, :stop)
      Process.sleep(10)
      exit({:shutdown, {GenServer, :call, [:client, {:operation, :list_tools}, 6000]}})
    end

    ensure_client_fn = fn _endpoint_id -> {:ok, :endpoint, %{client: client}} end
    register_fn = fn _runtime_endpoint -> :ok end
    unregister_fn = fn _endpoint_id -> :ok end

    assert {:error,
            %{type: :transport, message: "MCP client transport failure", details: :normal}} =
             Runtime.test_list_tools(endpoint,
               register_fn: register_fn,
               unregister_fn: unregister_fn,
               ensure_client_fn: ensure_client_fn,
               list_tools_fn: list_tools_fn,
               retry_sleep_ms: 1
             )
  end

  test "test_list_tools returns call exit when monitored client stays alive" do
    endpoint = %Endpoint{type: "remote", timeout_ms: 2000, url: "http://localhost:8000/mcp"}
    client = spawn(fn -> Process.sleep(200) end)

    list_tools_fn = fn _endpoint_id, _timeout ->
      exit({:shutdown, {GenServer, :call, [:client, {:operation, :list_tools}, 6000]}})
    end

    ensure_client_fn = fn _endpoint_id -> {:ok, :endpoint, %{client: client}} end
    register_fn = fn _runtime_endpoint -> :ok end
    unregister_fn = fn _endpoint_id -> :ok end

    assert {:error, {:mcp_runtime_call_exit, _}} =
             Runtime.test_list_tools(endpoint,
               register_fn: register_fn,
               unregister_fn: unregister_fn,
               ensure_client_fn: ensure_client_fn,
               list_tools_fn: list_tools_fn,
               retry_sleep_ms: 1
             )
  end

  test "test_list_tools with non-pid ensure_client name still calls list tools" do
    endpoint = %Endpoint{type: "remote", timeout_ms: 2000, url: "http://localhost:8000/mcp"}
    register_fn = fn _runtime_endpoint -> :ok end
    unregister_fn = fn _endpoint_id -> :ok end

    list_tools_fn = fn endpoint_id, _timeout -> {:ok, %{status: :ok, endpoint: endpoint_id}} end

    assert {:ok, %{status: :ok, endpoint: :zaq_mcp_test}} =
             Runtime.test_list_tools(endpoint,
               register_fn: register_fn,
               unregister_fn: unregister_fn,
               ensure_client_fn: fn _ -> {:ok, :endpoint, %{client: :unknown_name}} end,
               list_tools_fn: list_tools_fn
             )

    assert {:error, {:mcp_runtime_exception, _}} =
             Runtime.test_list_tools(endpoint,
               register_fn: register_fn,
               unregister_fn: unregister_fn,
               ensure_client_fn: fn _ ->
                 {:ok, :endpoint, %{client: {:via, Registry, {:x, :y}}}}
               end,
               list_tools_fn: list_tools_fn
             )

    assert {:ok, %{status: :ok, endpoint: :zaq_mcp_test}} =
             Runtime.test_list_tools(endpoint,
               register_fn: register_fn,
               unregister_fn: unregister_fn,
               ensure_client_fn: fn _ -> {:ok, :endpoint, %{client: 123}} end,
               list_tools_fn: list_tools_fn
             )
  end

  test "test_list_tools succeeds when unregister raises" do
    endpoint = %Endpoint{type: "remote", timeout_ms: 2000, url: "http://localhost:8000/mcp"}

    unregister_fn = fn _endpoint_id -> raise "unregister failed" end
    register_fn = fn _runtime_endpoint -> :ok end
    ensure_client_fn = fn _endpoint_id -> {:error, :no_client} end
    list_tools_fn = fn endpoint_id, _timeout -> {:ok, %{status: :ok, endpoint: endpoint_id}} end

    assert {:ok, %{status: :ok, endpoint: :zaq_mcp_test}} =
             Runtime.test_list_tools(endpoint,
               register_fn: register_fn,
               unregister_fn: unregister_fn,
               ensure_client_fn: ensure_client_fn,
               list_tools_fn: list_tools_fn
             )
  end

  test "test_list_tools ignores thrown unregister function" do
    endpoint = %Endpoint{type: "remote", timeout_ms: 2000, url: "http://localhost:8000/mcp"}
    register_fn = fn _runtime_endpoint -> :ok end
    ensure_client_fn = fn _endpoint_id -> {:error, :no_client} end
    list_tools_fn = fn endpoint_id, _timeout -> {:ok, %{status: :ok, endpoint: endpoint_id}} end
    unregister_fn = fn _endpoint_id -> throw(:unregister_throw) end

    assert {:ok, %{status: :ok, endpoint: :zaq_mcp_test}} =
             Runtime.test_list_tools(endpoint,
               register_fn: register_fn,
               unregister_fn: unregister_fn,
               ensure_client_fn: ensure_client_fn,
               list_tools_fn: list_tools_fn
             )
  end
end
