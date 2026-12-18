defmodule Zaq.Agent.ServerManagerTest do
  use Zaq.DataCase, async: false
  use ExUnitProperties

  import Zaq.SystemConfigFixtures
  import ExUnit.CaptureLog

  alias Jido.AI.Context, as: AIContext
  alias Zaq.Accounts.Person
  alias Zaq.Agent
  alias Zaq.Agent.ConfiguredAgent
  alias Zaq.Agent.Factory
  alias Zaq.Agent.HistoryLifecycle
  alias Zaq.Agent.InputPrompt
  alias Zaq.Agent.MCP
  alias Zaq.Agent.ServerManager
  alias Zaq.Engine.Connect
  alias Zaq.Engine.Connect.ResolvedCredential
  alias Zaq.Event
  alias Zaq.TestSupport.OpenAIStub

  @execution_actor %{kind: :system, subject: "server-manager-test"}

  @tag :execution_identity
  test "missing and invalid actors reject public and raw legacy calls without state changes" do
    config = valid_configured_agent(System.unique_integer([:positive]))
    scope = "identity-rejection:#{config.id}"
    before = :sys.get_state(ServerManager)

    assert {:error, :missing_execution_actor} = ServerManager.ensure_server(config, scope)
    assert {:error, :missing_execution_actor} = ServerManager.ensure_server(config, scope, nil)

    for message <- [{:ensure_server, config, scope}, {:ensure_server, config, scope, nil}] do
      assert {:error, :missing_execution_actor} = GenServer.call(ServerManager, message)
    end

    for {actor, reason} <- [
          {nil, :missing_execution_actor},
          {%{}, :invalid_execution_actor},
          {%{person: %{id: 1}, person_id: 2}, :invalid_execution_actor}
        ] do
      assert {:error, ^reason} = ServerManager.ensure_server(config, scope, nil, actor: actor)
    end

    assert :sys.get_state(ServerManager) == before
    assert Jido.AgentServer.whereis(Jido.registry_name(Zaq.Agent.Jido), scope) == nil
  end

  @tag :execution_identity
  test "opaque scope binds the explicit Person and preserves binding through reuse and refresh" do
    config = valid_configured_agent(System.unique_integer([:positive]))
    scope = "identity:#{config.id}:scope:web:person:999"
    actor = %{person: %{id: 42, full_name: "Original", team_ids: [3]}, name: "Origin"}
    history_binding = %{conversation_id: Ecto.UUID.generate()}
    context = AIContext.new() |> AIContext.append_user("Initial history")

    {:ok, ref} =
      ServerManager.ensure_server(config, scope, context,
        actor: actor,
        history_binding: history_binding
      )

    on_exit(fn -> ServerManager.stop_server(config, scope) end)
    pid = GenServer.whereis(ref)
    {:ok, initial} = Jido.AgentServer.status(ref)
    assert initial.raw_state.execution_actor == actor
    assert initial.raw_state.history_binding == history_binding
    assert initial.raw_state.runtime_config.execution_actor == actor
    assert initial.raw_state.runtime_config.tool_context.actor == actor
    assert initial.raw_state.tool_context.actor == actor
    assert initial.raw_state.tool_context.configured_agent_id == config.id
    assert initial.raw_state.tool_context.opaque_alias_scope == scope
    assert initial.raw_state.context == context

    updated_actor = put_in(actor, [:person, :full_name], "Updated")

    assert {:ok, ^ref} =
             ServerManager.ensure_server(config, scope, nil,
               actor: updated_actor,
               history_binding: history_binding
             )

    assert {:error, :history_binding_mismatch} =
             ServerManager.ensure_server(config, scope, nil,
               actor: updated_actor,
               history_binding: %{conversation_id: Ecto.UUID.generate()}
             )

    assert GenServer.whereis(ref) == pid
    assert {:ok, _} = ServerManager.sync_runtime(%{config | job: "Refreshed"})
    {:ok, refreshed} = Jido.AgentServer.status(ref)
    assert refreshed.raw_state.execution_actor == actor
    assert refreshed.raw_state.context == context

    changed = %{config | model_max_context_tokens: 6000}
    before = :sys.get_state(ServerManager)

    assert {:error, :execution_actor_mismatch} =
             ServerManager.ensure_server(changed, scope, nil,
               actor: %{person: %{id: 43}},
               history_binding: history_binding
             )

    assert :sys.get_state(ServerManager) == before
    assert GenServer.whereis(ref) == pid

    assert {:ok, ^ref} =
             ServerManager.ensure_server(changed, scope, context,
               actor: updated_actor,
               history_binding: history_binding
             )

    refute GenServer.whereis(ref) == pid
    {:ok, replaced} = Jido.AgentServer.status(ref)
    assert replaced.raw_state.execution_actor == updated_actor
    assert replaced.raw_state.context == context

    replacement_pid = GenServer.whereis(ref)
    assert :ok = ServerManager.stop_server_if_current(changed, scope, pid)
    assert GenServer.whereis(ref) == replacement_pid
  end

  @tag :execution_identity
  test "untracked runtime must prove its immutable actor rather than request tool context" do
    config = valid_configured_agent(System.unique_integer([:positive]))
    scope = "untracked:#{config.id}"
    registry = Jido.registry_name(Zaq.Agent.Jido)

    pid =
      start_supervised!(
        {Jido.AgentServer,
         agent: Factory,
         jido: Zaq.Agent.Jido,
         registry: registry,
         id: scope,
         initial_state: %{tool_context: %{actor: @execution_actor}}}
      )

    assert {:error, :missing_execution_actor} =
             ServerManager.ensure_server(config, scope, nil, actor: @execution_actor)

    assert Jido.AgentServer.whereis(registry, scope) == pid
  end

  test "a draining server is fenced against warm reuse" do
    config = valid_configured_agent(System.unique_integer([:positive]))
    scope = "draining-reuse:#{config.id}"
    assert {:ok, ref} = ServerManager.ensure_server(config, scope, nil, actor: @execution_actor)
    pid = GenServer.whereis(ref)

    :sys.replace_state(ServerManager, fn state ->
      put_in(state, [:draining, scope], make_ref())
    end)

    assert {:error, :server_draining} =
             ServerManager.ensure_server(config, scope, nil, actor: @execution_actor)

    assert GenServer.whereis(ref) == pid

    :sys.replace_state(ServerManager, fn state ->
      update_in(state, [:draining], &Map.delete(&1, scope))
    end)

    assert :ok = ServerManager.stop_server(config, scope)
  end

  property "duplicate and reordered personal notifications never invalidate another Person" do
    target = %{"credential_id" => 10, "owner_type" => "person", "owner_id" => 1}

    irrelevant = [
      %{"credential_id" => 10, "owner_type" => "person", "owner_id" => 3},
      %{"credential_id" => 99, "owner_type" => nil, "owner_id" => nil}
    ]

    check all(
            before_target <- list_of(member_of(irrelevant), max_length: 8),
            after_target <- list_of(member_of([target | irrelevant]), max_length: 8)
          ) do
      state = %{
        fingerprints: %{"target" => "a", "other" => "b"},
        agent_servers: %{1 => MapSet.new(["target", "other"])},
        server_to_agent: %{"target" => 1, "other" => 1},
        runtime_bindings: %{},
        credential_dependencies: %{
          "target" => %{
            credential_id: 10,
            effective_person_id: 1,
            grant_id: 11,
            expires_at: nil
          },
          "other" => %{
            credential_id: 10,
            effective_person_id: 2,
            grant_id: 12,
            expires_at: nil
          }
        },
        draining: %{},
        monitors: %{}
      }

      final_state =
        Enum.reduce(before_target ++ [target] ++ after_target, state, fn event, acc ->
          {:reply, :ok, next} =
            ServerManager.handle_call({:invalidate_credential, event}, self(), acc)

          next
        end)

      refute Map.has_key?(final_state.credential_dependencies, "target")
      assert final_state.credential_dependencies["other"].effective_person_id == 2
      assert final_state.agent_servers[1] == MapSet.new(["other"])
    end
  end

  @tag :execution_identity
  test "warm non-Person bindings reject changed subjects, categories and Person identities" do
    config = valid_configured_agent(System.unique_integer([:positive]))
    scope = "nonperson-binding:#{config.id}"
    actor = %{kind: :anonymous, subject: "session-a"}
    assert {:ok, ref} = ServerManager.ensure_server(config, scope, nil, actor: actor)
    on_exit(fn -> ServerManager.stop_server(config, scope) end)
    pid = GenServer.whereis(ref)

    for other <- [
          %{kind: :anonymous, subject: "session-b"},
          %{kind: :system, subject: "session-a"},
          %{person: %{id: 42}}
        ] do
      assert {:error, :execution_actor_mismatch} =
               ServerManager.ensure_server(config, scope, nil, actor: other)

      assert GenServer.whereis(ref) == pid
    end

    assert {:error, :missing_execution_actor} = ServerManager.ensure_server(config, scope)

    assert {:error, :invalid_execution_actor} =
             ServerManager.ensure_server(config, scope, nil, actor: %{})

    assert {:ok, status} = Jido.AgentServer.status(ref)
    assert status.raw_state.execution_actor == actor

    assert {:ok, ^ref} =
             ServerManager.ensure_server(config, scope, nil,
               actor: %{"kind" => "anonymous", "subject" => "session-a", "name" => "Updated"}
             )
  end

  defmodule StubRuntimeSync do
    def sync_agent_runtime(agent, server_ref, opts \\ []) do
      notify_pid = Keyword.get(opts, :notify_pid)

      if is_pid(notify_pid) do
        send(
          notify_pid,
          {:runtime_sync_hydrate_called, agent.id, agent.enabled_mcp_endpoint_ids, server_ref}
        )
      end

      {:ok,
       %{
         tools: %{added_tools: [], removed_tools: [], add_results: [], remove_results: []},
         mcp: %{synced_endpoint_ids: [], skipped_endpoint_ids: [], warnings: [], results: []}
       }}
    end
  end

  defmodule StubRuntimeSyncWarn do
    def sync_agent_runtime(_agent, _server_ref, _opts \\ []) do
      {:ok,
       %{
         tools: %{added_tools: [], removed_tools: [], add_results: [], remove_results: []},
         mcp: %{
           synced_endpoint_ids: [],
           skipped_endpoint_ids: [],
           warnings: ["warn"],
           results: []
         }
       }}
    end
  end

  defmodule StubRuntimeSyncUnexpected do
    def sync_agent_runtime(_agent, _server_ref, _opts \\ []), do: {:ok, %{unexpected: true}}
  end

  defmodule HistoricalAttachmentAction do
    alias Zaq.Materialization.Handle

    def schema do
      Zoi.object(%{
        materialization_handle: Handle.zoi_type()
      })
    end
  end

  defmodule StubRuntimeSyncError do
    def sync_agent_runtime(_agent, _server_ref, _opts \\ []), do: {:error, :runtime_sync_failed}
  end

  defmodule BlockingNodeRouter do
    def dispatch(%Event{} = event) do
      test_pid = Process.whereis(:server_manager_credential_resolution_test)
      send(test_pid, {:credential_resolution_blocked, self(), event})

      response =
        receive do
          {:release_credential_resolution, response} -> response
        end

      %{event | response: response}
    end
  end

  defmodule FakeDynamicSupervisor do
    use GenServer

    def start_link(opts) do
      GenServer.start_link(__MODULE__, opts, name: Zaq.Agent.AgentServerSupervisor)
    end

    def init(opts), do: {:ok, opts}

    def start_child(supervisor, spec), do: GenServer.call(supervisor, {:start_child, spec})
    def terminate_child(supervisor, pid), do: GenServer.call(supervisor, {:terminate_child, pid})

    def handle_call({operation, value}, _from, state)
        when operation in [:start_child, :terminate_child] do
      send(state[:notify_pid], {operation, value})
      {:reply, state[String.to_atom("#{operation}_response")], state}
    end

    def handle_call(:which_children, _from, state) do
      {:reply, state[:which_children_response], state}
    end
  end

  defmodule RaisingStrategyAgent do
    def strategy_snapshot(_agent), do: raise("status snapshot failed")
  end

  test "ensure_server returns a resolvable server reference" do
    credential =
      ai_credential_fixture(%{
        name: "OpenAI Credential #{System.unique_integer([:positive, :monotonic])}",
        provider: "openai",
        endpoint: "https://api.openai.com/v1",
        api_key: "x"
      })

    {:ok, configured_agent} =
      Agent.create_agent(%{
        name: "Server Ref Agent #{System.unique_integer([:positive])}",
        description: "",
        job: "You are a test agent",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    assert {:ok, server_ref} =
             ServerManager.ensure_server(
               configured_agent,
               "configured_agent_#{configured_agent.id}",
               nil,
               actor: @execution_actor
             )

    refute is_binary(server_ref)

    assert {:via, Registry, {registry, key}} = server_ref
    assert registry == Jido.registry_name(Zaq.Agent.Jido)
    assert key == Agent.agent_server_id(configured_agent.id)

    assert {:ok, status} = Jido.AgentServer.status(server_ref)

    assert %{provider: :openai, id: "gpt-4.1-mini", base_url: "https://api.openai.com/v1"} =
             status.raw_state.model

    assert status.raw_state.runtime_config.system_prompt ==
             "You are a test agent\n\n" <> InputPrompt.system_instruction()

    assert status.raw_state.tool_context.opaque_alias_scope ==
             "configured_agent_#{configured_agent.id}"
  end

  test "cold startup resolves one Person grant, tracks its identity, and warm reuse does not resolve again" do
    person = Repo.insert!(Person.changeset(%Person{}, %{full_name: "Runtime Person"}))

    credential =
      ai_credential_fixture(%{
        name: "Person Runtime #{System.unique_integer([:positive, :monotonic])}",
        provider: "openai",
        endpoint: "https://api.openai.com/v1",
        api_key: "legacy-key"
      })

    connect_credential = Connect.get_credential!(credential.connect_credential_id)

    assert {:ok, connect_credential} =
             Connect.update_credential(connect_credential, %{
               personal_credential_policy: :optional
             })

    assert {:ok, personal_grant} =
             Connect.replace_credential_grant(
               connect_credential,
               {:person, person.id},
               %{api_key: "person-key"}
             )

    {:ok, configured_agent} =
      Agent.create_agent(%{
        name: "Person Runtime Agent #{System.unique_integer([:positive])}",
        job: "Test",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    scope = "person-runtime:#{configured_agent.id}:#{person.id}"
    actor = %{person: %{id: person.id}}
    assert {:ok, ref} = ServerManager.ensure_server(configured_agent, scope, nil, actor: actor)
    on_exit(fn -> ServerManager.stop_server(configured_agent, scope) end)

    assert :sys.get_state(ServerManager).credential_dependencies[scope] == %{
             credential_id: connect_credential.id,
             effective_person_id: person.id,
             grant_id: personal_grant.grant_id,
             owner_type: "person",
             expires_at: nil
           }

    assert ServerManager.credential_dependency(scope).owner_type == "person"

    assert {:ok, status} = Jido.AgentServer.status(ref)
    assert status.raw_state.runtime_config.llm_opts[:api_key] == "person-key"

    assert {:ok, _} =
             Connect.replace_credential_grant(
               connect_credential,
               {:person, person.id},
               %{api_key: "replacement-key"}
             )

    pid = GenServer.whereis(ref)
    assert {:ok, ^ref} = ServerManager.ensure_server(configured_agent, scope, nil, actor: actor)
    assert GenServer.whereis(ref) == pid
    assert {:ok, warm_status} = Jido.AgentServer.status(ref)
    assert warm_status.raw_state.runtime_config.llm_opts[:api_key] == "person-key"

    monitor_ref = Process.monitor(pid)

    assert :ok =
             ServerManager.invalidate_credential(%{
               "credential_id" => connect_credential.id,
               "owner_type" => "person",
               "owner_id" => person.id
             })

    assert_receive {:DOWN, ^monitor_ref, :process, ^pid, _reason}, 1_000
    assert GenServer.whereis(ref) == nil

    assert {:ok, ^ref} = ServerManager.ensure_server(configured_agent, scope, nil, actor: actor)
    refute GenServer.whereis(ref) == pid
    assert {:ok, recreated_status} = Jido.AgentServer.status(ref)
    assert recreated_status.raw_state.runtime_config.llm_opts[:api_key] == "replacement-key"
  end

  test "a Person credential mutation stops only that Person's matching runtime" do
    people =
      for name <- ["Selective grant owner", "Unaffected grant owner"] do
        Repo.insert!(Person.changeset(%Person{}, %{full_name: name}))
      end

    credential =
      ai_credential_fixture(%{
        name: "Selective grant #{System.unique_integer([:positive, :monotonic])}",
        provider: "openai",
        endpoint: "https://api.openai.com/v1",
        api_key: "legacy-key"
      })

    connect_credential = Connect.get_credential!(credential.connect_credential_id)

    assert {:ok, _connect_credential} =
             Connect.update_credential(connect_credential, %{
               personal_credential_policy: :optional
             })

    for person <- people do
      assert {:ok, _grant} =
               Connect.replace_credential_grant(
                 connect_credential,
                 {:person, person.id},
                 %{api_key: "person-#{person.id}-key"}
               )
    end

    {:ok, agent} =
      Agent.create_agent(%{
        name: "Selective grant agent #{System.unique_integer([:positive])}",
        job: "Test",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    [target, unaffected] = people

    target_scope = "selective-grant:#{agent.id}:#{target.id}"
    unaffected_scope = "selective-grant:#{agent.id}:#{unaffected.id}"
    target_actor = %{person: %{id: target.id}}
    unaffected_actor = %{person: %{id: unaffected.id}}

    assert {:ok, target_ref} =
             ServerManager.ensure_server(agent, target_scope, nil, actor: target_actor)

    assert {:ok, unaffected_ref} =
             ServerManager.ensure_server(agent, unaffected_scope, nil, actor: unaffected_actor)

    target_pid = GenServer.whereis(target_ref)
    unaffected_pid = GenServer.whereis(unaffected_ref)
    target_monitor = Process.monitor(target_pid)

    assert :ok =
             ServerManager.invalidate_credential(%{
               "credential_id" => connect_credential.id,
               "owner_type" => "person",
               "owner_id" => target.id
             })

    assert_receive {:DOWN, ^target_monitor, :process, ^target_pid, _}, 1_000
    assert GenServer.whereis(unaffected_ref) == unaffected_pid
    assert Process.alive?(unaffected_pid)
    assert :ok = ServerManager.stop_server(agent, unaffected_scope)
  end

  test "invalidation queued during synchronous startup runs after dependency registration" do
    Process.register(self(), :server_manager_credential_resolution_test)

    credential =
      ai_credential_fixture(%{
        name: "Ordered Startup #{System.unique_integer([:positive, :monotonic])}",
        provider: "openai",
        endpoint: "https://api.openai.com/v1",
        api_key: "global-key"
      })

    configured_agent = %ConfiguredAgent{
      id: System.unique_integer([:positive]),
      name: "Ordered Startup Agent",
      job: "Test",
      model: "gpt-4.1-mini",
      credential_id: credential.id,
      credential: credential,
      strategy: "react",
      enabled_tool_keys: [],
      conversation_enabled: false,
      active: true,
      advanced_options: %{}
    }

    scope = "ordered-startup:#{configured_agent.id}"

    ensure_task =
      Task.async(fn ->
        ServerManager.ensure_server(configured_agent, scope, nil,
          actor: @execution_actor,
          node_router_module: BlockingNodeRouter
        )
      end)

    assert_receive {:credential_resolution_blocked, manager_pid, event}, 1_000
    assert event.request == %{credential_id: credential.id}
    assert event.next_hop.destination == :engine
    assert event.opts[:action] == :resolve_ai_runtime_credential
    assert event.opts[:confidential] == true

    invalidation_task =
      Task.async(fn ->
        ServerManager.invalidate_credential(%{
          "credential_id" => credential.connect_credential_id,
          "owner_type" => "org",
          "owner_id" => nil
        })
      end)

    assert Task.yield(invalidation_task, 20) == nil

    resolved = %ResolvedCredential{
      credential_id: credential.connect_credential_id,
      grant_id: 99,
      owner_type: "org",
      owner_id: nil,
      auth_kind: "api_key",
      request_format: "bearer",
      authentication: %{api_key: "resolved-key"}
    }

    response =
      {:ok,
       %{
         credential: %{
           id: credential.id,
           provider: credential.provider,
           endpoint: credential.endpoint,
           metadata: credential.metadata,
           sovereign: credential.sovereign,
           connect_credential_id: credential.connect_credential_id
         },
         resolved_credential: resolved
       }}

    send(manager_pid, {:release_credential_resolution, response})

    assert {:ok, ref} = Task.await(ensure_task, 1_000)
    assert :ok = Task.await(invalidation_task, 1_000)
    assert GenServer.whereis(ref) == nil
    refute Map.has_key?(:sys.get_state(ServerManager).credential_dependencies, scope)
  end

  test "ensure_server supports catalog-only provider via openai runtime fallback" do
    credential =
      ai_credential_fixture(%{
        name: "Novita Credential #{System.unique_integer([:positive, :monotonic])}",
        provider: "novita_ai",
        endpoint: "https://api.novita.ai/openai/v1",
        api_key: "x"
      })

    {:ok, configured_agent} =
      Agent.create_agent(%{
        name: "Server Ref Novita Agent #{System.unique_integer([:positive])}",
        description: "",
        job: "You are a test agent",
        model: "deepseek/deepseek-r1-0528",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    assert {:ok, server_ref} =
             ServerManager.ensure_server(
               configured_agent,
               "configured_agent_#{configured_agent.id}",
               nil,
               actor: @execution_actor
             )

    assert {:via, Registry, {_registry, _key}} = server_ref

    assert {:ok, status} = Jido.AgentServer.status(server_ref)

    assert status.raw_state.model == %{
             provider: :openai,
             id: "deepseek/deepseek-r1-0528",
             base_url: "https://api.novita.ai/openai/v1"
           }
  end

  test "ensure_server is idempotent for unchanged agent config" do
    credential =
      ai_credential_fixture(%{
        name: "OpenAI Credential #{System.unique_integer([:positive, :monotonic])}",
        provider: "openai",
        endpoint: "https://api.openai.com/v1",
        api_key: "x"
      })

    {:ok, configured_agent} =
      Agent.create_agent(%{
        name: "Server Idempotent Agent #{System.unique_integer([:positive])}",
        description: "",
        job: "You are idempotent",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    assert {:ok, server_ref_1} =
             ServerManager.ensure_server(
               configured_agent,
               "configured_agent_#{configured_agent.id}",
               nil,
               actor: @execution_actor
             )

    assert {:ok, server_ref_2} =
             ServerManager.ensure_server(
               configured_agent,
               "configured_agent_#{configured_agent.id}",
               nil,
               actor: @execution_actor
             )

    assert server_ref_1 == server_ref_2

    assert {:via, Registry, {registry, key}} = server_ref_1
    pid_1 = Jido.AgentServer.whereis(registry, key)
    pid_2 = Jido.AgentServer.whereis(registry, key)

    assert is_pid(pid_1)
    assert pid_1 == pid_2
  end

  test "ensure_server restarts when agent fingerprint changes" do
    credential =
      ai_credential_fixture(%{
        name: "OpenAI Credential #{System.unique_integer([:positive, :monotonic])}",
        provider: "openai",
        endpoint: "https://api.openai.com/v1",
        api_key: "x"
      })

    {:ok, configured_agent} =
      Agent.create_agent(%{
        name: "Server Restart Agent #{System.unique_integer([:positive])}",
        description: "",
        job: "Prompt v1",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    assert {:ok, {:via, Registry, {registry, key}}} =
             ServerManager.ensure_server(
               configured_agent,
               "configured_agent_#{configured_agent.id}",
               nil,
               actor: @execution_actor
             )

    pid_before = Jido.AgentServer.whereis(registry, key)
    assert is_pid(pid_before)

    {:ok, updated_agent} =
      Agent.update_agent(configured_agent, %{
        job: "Prompt v2",
        advanced_options: %{"temperature" => 0.1}
      })

    assert {:ok, _server_ref} =
             ServerManager.ensure_server(
               updated_agent,
               "configured_agent_#{updated_agent.id}",
               nil,
               actor: @execution_actor
             )

    pid_after = Jido.AgentServer.whereis(registry, key)

    assert is_pid(pid_after)
    refute pid_before == pid_after
  end

  test "ensure_server does not restart when only job changes" do
    credential =
      ai_credential_fixture(%{
        name: "OpenAI Credential #{System.unique_integer([:positive, :monotonic])}",
        provider: "openai",
        endpoint: "https://api.openai.com/v1",
        api_key: "x"
      })

    {:ok, configured_agent} =
      Agent.create_agent(%{
        name: "Server Job Hot Patch Agent #{System.unique_integer([:positive])}",
        description: "",
        job: "Prompt v1",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    assert {:ok, {:via, Registry, {registry, key}}} =
             ServerManager.ensure_server(
               configured_agent,
               "configured_agent_#{configured_agent.id}",
               nil,
               actor: @execution_actor
             )

    pid_before = Jido.AgentServer.whereis(registry, key)
    assert is_pid(pid_before)

    {:ok, updated_agent} = Agent.update_agent(configured_agent, %{job: "Prompt v2"})

    assert {:ok, _server_ref} =
             ServerManager.ensure_server(
               updated_agent,
               "configured_agent_#{updated_agent.id}",
               nil,
               actor: @execution_actor
             )

    pid_after = Jido.AgentServer.whereis(registry, key)
    assert is_pid(pid_after)
    assert pid_before == pid_after
  end

  test "ensure_server does not restart when only enabled_tool_keys changes" do
    credential =
      ai_credential_fixture(%{
        name: "OpenAI Credential #{System.unique_integer([:positive, :monotonic])}",
        provider: "openai",
        endpoint: "https://api.openai.com/v1",
        api_key: "x"
      })

    {:ok, configured_agent} =
      Agent.create_agent(%{
        name: "Server Tools Hot Patch Agent #{System.unique_integer([:positive])}",
        description: "",
        job: "Prompt",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    assert {:ok, {:via, Registry, {registry, key}}} =
             ServerManager.ensure_server(
               configured_agent,
               "configured_agent_#{configured_agent.id}",
               nil,
               actor: @execution_actor
             )

    pid_before = Jido.AgentServer.whereis(registry, key)
    assert is_pid(pid_before)

    {:ok, updated_agent} =
      Agent.update_agent(configured_agent, %{
        enabled_tool_keys: ["answering.knowledge_base_overview"]
      })

    assert {:ok, _server_ref} =
             ServerManager.ensure_server(
               updated_agent,
               "configured_agent_#{updated_agent.id}",
               nil,
               actor: @execution_actor
             )

    pid_after = Jido.AgentServer.whereis(registry, key)
    assert is_pid(pid_after)
    assert pid_before == pid_after
  end

  test "ensure_server does not restart when only conversation_enabled changes" do
    credential =
      ai_credential_fixture(%{
        name: "OpenAI Credential #{System.unique_integer([:positive, :monotonic])}",
        provider: "openai",
        endpoint: "https://api.openai.com/v1",
        api_key: "x"
      })

    {:ok, configured_agent} =
      Agent.create_agent(%{
        name: "Server Conversation Flag Agent #{System.unique_integer([:positive])}",
        description: "",
        job: "Prompt",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    assert {:ok, {:via, Registry, {registry, key}}} =
             ServerManager.ensure_server(
               configured_agent,
               "configured_agent_#{configured_agent.id}",
               nil,
               actor: @execution_actor
             )

    pid_before = Jido.AgentServer.whereis(registry, key)
    assert is_pid(pid_before)

    {:ok, updated_agent} = Agent.update_agent(configured_agent, %{conversation_enabled: true})

    assert {:ok, _server_ref} =
             ServerManager.ensure_server(
               updated_agent,
               "configured_agent_#{updated_agent.id}",
               nil,
               actor: @execution_actor
             )

    pid_after = Jido.AgentServer.whereis(registry, key)
    assert is_pid(pid_after)
    assert pid_before == pid_after
  end

  test "ensure_server restarts when idle_time_seconds changes" do
    credential =
      ai_credential_fixture(%{
        name: "OpenAI Credential #{System.unique_integer([:positive, :monotonic])}",
        provider: "openai",
        endpoint: "https://api.openai.com/v1",
        api_key: "x"
      })

    {:ok, configured_agent} =
      Agent.create_agent(%{
        name: "Server Idle Restart Agent #{System.unique_integer([:positive])}",
        description: "",
        job: "Prompt",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        idle_time_seconds: 1800,
        active: true,
        advanced_options: %{}
      })

    assert {:ok, {:via, Registry, {registry, key}}} =
             ServerManager.ensure_server(
               configured_agent,
               "configured_agent_#{configured_agent.id}",
               nil,
               actor: @execution_actor
             )

    pid_before = Jido.AgentServer.whereis(registry, key)
    assert is_pid(pid_before)

    {:ok, updated_agent} = Agent.update_agent(configured_agent, %{idle_time_seconds: 900})

    assert {:ok, _server_ref} =
             ServerManager.ensure_server(
               updated_agent,
               "configured_agent_#{updated_agent.id}",
               nil,
               actor: @execution_actor
             )

    pid_after = Jido.AgentServer.whereis(registry, key)

    assert is_pid(pid_after)
    refute pid_before == pid_after
  end

  test "ensure_server does not restart when only max_iterations changes" do
    credential =
      ai_credential_fixture(%{
        name: "OpenAI Credential #{System.unique_integer([:positive, :monotonic])}",
        provider: "openai",
        endpoint: "https://api.openai.com/v1",
        api_key: "x"
      })

    {:ok, configured_agent} =
      Agent.create_agent(%{
        name: "Server Iteration Restart Agent #{System.unique_integer([:positive])}",
        description: "",
        job: "Prompt",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        max_iterations: 10,
        active: true,
        advanced_options: %{}
      })

    assert {:ok, {:via, Registry, {registry, key}}} =
             ServerManager.ensure_server(
               configured_agent,
               "configured_agent_#{configured_agent.id}",
               nil,
               actor: @execution_actor
             )

    pid_before = Jido.AgentServer.whereis(registry, key)
    assert is_pid(pid_before)

    {:ok, updated_agent} = Agent.update_agent(configured_agent, %{max_iterations: 2})

    assert {:ok, _server_ref} =
             ServerManager.ensure_server(
               updated_agent,
               "configured_agent_#{updated_agent.id}",
               nil,
               actor: @execution_actor
             )

    pid_after = Jido.AgentServer.whereis(registry, key)

    assert is_pid(pid_after)
    assert pid_before == pid_after
  end

  test "ensure_server restarts when model_max_context_tokens changes" do
    credential =
      ai_credential_fixture(%{
        name: "OpenAI Credential #{System.unique_integer([:positive, :monotonic])}",
        provider: "openai",
        endpoint: "https://api.openai.com/v1",
        api_key: "x"
      })

    {:ok, configured_agent} =
      Agent.create_agent(%{
        name: "Server Context Restart Agent #{System.unique_integer([:positive])}",
        description: "",
        job: "Prompt",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        model_max_context_tokens: 5000,
        active: true,
        advanced_options: %{}
      })

    assert {:ok, {:via, Registry, {registry, key}}} =
             ServerManager.ensure_server(
               configured_agent,
               "configured_agent_#{configured_agent.id}",
               nil,
               actor: @execution_actor
             )

    pid_before = Jido.AgentServer.whereis(registry, key)
    assert is_pid(pid_before)

    {:ok, updated_agent} = Agent.update_agent(configured_agent, %{model_max_context_tokens: 4500})

    assert {:ok, _server_ref} =
             ServerManager.ensure_server(
               updated_agent,
               "configured_agent_#{updated_agent.id}",
               nil,
               actor: @execution_actor
             )

    pid_after = Jido.AgentServer.whereis(registry, key)

    assert is_pid(pid_after)
    refute pid_before == pid_after
  end

  test "ensure_server refreshes cached generation_max_tokens" do
    assert_budget_option_refresh(%{
      provider: "openai",
      endpoint: "https://api.openai.com/v1",
      model: "gpt-4.1-mini",
      field: :generation_max_tokens,
      initial_value: 4_096,
      updated_value: 6_144,
      expected_option: :max_tokens,
      initial_option: 4_096,
      updated_option: 6_144
    })
  end

  test "ensure_server refreshes cached reasoning_effort" do
    assert_budget_option_refresh(%{
      provider: "openai",
      endpoint: "https://api.openai.com/v1",
      model: "gpt-6.2-sol",
      field: :reasoning_effort,
      initial_value: "low",
      updated_value: "medium",
      expected_option: :reasoning_effort,
      initial_option: :low,
      updated_option: :medium,
      generation_max_tokens: 8_192
    })
  end

  test "ensure_server refreshes cached reasoning_budget_tokens" do
    assert_budget_option_refresh(%{
      provider: "google",
      endpoint: "https://generativelanguage.googleapis.com/v1beta",
      model: "gemini-2.5-flash-native-audio-latest",
      field: :reasoning_budget_tokens,
      initial_value: 1_024,
      updated_value: 2_048,
      expected_option: :reasoning_token_budget,
      initial_option: 1_024,
      updated_option: 2_048,
      reasoning_effort: nil,
      generation_max_tokens: 8_192
    })
  end

  test "stop_server accepts string id and removes runtime server" do
    credential =
      ai_credential_fixture(%{
        name: "OpenAI Credential #{System.unique_integer([:positive, :monotonic])}",
        provider: "openai",
        endpoint: "https://api.openai.com/v1",
        api_key: "x"
      })

    {:ok, configured_agent} =
      Agent.create_agent(%{
        name: "Server Stop Agent #{System.unique_integer([:positive])}",
        description: "",
        job: "stop test",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    assert {:ok, {:via, Registry, {registry, key}}} =
             ServerManager.ensure_server(
               configured_agent,
               "configured_agent_#{configured_agent.id}",
               nil,
               actor: @execution_actor
             )

    pid = Jido.AgentServer.whereis(registry, key)
    assert is_pid(pid)
    monitor_ref = Process.monitor(pid)

    assert :ok = ServerManager.stop_server(configured_agent)
    assert_receive {:DOWN, ^monitor_ref, :process, ^pid, _reason}, 1_000
  end

  defp assert_budget_option_refresh(config) do
    credential =
      ai_credential_fixture(%{
        name: "Budget Refresh Credential #{System.unique_integer([:positive, :monotonic])}",
        provider: config.provider,
        endpoint: config.endpoint,
        api_key: "x"
      })

    agent_options = %{
      name: "Budget Refresh Agent #{System.unique_integer([:positive, :monotonic])}",
      job: "Prompt",
      model: config.model,
      credential_id: credential.id,
      strategy: "react",
      active: true,
      conversation_enabled: false,
      enabled_tool_keys: [],
      advanced_options: %{},
      model_max_context_tokens: 16_000
    }

    agent_options =
      agent_options
      |> maybe_put(:generation_max_tokens, Map.get(config, :generation_max_tokens))
      |> maybe_put(:reasoning_effort, Map.get(config, :reasoning_effort))

    {:ok, agent} = Agent.create_agent(Map.put(agent_options, config.field, config.initial_value))
    scope = "budget-refresh:#{agent.id}"
    {:ok, ref} = ServerManager.ensure_server(agent, scope, nil, actor: @execution_actor)
    original_pid = GenServer.whereis(ref)
    assert is_pid(original_pid)

    on_exit(fn ->
      pid = GenServer.whereis(ref)
      monitor_ref = if is_pid(pid), do: Process.monitor(pid)
      ServerManager.stop_server(agent, scope)

      if is_pid(pid) do
        assert_receive {:DOWN, ^monitor_ref, :process, ^pid, _reason}, 1_000
      end
    end)

    assert_cached_budget_option(original_pid, config, config.initial_option)

    original_monitor = Process.monitor(original_pid)
    {:ok, updated_agent} = Agent.update_agent(agent, %{config.field => config.updated_value})

    assert {:ok, ^ref} =
             ServerManager.ensure_server(updated_agent, scope, nil, actor: @execution_actor)

    assert_receive {:DOWN, ^original_monitor, :process, ^original_pid, _reason}, 1_000
    replacement_pid = GenServer.whereis(ref)
    assert is_pid(replacement_pid)
    refute replacement_pid == original_pid
    assert Process.alive?(replacement_pid)
    assert_cached_budget_option(replacement_pid, config, config.updated_option)

    {:ok, same_agent} = Agent.update_agent(updated_agent, %{config.field => config.updated_value})

    assert {:ok, ^ref} =
             ServerManager.ensure_server(same_agent, scope, nil, actor: @execution_actor)

    assert GenServer.whereis(ref) == replacement_pid
    assert_cached_budget_option(replacement_pid, config, config.updated_option)
  end

  defp assert_cached_budget_option(pid, config, expected_value) do
    {:ok, status} = Jido.AgentServer.status(pid)
    options = status.raw_state.runtime_config.llm_opts
    assert Keyword.fetch!(options, config.expected_option) == expected_value

    if Map.has_key?(config, :generation_max_tokens) do
      assert Keyword.fetch!(options, :max_tokens) == config.generation_max_tokens
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  test "init starts no servers — supervision tree is empty on start" do
    # init/1 no longer pre-spawns any servers; all spawning is lazy per-message.
    state = restart_manager()

    assert state == %{
             fingerprints: %{},
             agent_servers: %{},
             server_to_agent: %{},
             runtime_bindings: %{},
             credential_dependencies: %{},
             draining: %{},
             monitors: %{},
             history: %{}
           }
  end

  test "ensure_server uses credential lookup when credential is not preloaded" do
    credential =
      ai_credential_fixture(%{
        name: "OpenAI Credential #{System.unique_integer([:positive, :monotonic])}",
        provider: "openai",
        endpoint: "https://api.openai.com/v1",
        api_key: nil
      })

    configured_agent = %ConfiguredAgent{
      id: System.unique_integer([:positive]),
      name: "Lookup Credential Agent",
      job: "You are a helper",
      model: "gpt-4.1-mini",
      credential_id: credential.id,
      credential: nil,
      strategy: "react",
      enabled_tool_keys: [],
      conversation_enabled: false,
      active: true,
      advanced_options: %{}
    }

    assert {:ok, server_ref} =
             ServerManager.ensure_server(
               configured_agent,
               "configured_agent_#{configured_agent.id}",
               nil,
               actor: @execution_actor
             )

    assert {:ok, status} = Jido.AgentServer.status(server_ref)
    model = status.raw_state.model
    assert %{provider: :openai, id: "gpt-4.1-mini"} = model
    assert Map.get(model, :base_url) == credential.endpoint
    refute Map.has_key?(model, :api_key)

    _ = ServerManager.stop_server(configured_agent)
  end

  test "handle_call returns error tuple when ensure_server model resolution fails" do
    configured_agent = %ConfiguredAgent{
      id: 123_456,
      name: "Direct HandleCall Agent",
      job: "job",
      model: "gpt-4.1-mini",
      credential: %{provider: "provider_not_found_zaq"},
      credential_id: nil,
      strategy: "react",
      enabled_tool_keys: [],
      conversation_enabled: false,
      active: true,
      advanced_options: %{}
    }

    init_state = %{
      fingerprints: %{},
      agent_servers: %{},
      server_to_agent: %{},
      runtime_bindings: %{},
      credential_dependencies: %{},
      draining: %{},
      monitors: %{},
      history: %{}
    }

    server_id = "configured_agent_123456"

    assert {:reply, {:error, :provider_not_found}, ^init_state} =
             ServerManager.handle_call(
               {:ensure_server, configured_agent, server_id, nil, [actor: @execution_actor]},
               {self(), make_ref()},
               init_state
             )
  end

  test "ensure_server accepts already-started child when registry is temporarily missing" do
    configured_agent = valid_configured_agent(200_001)
    server_id = "configured_agent_200001"
    start_supervised!({Registry, keys: :unique, name: __MODULE__.IndependentRegistry})

    existing =
      start_supervised!(
        {Jido.AgentServer,
         agent: Factory,
         jido: Zaq.Agent.Jido,
         registry: __MODULE__.IndependentRegistry,
         initial_state: %{execution_actor: @execution_actor}}
      )

    fake = swap_dynamic_supervisor(start_child_response: {:error, {:already_started, existing}})
    stop_jido_registry()

    Application.put_env(:zaq, :agent_runtime_sync_module, StubRuntimeSync)
    on_exit(fn -> Application.delete_env(:zaq, :agent_runtime_sync_module) end)

    assert {:reply, {:ok, {:via, Registry, {registry, ^server_id}}}, state} =
             ServerManager.handle_call(
               {:ensure_server, configured_agent, server_id, nil, [actor: @execution_actor]},
               {self(), make_ref()},
               empty_server_manager_state()
             )

    assert registry == Jido.registry_name(Zaq.Agent.Jido)
    assert state.fingerprints[server_id]
    assert state.agent_servers[configured_agent.id] == MapSet.new([server_id])
    assert state.monitors == %{}

    assert_receive {:start_child,
                    {{Jido.AgentServer, :start_link, [opts]}, :permanent, 5_000, :worker,
                     [Jido.AgentServer]}}

    assert opts[:id] == server_id
    assert opts[:registry] == registry
    assert opts[:jido] == Zaq.Agent.Jido
    assert Process.alive?(fake)
  end

  test "ensure_server preserves state and logs unavailable registry on child start error" do
    configured_agent = valid_configured_agent(200_002)
    server_id = "configured_agent_200002"
    _fake = swap_dynamic_supervisor(start_child_response: {:error, :spawn_failed})
    stop_jido_registry()

    log =
      capture_log(fn ->
        assert {:reply, {:error, :spawn_failed}, state} =
                 ServerManager.handle_call(
                   {:ensure_server, configured_agent, server_id, nil, [actor: @execution_actor]},
                   {self(), make_ref()},
                   empty_server_manager_state()
                 )

        assert state == empty_server_manager_state()
      end)

    assert log =~ "Jido registry"
    assert log =~ "not available yet"
  end

  test "handle_call ensure_server clears stale drain before returning an error" do
    configured_agent = %ConfiguredAgent{
      id: 123_456_789,
      name: "Stale Drain Error Agent",
      job: "job",
      model: "gpt-4.1-mini",
      credential: %{provider: "provider_not_found_zaq"},
      credential_id: nil,
      strategy: "react",
      enabled_tool_keys: [],
      conversation_enabled: false,
      active: true,
      advanced_options: %{}
    }

    server_id = "configured_agent_123456789"

    state = %{
      fingerprints: %{},
      agent_servers: %{},
      server_to_agent: %{},
      runtime_bindings: %{},
      credential_dependencies: %{},
      draining: %{server_id => make_ref()},
      monitors: %{},
      history: %{}
    }

    assert {:reply, {:error, :provider_not_found}, next_state} =
             ServerManager.handle_call(
               {:ensure_server, configured_agent, server_id, nil, [actor: @execution_actor]},
               {self(), make_ref()},
               state
             )

    assert next_state.draining == %{}
  end

  test "handle_call stop_server/3 untracks only the matching stopped server" do
    configured_agent = %ConfiguredAgent{id: 123_457}
    target_server_id = "configured_agent_123457:target"
    other_server_id = "configured_agent_123457:other"

    state = %{
      fingerprints: %{target_server_id => "old", other_server_id => "current"},
      agent_servers: %{configured_agent.id => MapSet.new([target_server_id, other_server_id])},
      runtime_bindings: %{},
      server_to_agent: %{
        target_server_id => configured_agent.id,
        other_server_id => configured_agent.id
      },
      draining: %{},
      monitors: %{}
    }

    assert {:reply, :ok, next_state} =
             ServerManager.handle_call(
               {:stop_server, configured_agent, target_server_id},
               self(),
               state
             )

    assert next_state.fingerprints == %{other_server_id => "current"}
    assert next_state.server_to_agent == %{other_server_id => configured_agent.id}
    assert next_state.agent_servers == %{configured_agent.id => MapSet.new([other_server_id])}
  end

  test "handle_call stop_server/3 leaves an already draining running server tracked" do
    configured_agent = %ConfiguredAgent{id: 123_458}
    server_id = "configured_agent_123458:draining"
    registry = Jido.registry_name(Zaq.Agent.Jido)
    drain_ref = make_ref()

    pid = start_registered_dummy_server(registry, server_id)

    on_exit(fn -> stop_registered_dummy_server(pid) end)

    state = %{
      fingerprints: %{server_id => "current"},
      agent_servers: %{configured_agent.id => MapSet.new([server_id])},
      server_to_agent: %{server_id => configured_agent.id},
      runtime_bindings: %{},
      draining: %{server_id => drain_ref},
      monitors: %{}
    }

    assert {:reply, :ok, ^state} =
             ServerManager.handle_call({:stop_server, configured_agent, server_id}, self(), state)
  end

  test "handle_info DOWN ignores unknown monitors and untracks known monitors" do
    configured_agent = %ConfiguredAgent{id: 123_459}
    server_id = "configured_agent_123459:monitored"
    monitor_ref = make_ref()

    state = %{
      fingerprints: %{server_id => "current"},
      agent_servers: %{configured_agent.id => MapSet.new([server_id])},
      server_to_agent: %{server_id => configured_agent.id},
      runtime_bindings: %{},
      draining: %{},
      monitors: %{server_id => monitor_ref},
      history: %{}
    }

    assert {:noreply, ^state} =
             ServerManager.handle_info({:DOWN, make_ref(), :process, self(), :normal}, state)

    assert {:noreply, next_state} =
             ServerManager.handle_info({:DOWN, monitor_ref, :process, self(), :normal}, state)

    assert next_state == %{
             fingerprints: %{},
             agent_servers: %{},
             server_to_agent: %{},
             runtime_bindings: %{},
             credential_dependencies: %{},
             draining: %{},
             monitors: %{},
             history: %{}
           }
  end

  test "authentication expiry fences the matching incarnation and ignores stale callbacks" do
    configured_agent = valid_configured_agent(123_459_001)
    server_id = "configured_agent_123459001:auth-expiry"

    assert {:ok, ref} =
             ServerManager.ensure_server(configured_agent, server_id, nil,
               actor: @execution_actor
             )

    pid = GenServer.whereis(ref)
    monitor_ref = Process.monitor(pid)
    stale_pid = spawn(fn -> :ok end)

    :sys.replace_state(ServerManager, fn state ->
      put_in(state, [:credential_dependencies, server_id], %{
        credential_id: 1,
        effective_person_id: nil,
        grant_id: 2,
        expires_at: DateTime.add(DateTime.utc_now(), -1, :second)
      })
    end)

    send(ServerManager, {:expire_authentication, server_id, stale_pid})
    Process.sleep(10)
    assert Process.alive?(pid)

    send(ServerManager, {:expire_authentication, server_id, pid})
    assert_receive {:DOWN, ^monitor_ref, :process, ^pid, _reason}, 1_000
    assert GenServer.whereis(ref) == nil
  end

  test "manager restart stops surviving untracked Agent servers before reuse" do
    configured_agent = valid_configured_agent(123_459_002)
    server_id = "configured_agent_123459002:manager-restart"

    assert {:ok, ref} =
             ServerManager.ensure_server(configured_agent, server_id, nil,
               actor: @execution_actor
             )

    server_pid = GenServer.whereis(ref)
    manager_pid = Process.whereis(ServerManager)
    server_monitor = Process.monitor(server_pid)
    manager_monitor = Process.monitor(manager_pid)

    Process.exit(manager_pid, :kill)

    assert_receive {:DOWN, ^manager_monitor, :process, ^manager_pid, :killed}, 1_000
    assert_receive {:DOWN, ^server_monitor, :process, ^server_pid, _reason}, 1_000
    assert eventually(fn -> is_pid(Process.whereis(ServerManager)) end)
    assert GenServer.whereis(ref) == nil
  end

  test "handle_info force_stop_server ignores stale drain refs" do
    server_id = "configured_agent_123460:stale_drain"
    active_ref = make_ref()

    state = %{
      fingerprints: %{server_id => "current"},
      agent_servers: %{123_460 => MapSet.new([server_id])},
      server_to_agent: %{server_id => 123_460},
      runtime_bindings: %{},
      draining: %{server_id => active_ref},
      monitors: %{}
    }

    assert {:noreply, ^state} =
             ServerManager.handle_info({:force_stop_server, server_id, make_ref()}, state)
  end

  test "handle_call sync_runtime untracks stale server ids" do
    configured_agent = %ConfiguredAgent{
      id: 123_460_001,
      model: "gpt-4.1-mini",
      credential_id: 1,
      strategy: "react",
      advanced_options: %{},
      active: true
    }

    server_id = "configured_agent_123460001:stale"

    state = %{
      fingerprints: %{server_id => "current"},
      agent_servers: %{configured_agent.id => MapSet.new([server_id])},
      server_to_agent: %{server_id => configured_agent.id},
      runtime_bindings: %{},
      draining: %{},
      monitors: %{}
    }

    assert {:reply,
            {:ok,
             %{
               runtime: %{strategy: :stopped_pending_lazy_restart},
               synced_servers: [],
               stopped_server_ids: []
             }}, next_state} =
             ServerManager.handle_call({:sync_runtime, configured_agent}, self(), state)

    assert next_state == %{
             fingerprints: %{},
             agent_servers: %{},
             server_to_agent: %{},
             runtime_bindings: %{},
             credential_dependencies: %{},
             draining: %{},
             monitors: %{},
             history: %{}
           }
  end

  test "handle_info force_stop_server kills a registered process not owned by the supervisor" do
    server_id = "configured_agent_123461:unsupervised"
    registry = Jido.registry_name(Zaq.Agent.Jido)
    drain_ref = make_ref()

    pid = start_registered_dummy_server(registry, server_id)
    monitor_ref = Process.monitor(pid)

    state = %{
      fingerprints: %{server_id => "current"},
      agent_servers: %{123_461 => MapSet.new([server_id])},
      server_to_agent: %{server_id => 123_461},
      runtime_bindings: %{},
      draining: %{server_id => drain_ref},
      monitors: %{}
    }

    assert {:noreply, next_state} =
             ServerManager.handle_info({:force_stop_server, server_id, drain_ref}, state)

    assert_receive {:DOWN, ^monitor_ref, :process, ^pid, :killed}, 1_000

    assert next_state == %{
             fingerprints: %{},
             agent_servers: %{},
             server_to_agent: %{},
             runtime_bindings: %{},
             credential_dependencies: %{},
             draining: %{},
             monitors: %{},
             history: %{}
           }
  end

  test "force stop kills a child when supervisor reports successful termination" do
    server_id = "configured_agent_200003:force_stop"
    registry = Jido.registry_name(Zaq.Agent.Jido)
    drain_ref = make_ref()
    pid = start_registered_dummy_server(registry, server_id)
    monitor_ref = Process.monitor(pid)
    _fake = swap_dynamic_supervisor(terminate_child_response: :ok)

    state = %{
      fingerprints: %{server_id => "current"},
      agent_servers: %{200_003 => MapSet.new([server_id])},
      server_to_agent: %{server_id => 200_003},
      runtime_bindings: %{},
      draining: %{server_id => drain_ref},
      monitors: %{}
    }

    assert {:noreply, next_state} =
             ServerManager.handle_info({:force_stop_server, server_id, drain_ref}, state)

    assert_receive {:DOWN, ^monitor_ref, :process, ^pid, :killed}, 2_000
    assert next_state == empty_server_manager_state()
  end

  test "stop_server treats status exceptions as no in-flight requests" do
    server_id = "configured_agent_200004:status_error"
    registry = Jido.registry_name(Zaq.Agent.Jido)

    pid =
      start_registered_status_stub(
        registry,
        server_id,
        %Jido.AgentServer.State{
          id: server_id,
          agent_module: RaisingStrategyAgent,
          agent: %{state: %{requests: %{}}},
          lifecycle: %{},
          registry: registry,
          jido: Zaq.Agent.Jido
        }
      )

    monitor_ref = Process.monitor(pid)
    previous_force_drain = Application.get_env(:zaq, :agent_server_force_drain)
    Application.put_env(:zaq, :agent_server_force_drain, false)

    on_exit(fn ->
      restore_env(:agent_server_force_drain, previous_force_drain)
      stop_registered_dummy_server(pid)
    end)

    state = %{
      fingerprints: %{server_id => "current"},
      agent_servers: %{200_004 => MapSet.new([server_id])},
      server_to_agent: %{server_id => 200_004},
      runtime_bindings: %{},
      draining: %{},
      monitors: %{}
    }

    assert {:reply, :ok, next_state} =
             ServerManager.handle_call(
               {:stop_server, %ConfiguredAgent{id: 200_004}, server_id},
               self(),
               state
             )

    assert_receive {:DOWN, ^monitor_ref, :process, ^pid, :killed}, 2_000
    assert next_state == empty_server_manager_state()
  end

  test "handle_call stop_server kills tracked registry GenServer with non-Jido state" do
    configured_agent = %ConfiguredAgent{id: 123_462}
    server_id = "configured_agent_123462:dummy"
    registry = Jido.registry_name(Zaq.Agent.Jido)

    pid = start_registered_status_stub(registry, server_id)
    monitor_ref = Process.monitor(pid)

    state = %{
      fingerprints: %{server_id => "current"},
      agent_servers: %{configured_agent.id => MapSet.new([server_id])},
      server_to_agent: %{server_id => configured_agent.id},
      runtime_bindings: %{},
      draining: %{},
      monitors: %{}
    }

    assert {:reply, :ok, next_state} =
             ServerManager.handle_call({:stop_server, configured_agent, server_id}, self(), state)

    assert_receive {:DOWN, ^monitor_ref, :process, ^pid, :killed}, 1_000

    assert next_state == %{
             fingerprints: %{},
             agent_servers: %{},
             server_to_agent: %{},
             runtime_bindings: %{},
             credential_dependencies: %{},
             draining: %{},
             monitors: %{},
             history: %{}
           }
  end

  test "start_link returns already_started when manager is running" do
    assert {:error, {:already_started, pid}} = ServerManager.start_link([])
    assert is_pid(pid)
  end

  test "ensure_answering_server/1 no longer exists" do
    refute function_exported?(ServerManager, :ensure_answering_server, 1)
  end

  describe "init/1 starts no servers" do
    test "supervision tree is empty after start" do
      # init/1 must not pre-spawn any servers; all children belong to other tests.
      # Init owns protected ETS, so exercise the real supervised process boundary.
      state = restart_manager()

      assert state == %{
               fingerprints: %{},
               agent_servers: %{},
               server_to_agent: %{},
               runtime_bindings: %{},
               credential_dependencies: %{},
               draining: %{},
               monitors: %{},
               history: %{}
             }
    end
  end

  describe "ensure_server/2" do
    test "starts server with the given scope id and returns a ref" do
      credential =
        ai_credential_fixture(%{
          name: "OpenAI Credential #{System.unique_integer([:positive, :monotonic])}",
          provider: "openai",
          endpoint: "https://api.openai.com/v1",
          api_key: "x"
        })

      {:ok, configured_agent} =
        Agent.create_agent(%{
          name: "Server By Id Agent #{System.unique_integer([:positive])}",
          description: "",
          job: "by id test",
          model: "gpt-4.1-mini",
          credential_id: credential.id,
          strategy: "react",
          enabled_tool_keys: [],
          conversation_enabled: false,
          active: true,
          advanced_options: %{}
        })

      server_id = "configured_agent_#{configured_agent.id}:person_42"

      assert {:ok, ref} =
               ServerManager.ensure_server(configured_agent, server_id, nil,
                 actor: @execution_actor
               )

      assert {:via, Registry, {_registry, ^server_id}} = ref
    end
  end

  describe "stop_server/2" do
    test "terminates the scoped server process" do
      credential =
        ai_credential_fixture(%{
          name: "Scoped Stop Credential #{System.unique_integer([:positive, :monotonic])}",
          provider: "openai",
          endpoint: "https://api.openai.com/v1",
          api_key: "x"
        })

      {:ok, configured_agent} =
        Agent.create_agent(%{
          name: "Scoped Stop Agent #{System.unique_integer([:positive])}",
          description: "",
          job: "stop scope",
          model: "gpt-4.1-mini",
          credential_id: credential.id,
          strategy: "react",
          enabled_tool_keys: [],
          conversation_enabled: false,
          active: true,
          advanced_options: %{}
        })

      server_id = "configured_agent_#{configured_agent.id}:scope_stop"

      assert {:ok, {:via, Registry, {registry, ^server_id}}} =
               ServerManager.ensure_server(configured_agent, server_id, nil,
                 actor: @execution_actor
               )

      pid = Jido.AgentServer.whereis(registry, server_id)
      assert is_pid(pid)
      monitor_ref = Process.monitor(pid)

      assert :ok = ServerManager.stop_server(configured_agent, server_id)
      assert_receive {:DOWN, ^monitor_ref, :process, ^pid, _reason}, 1_000
    end
  end

  test "concurrent ensure_server calls reuse the same runtime pid" do
    credential =
      ai_credential_fixture(%{
        name: "Concurrent Ensure Credential #{System.unique_integer([:positive, :monotonic])}",
        provider: "openai",
        endpoint: "https://api.openai.com/v1",
        api_key: "x"
      })

    {:ok, configured_agent} =
      Agent.create_agent(%{
        name: "Concurrent Ensure Agent #{System.unique_integer([:positive])}",
        description: "",
        job: "concurrent",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    refs =
      1..8
      |> Task.async_stream(
        fn _ ->
          ServerManager.ensure_server(
            configured_agent,
            "configured_agent_#{configured_agent.id}",
            nil,
            actor: @execution_actor
          )
        end,
        ordered: false,
        timeout: 10_000
      )
      |> Enum.map(fn {:ok, {:ok, ref}} -> ref end)

    [first_ref | rest] = refs
    assert Enum.all?(rest, &(&1 == first_ref))

    assert {:via, Registry, {registry, key}} = first_ref
    pid = Jido.AgentServer.whereis(registry, key)
    assert is_pid(pid)
  end

  test "invalid empty history binding is rejected before runtime spawn" do
    config = valid_configured_agent(System.unique_integer([:positive]))
    scope = "empty-history-binding:#{config.id}"
    before = :sys.get_state(ServerManager)

    assert {:error, :invalid_history_binding} =
             ServerManager.ensure_server(config, scope, nil,
               actor: @execution_actor,
               history_binding: %{}
             )

    assert :sys.get_state(ServerManager) == before
    assert Jido.AgentServer.whereis(Jido.registry_name(Zaq.Agent.Jido), scope) == nil
  end

  test "stopping a missing scoped server is idempotent" do
    config = valid_configured_agent(System.unique_integer([:positive]))
    scope = "missing-stop:#{config.id}"

    assert :ok = ServerManager.stop_server(config, scope)
    assert :ok = ServerManager.stop_server(config, scope)
  end

  test "invalidate credential with no runtime dependency preserves a live server" do
    config = valid_configured_agent(System.unique_integer([:positive]))
    scope = "untracked-invalidation:#{config.id}"
    assert {:ok, ref} = ServerManager.ensure_server(config, scope, nil, actor: @execution_actor)
    pid = GenServer.whereis(ref)

    assert :ok =
             ServerManager.invalidate_credential(%{
               "credential_id" => -1,
               "owner_type" => "person",
               "owner_id" => -1
             })

    assert GenServer.whereis(ref) == pid
    assert Process.alive?(pid)
    assert :ok = ServerManager.stop_server(config, scope)
  end

  test "request inspection and malformed runtime selectors return no matches" do
    assert {:error, :not_found} = ServerManager.runtime_candidates(nil)
    assert {:ok, []} = ServerManager.runtime_candidates(@execution_actor, "unrelated", :malformed)
  end

  test "runtime hydration happens when server is first ensured, not during init" do
    previous_module = Application.get_env(:zaq, :agent_runtime_sync_module)
    previous_opts = Application.get_env(:zaq, :agent_runtime_sync_opts)

    Application.put_env(:zaq, :agent_runtime_sync_module, StubRuntimeSync)
    Application.put_env(:zaq, :agent_runtime_sync_opts, notify_pid: self())

    on_exit(fn ->
      if is_nil(previous_module) do
        Application.delete_env(:zaq, :agent_runtime_sync_module)
      else
        Application.put_env(:zaq, :agent_runtime_sync_module, previous_module)
      end

      if is_nil(previous_opts) do
        Application.delete_env(:zaq, :agent_runtime_sync_opts)
      else
        Application.put_env(:zaq, :agent_runtime_sync_opts, previous_opts)
      end
    end)

    credential =
      ai_credential_fixture(%{
        name: "Hydrate Init Credential #{System.unique_integer([:positive, :monotonic])}",
        provider: "openai",
        endpoint: "https://api.openai.com/v1",
        api_key: "x"
      })

    {:ok, endpoint} =
      MCP.create_mcp_endpoint(%{
        name: "Hydrate Endpoint #{System.unique_integer([:positive])}",
        type: "remote",
        status: "enabled",
        timeout_ms: 5000,
        url: "http://localhost:8000/mcp"
      })

    {:ok, configured_agent} =
      Agent.create_agent(%{
        name: "Hydrate Agent #{System.unique_integer([:positive])}",
        description: "",
        job: "hydrate",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        enabled_mcp_endpoint_ids: [endpoint.id],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    _state = restart_manager()

    refute_receive {:runtime_sync_hydrate_called, _, _, _}, 150

    assert {:ok, _server_ref} =
             ServerManager.ensure_server(
               configured_agent,
               "configured_agent_#{configured_agent.id}",
               nil,
               actor: @execution_actor
             )

    assert_receive {:runtime_sync_hydrate_called, agent_id, endpoint_ids, _server_ref}, 1_000
    assert agent_id == configured_agent.id
    assert endpoint_ids == [endpoint.id]
  end

  test "sync_runtime returns ok with runtime when sync emits warnings" do
    previous_module = Application.get_env(:zaq, :agent_runtime_sync_module)

    Application.put_env(:zaq, :agent_runtime_sync_module, StubRuntimeSyncWarn)

    on_exit(fn ->
      if is_nil(previous_module) do
        Application.delete_env(:zaq, :agent_runtime_sync_module)
      else
        Application.put_env(:zaq, :agent_runtime_sync_module, previous_module)
      end
    end)

    credential =
      ai_credential_fixture(%{
        name: "Sync Runtime Warn Credential #{System.unique_integer([:positive, :monotonic])}",
        provider: "openai",
        endpoint: "https://api.openai.com/v1",
        api_key: "x"
      })

    {:ok, configured_agent} =
      Agent.create_agent(%{
        name: "Sync Runtime Warn Agent #{System.unique_integer([:positive])}",
        description: "",
        job: "sync warn",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    assert {:ok, _server_ref} =
             ServerManager.ensure_server(
               configured_agent,
               "configured_agent_#{configured_agent.id}",
               nil,
               actor: @execution_actor
             )

    assert {:ok, %{server_ref: {:via, Registry, _}, runtime: runtime}} =
             ServerManager.sync_runtime(configured_agent)

    assert runtime.mcp.warnings == ["warn"]
  end

  test "sync_runtime returns ok when runtime sync returns an unexpected payload shape" do
    previous_module = Application.get_env(:zaq, :agent_runtime_sync_module)

    Application.put_env(:zaq, :agent_runtime_sync_module, StubRuntimeSyncUnexpected)

    on_exit(fn ->
      if is_nil(previous_module) do
        Application.delete_env(:zaq, :agent_runtime_sync_module)
      else
        Application.put_env(:zaq, :agent_runtime_sync_module, previous_module)
      end
    end)

    credential =
      ai_credential_fixture(%{
        name:
          "Sync Runtime Unexpected Credential #{System.unique_integer([:positive, :monotonic])}",
        provider: "openai",
        endpoint: "https://api.openai.com/v1",
        api_key: "x"
      })

    {:ok, configured_agent} =
      Agent.create_agent(%{
        name: "Sync Runtime Unexpected Agent #{System.unique_integer([:positive])}",
        description: "",
        job: "sync unexpected",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    assert {:ok, _server_ref} =
             ServerManager.ensure_server(
               configured_agent,
               "configured_agent_#{configured_agent.id}",
               nil,
               actor: @execution_actor
             )

    assert {:ok, %{server_ref: {:via, Registry, _}, runtime: %{unexpected: true}}} =
             ServerManager.sync_runtime(configured_agent)
  end

  test "sync_runtime returns error when runtime sync fails" do
    previous_module = Application.get_env(:zaq, :agent_runtime_sync_module)

    Application.put_env(:zaq, :agent_runtime_sync_module, StubRuntimeSyncError)

    on_exit(fn ->
      if is_nil(previous_module) do
        Application.delete_env(:zaq, :agent_runtime_sync_module)
      else
        Application.put_env(:zaq, :agent_runtime_sync_module, previous_module)
      end
    end)

    credential =
      ai_credential_fixture(%{
        name: "Sync Runtime Error Credential #{System.unique_integer([:positive, :monotonic])}",
        provider: "openai",
        endpoint: "https://api.openai.com/v1",
        api_key: "x"
      })

    {:ok, configured_agent} =
      Agent.create_agent(%{
        name: "Sync Runtime Error Agent #{System.unique_integer([:positive])}",
        description: "",
        job: "sync error",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    assert {:ok, _server_ref} =
             ServerManager.ensure_server(
               configured_agent,
               "configured_agent_#{configured_agent.id}",
               nil,
               actor: @execution_actor
             )

    assert {:error, :runtime_sync_failed} = ServerManager.sync_runtime(configured_agent)
  end

  test "sync_runtime ignores invalid runtime sync opts env and falls back to []" do
    previous_module = Application.get_env(:zaq, :agent_runtime_sync_module)
    previous_opts = Application.get_env(:zaq, :agent_runtime_sync_opts)

    Application.put_env(:zaq, :agent_runtime_sync_module, StubRuntimeSync)
    Application.put_env(:zaq, :agent_runtime_sync_opts, :invalid_opts)

    on_exit(fn ->
      if is_nil(previous_module) do
        Application.delete_env(:zaq, :agent_runtime_sync_module)
      else
        Application.put_env(:zaq, :agent_runtime_sync_module, previous_module)
      end

      if is_nil(previous_opts) do
        Application.delete_env(:zaq, :agent_runtime_sync_opts)
      else
        Application.put_env(:zaq, :agent_runtime_sync_opts, previous_opts)
      end
    end)

    credential =
      ai_credential_fixture(%{
        name:
          "Sync Runtime Invalid Opts Credential #{System.unique_integer([:positive, :monotonic])}",
        provider: "openai",
        endpoint: "https://api.openai.com/v1",
        api_key: "x"
      })

    {:ok, configured_agent} =
      Agent.create_agent(%{
        name: "Sync Runtime Invalid Opts Agent #{System.unique_integer([:positive])}",
        description: "",
        job: "sync opts fallback",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    assert {:ok, _server_ref} =
             ServerManager.ensure_server(
               configured_agent,
               "configured_agent_#{configured_agent.id}",
               nil,
               actor: @execution_actor
             )

    assert {:ok, %{runtime: runtime}} = ServerManager.sync_runtime(configured_agent)
    assert runtime.mcp.warnings == []
  end

  test "sync_runtime stops stale servers and returns stopped_server_ids" do
    credential =
      ai_credential_fixture(%{
        name:
          "Sync Runtime Stop-Only Credential #{System.unique_integer([:positive, :monotonic])}",
        provider: "openai",
        endpoint: "https://api.openai.com/v1",
        api_key: "x"
      })

    {:ok, configured_agent} =
      Agent.create_agent(%{
        name: "Sync Runtime Stop-Only Agent #{System.unique_integer([:positive])}",
        description: "",
        job: "sync stop",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    server_id = "agent:scope:mattermost:person:#{configured_agent.id}"

    assert {:ok, {:via, Registry, {registry, key}}} =
             ServerManager.ensure_server(configured_agent, server_id, nil,
               actor: @execution_actor
             )

    pid = Jido.AgentServer.whereis(registry, key)
    assert is_pid(pid)
    monitor_ref = Process.monitor(pid)

    {:ok, updated_agent} = Agent.update_agent(configured_agent, %{model: "gpt-4.1"})

    assert {:ok,
            %{
              runtime: %{strategy: :stopped_pending_lazy_restart},
              stopped_server_ids: [^server_id],
              synced_servers: []
            }} = ServerManager.sync_runtime(updated_agent)

    assert_receive {:DOWN, ^monitor_ref, :process, ^pid, _reason}, 1_000
    refute Process.alive?(pid)
    assert_old_pid_not_registered(registry, key, pid)
  end

  defp assert_old_pid_not_registered(registry, key, old_pid, attempts_left \\ 20)

  defp assert_old_pid_not_registered(_registry, _key, _old_pid, 0) do
    flunk("registry still points to old pid after waiting for stale server cleanup")
  end

  defp assert_old_pid_not_registered(registry, key, old_pid, attempts_left) do
    current = Jido.AgentServer.whereis(registry, key)

    cond do
      current == nil ->
        :ok

      current != old_pid ->
        :ok

      true ->
        Process.sleep(20)
        assert_old_pid_not_registered(registry, key, old_pid, attempts_left - 1)
    end
  end

  test "stop_server/1 stops all tracked servers for configured agent" do
    credential =
      ai_credential_fixture(%{
        name: "Integer Stop Credential #{System.unique_integer([:positive, :monotonic])}",
        provider: "openai",
        endpoint: "https://api.openai.com/v1",
        api_key: "x"
      })

    {:ok, configured_agent} =
      Agent.create_agent(%{
        name: "Integer Stop Agent #{System.unique_integer([:positive])}",
        description: "",
        job: "stop integer",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    assert {:ok, {:via, Registry, {registry, key}}} =
             ServerManager.ensure_server(
               configured_agent,
               "configured_agent_#{configured_agent.id}",
               nil,
               actor: @execution_actor
             )

    pid = Jido.AgentServer.whereis(registry, key)
    assert is_pid(pid)
    monitor_ref = Process.monitor(pid)

    assert :ok = ServerManager.stop_server(configured_agent)
    assert_receive {:DOWN, ^monitor_ref, :process, ^pid, _reason}, 1_000
  end

  test "sync_runtime returns error when ensure_server cannot build model" do
    configured_agent = %ConfiguredAgent{
      id: 889_001,
      name: "Sync Runtime Provider Error",
      job: "job",
      model: "gpt-4.1-mini",
      credential: %{provider: "provider_not_found_zaq"},
      credential_id: nil,
      strategy: "react",
      enabled_tool_keys: [],
      conversation_enabled: false,
      active: true,
      advanced_options: %{}
    }

    assert {:error, :provider_not_found} =
             ServerManager.ensure_server(
               configured_agent,
               "configured_agent_#{configured_agent.id}",
               nil,
               actor: @execution_actor
             )
  end

  test "ensure_server/2 is idempotent for unchanged config on same scope" do
    credential =
      ai_credential_fixture(%{
        name: "By Id Idempotent Credential #{System.unique_integer([:positive, :monotonic])}",
        provider: "openai",
        endpoint: "https://api.openai.com/v1",
        api_key: "x"
      })

    {:ok, configured_agent} =
      Agent.create_agent(%{
        name: "By Id Idempotent Agent #{System.unique_integer([:positive])}",
        description: "",
        job: "idempotent",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    server_id = "configured_agent_#{configured_agent.id}:channel_99"

    assert {:ok, ref1} =
             ServerManager.ensure_server(configured_agent, server_id, nil,
               actor: @execution_actor
             )

    assert {:ok, ref2} =
             ServerManager.ensure_server(configured_agent, server_id, nil,
               actor: @execution_actor
             )

    assert ref1 == ref2

    assert {:via, Registry, {registry, ^server_id}} = ref1
    pid1 = Jido.AgentServer.whereis(registry, server_id)
    pid2 = Jido.AgentServer.whereis(registry, server_id)
    assert is_pid(pid1)
    assert pid1 == pid2
  end

  describe "history context injection on cold spawn" do
    alias Jido.AI.Context, as: AIContext
    alias Zaq.Accounts.Person
    alias Zaq.Agent.OpaqueAliases
    alias Zaq.Engine.Conversations.{Conversation, Message}
    alias Zaq.Repo

    defp insert_person_for_sm do
      Repo.insert!(%Person{
        full_name: "SM Test Person #{System.unique_integer([:positive])}",
        status: "active"
      })
    end

    defp insert_conversation_for_sm(person_id, channel_type) do
      %Conversation{}
      |> Conversation.changeset(%{
        channel_user_id: "user_#{System.unique_integer([:positive])}",
        channel_type: channel_type,
        person_id: person_id,
        status: "active"
      })
      |> Repo.insert!()
    end

    defp insert_message_for_sm(conversation, role, content, metadata \\ %{}) do
      Repo.insert!(
        struct(Message, %{
          conversation_id: conversation.id,
          role: role,
          content: content,
          metadata: metadata,
          inserted_at: DateTime.utc_now()
        })
      )
    end

    defp make_agent_for_routing(name_suffix) do
      credential =
        ai_credential_fixture(%{
          name: "Routing Cred #{name_suffix} #{System.unique_integer([:positive, :monotonic])}",
          provider: "openai",
          endpoint: "https://api.openai.com/v1",
          api_key: "x"
        })

      {:ok, configured_agent} =
        Agent.create_agent(%{
          name: "Routing Agent #{name_suffix} #{System.unique_integer([:positive])}",
          description: "",
          job: "routing test",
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

    test "injects conversation history for BO conversations" do
      person = insert_person_for_sm()
      conv = insert_conversation_for_sm(person.id, "bo")
      insert_message_for_sm(conv, "user", "hello from this conversation")

      configured_agent = make_agent_for_routing("HistConv")
      server_id = "routing_conv_test_#{conv.id}"

      assert {:ok, server_ref} =
               ServerManager.ensure_server(configured_agent, server_id, nil,
                 actor: @execution_actor,
                 history_binding: %{conversation_id: conv.id}
               )

      assert {:ok, status} = Jido.AgentServer.status(server_ref)
      messages = AIContext.to_messages(status.raw_state.context)

      assert Enum.any?(messages, fn m ->
               String.starts_with?(m.content, "hello from this conversation\n\n[Input context:")
             end)
    end

    test "does not derive history identity from the runtime server name" do
      person = insert_person_for_sm()
      conv = insert_conversation_for_sm(person.id, "bo")
      insert_message_for_sm(conv, "user", "person-channel message")

      configured_agent = make_agent_for_routing("HistPerson")
      server_id = "routing_person_test_:scope:bo:person:#{person.id}"

      assert {:ok, server_ref} =
               ServerManager.ensure_server(configured_agent, server_id, nil,
                 actor: @execution_actor
               )

      assert {:ok, status} = Jido.AgentServer.status(server_ref)
      messages = AIContext.to_messages(status.raw_state.context)

      assert messages == []
    end

    test "injects email history using an explicit conversation binding on cold spawn" do
      person = insert_person_for_sm()
      email_conv = insert_conversation_for_sm(person.id, "email:imap")
      other_conv = insert_conversation_for_sm(person.id, "mattermost")

      insert_message_for_sm(email_conv, "user", "old email user turn")
      insert_message_for_sm(email_conv, "assistant", "old email assistant turn")
      insert_message_for_sm(other_conv, "user", "wrong provider turn")

      configured_agent = make_agent_for_routing("HistEmail")
      server_id = "routing_email_test_#{email_conv.id}"

      assert {:ok, server_ref} =
               ServerManager.ensure_server(configured_agent, server_id, nil,
                 actor: @execution_actor,
                 history_binding: %{conversation_id: email_conv.id}
               )

      assert {:ok, status} = Jido.AgentServer.status(server_ref)
      messages = AIContext.to_messages(status.raw_state.context)

      assert Enum.any?(
               messages,
               &String.starts_with?(&1.content, "old email user turn\n\n[Input context:")
             )

      assert Enum.any?(messages, &String.ends_with?(&1.content, "old email assistant turn"))
      refute Enum.any?(messages, &String.contains?(&1.content, "wrong provider turn"))
    end

    test "aliases historical email attachment handles in cold-start context" do
      person = insert_person_for_sm()
      email_conv = insert_conversation_for_sm(person.id, "email:imap")
      canonical = "signed-handle-#{System.unique_integer([:positive])}"
      server_id = "routing_email_attach_test_#{email_conv.id}"

      OpaqueAliases.clear_scope(server_id)
      on_exit(fn -> OpaqueAliases.clear_scope(server_id) end)

      insert_message_for_sm(email_conv, "user", "see attached", %{
        "attachments" => [
          %{
            "name" => "invoice.pdf",
            "mime_type" => "application/pdf",
            "materialization_handle" => canonical,
            "content" => "bytes",
            "raw" => %{"token" => "secret"}
          }
        ]
      })

      configured_agent = make_agent_for_routing("HistEmailAttach")

      assert {:ok, server_ref} =
               ServerManager.ensure_server(configured_agent, server_id, nil,
                 actor: @execution_actor,
                 history_binding: %{conversation_id: email_conv.id}
               )

      assert {:ok, status} = Jido.AgentServer.status(server_ref)

      attachment_message =
        status.raw_state.context
        |> AIContext.to_messages()
        |> Enum.find(&String.contains?(&1.content, "Attachments:"))

      assert attachment_message.content =~ "invoice.pdf"
      assert attachment_message.content =~ "application/pdf"
      assert [alias] = Regex.run(~r/mat_[A-Za-z0-9_-]+/, attachment_message.content)
      refute attachment_message.content =~ canonical
      refute attachment_message.content =~ "bytes"
      refute attachment_message.content =~ "secret"

      tool_call = %{
        id: "call-1",
        name: "historical_attachment",
        arguments: %{materialization_handle: alias},
        action_module: HistoricalAttachmentAction
      }

      assert {:ok, expanded} =
               Factory.before_tool_call(tool_call, %{opaque_alias_scope: server_id})

      assert expanded.arguments.materialization_handle == canonical
    end
  end

  test "drain timeout kills in-flight server and next message uses replacement pid" do
    previous_force_drain = Application.get_env(:zaq, :agent_server_force_drain)
    Application.put_env(:zaq, :agent_server_force_drain, true)

    on_exit(fn ->
      if is_nil(previous_force_drain) do
        Application.delete_env(:zaq, :agent_server_force_drain)
      else
        Application.put_env(:zaq, :agent_server_force_drain, previous_force_drain)
      end
    end)

    owner = self()

    handler = fn conn, body ->
      payload = Jason.decode!(body)
      content = extract_request_content(payload)

      if String.contains?(content, "SLOW_REQUEST") do
        owner_ref = Process.monitor(owner)
        send(owner, {:slow_request_started, self()})

        receive do
          :release_slow_request -> Process.demonitor(owner_ref, [:flush])
          {:DOWN, ^owner_ref, :process, ^owner, _reason} -> :ok
        after
          30_000 -> flunk("slow request was never released")
        end
      end

      {200, streamed_reply(conn.request_path, "ok", "gpt-4.1-mini")}
    end

    {child_spec, endpoint} = OpenAIStub.server(handler, self())
    start_supervised!(child_spec)

    credential =
      ai_credential_fixture(%{
        name: "Drain Timeout Credential #{System.unique_integer([:positive, :monotonic])}",
        provider: "openai",
        endpoint: endpoint,
        api_key: "drain-key"
      })

    {:ok, configured_agent} =
      Agent.create_agent(%{
        name: "Drain Timeout Agent #{System.unique_integer([:positive])}",
        description: "",
        job: "You are a helper",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{"stream" => false}
      })

    server_id = "configured_agent_#{configured_agent.id}:drain_timeout"
    config = Zaq.TestSupport.ColdAgentConfig
    :code.delete(config)
    assert :code.soft_purge(config)
    refute :code.is_loaded(config)

    assert {:ok, server_ref} =
             ServerManager.ensure_server(configured_agent, server_id, nil,
               actor: @execution_actor,
               config: config,
               test_drain_timeout_ms: 200
             )

    assert :sys.get_state(ServerManager).drain_timeouts[server_id] == 200
    assert {:via, Registry, {registry, ^server_id}} = server_ref

    pid_before = Jido.AgentServer.whereis(registry, server_id)
    assert is_pid(pid_before)
    parent = self()

    {:ok, _slow_pid} =
      Task.start(fn ->
        result =
          try do
            case Factory.ask_with_config(
                   server_ref,
                   "SLOW_REQUEST",
                   configured_agent,
                   timeout: 15_000
                 ) do
              {:ok, %{request: request}} -> Factory.await(request, timeout: 20_000)
              error -> error
            end
          catch
            :exit, reason -> {:exit, reason}
          end

        send(parent, {:slow_result, result})
      end)

    assert_receive {:slow_request_started, slow_handler}, 15_000

    assert :ok = ServerManager.stop_server(configured_agent, server_id)

    monitor_ref = Process.monitor(pid_before)
    assert_receive {:DOWN, ^monitor_ref, :process, ^pid_before, _reason}, 2_000

    assert_receive {:slow_result, slow_result}, 21_000
    assert match?({:error, _}, slow_result) or match?({:exit, _}, slow_result)
    send(slow_handler, :release_slow_request)

    assert {:ok, server_ref_after} =
             ServerManager.ensure_server(configured_agent, server_id, nil,
               actor: @execution_actor
             )

    assert {:via, Registry, {registry, ^server_id}} = server_ref_after

    pid_after = Jido.AgentServer.whereis(registry, server_id)
    assert is_pid(pid_after)
    refute pid_after == pid_before

    assert {:ok, _answer} =
             ask_and_await_with_retry(server_ref_after, configured_agent, "FAST_REQUEST", 5)
  end

  defp ask_and_await_with_retry(_server_ref, _configured_agent, _content, 0),
    do: {:error, :retry_exhausted}

  defp ask_and_await_with_retry(server_ref, configured_agent, content, attempts_left)
       when attempts_left > 0 do
    result =
      with {:ok, %{request: request}} <-
             Factory.ask_with_config(server_ref, content, configured_agent, timeout: 15_000),
           {:ok, _answer} = ok <- Factory.await(request, timeout: 20_000) do
        ok
      else
        {:error, reason} = error ->
          if attempts_left > 1 and finch_queue_timeout?(reason) do
            Process.sleep(150)
            ask_and_await_with_retry(server_ref, configured_agent, content, attempts_left - 1)
          else
            error
          end
      end

    result
  end

  defp finch_queue_timeout?(reason) do
    reason
    |> inspect()
    |> String.contains?("Finch was unable to provide a connection within the timeout")
  end

  defp streamed_reply("/v1/chat/completions", text, model) do
    chunk =
      Jason.encode!(%{
        "id" => "chatcmpl-test",
        "object" => "chat.completion.chunk",
        "model" => model,
        "choices" => [%{"index" => 0, "delta" => %{"content" => text}, "finish_reason" => nil}]
      })

    done_chunk =
      Jason.encode!(%{
        "id" => "chatcmpl-test",
        "object" => "chat.completion.chunk",
        "model" => model,
        "choices" => [%{"index" => 0, "delta" => %{}, "finish_reason" => "stop"}],
        "usage" => %{"prompt_tokens" => 5, "completion_tokens" => 1, "total_tokens" => 6}
      })

    "data: #{chunk}\n\ndata: #{done_chunk}\n\ndata: [DONE]\n\n"
  end

  defp streamed_reply(_path, text, model) do
    delta_event = Jason.encode!(%{"delta" => text})

    completed_event =
      Jason.encode!(%{
        "response" => %{
          "id" => "resp_test",
          "model" => model,
          "usage" => %{"input_tokens" => 5, "output_tokens" => 1, "total_tokens" => 6}
        }
      })

    [
      "event: response.output_text.delta\n",
      "data: #{delta_event}\n\n",
      "event: response.completed\n",
      "data: #{completed_event}\n\n"
    ]
    |> IO.iodata_to_binary()
  end

  defp extract_request_content(%{"input" => input}) when is_list(input) do
    input
    |> Enum.flat_map(fn
      %{"content" => content} when is_list(content) ->
        Enum.map(content, fn
          %{"text" => text} when is_binary(text) -> text
          _ -> ""
        end)

      %{"content" => content} when is_binary(content) ->
        [content]

      _ ->
        []
    end)
    |> Enum.join(" ")
  end

  defp extract_request_content(%{"messages" => messages}) when is_list(messages) do
    messages
    |> Enum.map_join(" ", fn
      %{"content" => content} when is_binary(content) -> content
      %{"content" => content} when is_list(content) -> inspect(content)
      _ -> ""
    end)
  end

  defp extract_request_content(_), do: ""

  test "owned native request binding is idempotent but rejects a conflicting ID and stale token" do
    agent = valid_configured_agent(System.unique_integer([:positive]))
    scope = "native-binding:#{agent.id}"

    {:ok, ref} =
      ServerManager.ensure_server(agent, scope, nil,
        actor: @execution_actor,
        history_cursors: %{"transcript" => 0}
      )

    on_exit(fn -> ServerManager.stop_server(agent, scope) end)
    pid = GenServer.whereis(ref)

    assert {:ok, %{token: token}} =
             ServerManager.begin_history_request(scope, pid, @execution_actor)

    assert :ok = ServerManager.bind_native_history_request(scope, token, "native-1")
    assert :ok = ServerManager.bind_native_history_request(scope, token, "native-1")

    assert {:error, :history_binding_conflict} =
             ServerManager.bind_native_history_request(scope, token, "native-2")

    assert {:error, :stale_history_lease} =
             ServerManager.bind_native_history_request(scope, make_ref(), "native-2")

    assert :sys.get_state(ServerManager).history[scope].lease.request_id == "native-1"
  end

  test "owned lease refuses a conflicting history bind and stale adoption without disturbing its runtime" do
    agent = valid_configured_agent(System.unique_integer([:positive]))
    scope = "lease-bind:#{agent.id}"

    {:ok, ref} =
      ServerManager.ensure_server(agent, scope, nil,
        actor: @execution_actor,
        history_cursors: %{"transcript" => 0}
      )

    on_exit(fn -> ServerManager.stop_server(agent, scope) end)
    pid = GenServer.whereis(ref)

    assert {:ok, %{token: token}} =
             ServerManager.begin_history_request(scope, pid, @execution_actor)

    details = %{session: make_ref(), actor: @execution_actor}
    assert :ok = ServerManager.bind_history_request(scope, token, details)
    assert :ok = ServerManager.bind_history_request(scope, token, details)

    assert {:error, :history_binding_conflict} =
             ServerManager.bind_history_request(scope, token, %{details | session: make_ref()})

    assert {:error, :stale_history_lease} =
             ServerManager.adopt_history_request(scope, pid, make_ref(), details)

    assert GenServer.whereis(ref) == pid
    assert :sys.get_state(ServerManager).history[scope].lease.details == details
  end

  test "expired reservation fails before joining an owned history lease" do
    agent = valid_configured_agent(System.unique_integer([:positive]))
    scope = "expired-reservation:#{agent.id}"

    {:ok, ref} =
      ServerManager.ensure_server(agent, scope, nil,
        actor: @execution_actor,
        history_cursors: %{"transcript" => 0}
      )

    on_exit(fn -> ServerManager.stop_server(agent, scope) end)
    pid = GenServer.whereis(ref)
    deadline = System.monotonic_time(:millisecond) - 1

    assert {:error, :history_handoff_timeout} =
             GenServer.call(
               ServerManager,
               {:reserve_history_request, pid, @execution_actor, "input", deadline}
             )

    assert :sys.get_state(ServerManager).history[scope].lease == nil
    assert GenServer.whereis(ref) == pid
  end

  test "idle-expiry ignores another incarnation and a mismatched idle result" do
    agent = valid_configured_agent(System.unique_integer([:positive]))
    scope = "idle-fence:#{agent.id}"

    {:ok, ref} =
      ServerManager.ensure_server(agent, scope, nil,
        actor: @execution_actor,
        history_cursors: %{"transcript" => 0}
      )

    on_exit(fn -> ServerManager.stop_server(agent, scope) end)
    pid = GenServer.whereis(ref)
    other = self()
    send(ServerManager, {:expire_server, scope, other})
    send(ServerManager, {:history_idle_result, scope, other, :idle, :ok})
    send(ServerManager, {:history_idle_result, scope, pid, make_ref(), :ok})
    _ = :sys.get_state(ServerManager)

    assert GenServer.whereis(ref) == pid
    assert :sys.get_state(ServerManager).history[scope].retirement == nil
  end

  test "draining completion refuses to publish a lease and later stops its exact incarnation" do
    previous = Application.get_env(:zaq, :agent_server_force_drain)
    Application.put_env(:zaq, :agent_server_force_drain, true)
    on_exit(fn -> restore_env(:agent_server_force_drain, previous) end)

    agent = valid_configured_agent(System.unique_integer([:positive]))
    scope = "draining-completion:#{agent.id}"

    {:ok, ref} =
      ServerManager.ensure_server(agent, scope, nil,
        actor: @execution_actor,
        history_cursors: %{"transcript" => 0}
      )

    on_exit(fn -> ServerManager.stop_server(agent, scope) end)
    pid = GenServer.whereis(ref)
    monitor = Process.monitor(pid)

    assert {:ok, %{token: token}} =
             ServerManager.begin_history_request(scope, pid, @execution_actor)

    assert :ok = ServerManager.stop_server(agent, scope)

    assert {:error, :server_draining} =
             ServerManager.complete_history_request(
               scope,
               token,
               AIContext.new(),
               %{"transcript" => 1}
             )

    assert :sys.get_state(ServerManager).history[scope] == nil

    assert {:error, :server_draining} =
             ServerManager.begin_history_request(scope, pid, @execution_actor)

    assert_receive {:DOWN, ^monitor, :process, ^pid, _}, 2_000
    assert GenServer.whereis(ref) == nil
  end

  test "stale incarnation cannot acquire a history lease or stop its replacement" do
    agent = valid_configured_agent(System.unique_integer([:positive]))
    scope = "stale-incarnation:#{agent.id}"
    opts = [actor: @execution_actor, history_cursors: %{"transcript" => 0}]
    assert {:ok, ref} = ServerManager.ensure_server(agent, scope, nil, opts)
    on_exit(fn -> ServerManager.stop_server(agent, scope) end)
    old_pid = GenServer.whereis(ref)
    monitor = Process.monitor(old_pid)
    assert :ok = ServerManager.stop_server(agent, scope)
    assert_receive {:DOWN, ^monitor, :process, ^old_pid, _}, 1_000

    assert {:ok, ^ref} = ServerManager.ensure_server(agent, scope, nil, opts)
    new_pid = GenServer.whereis(ref)
    refute old_pid == new_pid

    assert {:error, :stale_runtime} =
             ServerManager.begin_history_request(scope, old_pid, @execution_actor)

    assert :ok = ServerManager.stop_server_if_current(agent, scope, old_pid)
    assert GenServer.whereis(ref) == new_pid
    assert :ok = ServerManager.stop_server(agent, scope)
  end

  test "stopping a missing runtime is idempotent without inventing a dependency" do
    agent = valid_configured_agent(System.unique_integer([:positive]))
    scope = "missing-idempotent:#{agent.id}"
    assert :ok = ServerManager.stop_server(agent, scope)
    assert :ok = ServerManager.stop_server(agent, scope)
    assert ServerManager.credential_dependency(scope) == nil
  end

  test "native target revalidation fences stale lease tokens and malformed runtime selectors" do
    agent = valid_configured_agent(System.unique_integer([:positive]))
    scope = "target-fence:#{agent.id}"

    {:ok, ref} =
      ServerManager.ensure_server(agent, scope, nil,
        actor: @execution_actor,
        history_cursors: %{"transcript" => 0}
      )

    on_exit(fn -> ServerManager.stop_server(agent, scope) end)
    pid = GenServer.whereis(ref)

    assert {:ok, %{token: token}} =
             ServerManager.begin_history_request(scope, pid, @execution_actor)

    assert :ok = ServerManager.bind_native_history_request(scope, token, "native-target")

    target = %{
      server_id: scope,
      runtime_pid: pid,
      lease_token: token,
      request_id: "native-target"
    }

    assert :ok = ServerManager.current_request_target(target)

    assert {:error, :stale_runtime} =
             ServerManager.current_request_target(%{target | lease_token: make_ref()})

    assert {:error, :stale_runtime} =
             ServerManager.current_request_target(%{target | request_id: "other"})

    assert {:ok, []} =
             ServerManager.runtime_candidates(@execution_actor, scope, :invalid_selector)

    assert {:ok, [%{runtime_pid: ^pid, lease_token: ^token}]} =
             ServerManager.runtime_candidates(@execution_actor, scope, %{agent_id: agent.id})
  end

  describe "runtime crash propagation" do
    test "a crashed runtime terminates its stream owner and releases pending waiters" do
      {agent, scope, pid} = start_history_runtime("crashed-owner")
      parent = self()

      {owner, owner_monitor, _lease} =
        start_history_owner(scope, pid, fn _lease ->
          request = Jido.AI.Request.Handle.new("crashed-owner-request", pid, "Question")
          request |> Jido.AI.Request.Stream.events() |> Enum.to_list()
        end)

      {_other_agent, other_scope, other_pid} = start_history_runtime("unaffected-owner")
      {other_owner, _, _} = start_history_owner(other_scope, other_pid)

      manager = Process.whereis(ServerManager)
      :erlang.trace(manager, true, [:receive])
      on_exit(fn -> :erlang.trace(manager, false, [:receive]) end)

      waiter =
        start_supervised!(
          {Task,
           fn ->
             result = ServerManager.reserve_history_request(pid, @execution_actor, "followup")
             send(parent, {:crash_waiter_result, result})
           end},
          id: :crash_waiter
        )

      assert_receive {:trace, ^manager, :receive,
                      {:"$gen_call", {^waiter, _}, {:reserve_history_request, ^pid, _, _, _}}},
                     1_000

      assert length(:sys.get_state(manager).history[scope].waiters) == 1
      Process.exit(pid, :kill)

      assert_receive {:DOWN, ^owner_monitor, :process, ^owner, {:agent_runtime_down, :killed}},
                     1_000

      assert_receive {:crash_waiter_result, {:error, :stale_runtime}}, 1_000
      state = :sys.get_state(manager)
      refute Map.has_key?(state.history, scope)
      refute Map.has_key?(state.monitors, scope)
      assert state.history[other_scope].lease.owner == other_owner
      assert Process.alive?(other_owner)
      assert :ok = ServerManager.stop_server(agent, scope)
    end

    test "a runtime without a lease only loses its tracking" do
      {_agent, scope, pid} = start_history_runtime("no-owner")
      manager = Process.whereis(ServerManager)
      monitor = :sys.get_state(manager).monitors[scope]
      :erlang.trace(manager, true, [:receive])
      on_exit(fn -> :erlang.trace(manager, false, [:receive]) end)

      Process.exit(pid, :kill)

      assert_receive {:trace, ^manager, :receive, {:DOWN, ^monitor, :process, ^pid, :killed}},
                     1_000

      refute Map.has_key?(:sys.get_state(manager).history, scope)
    end

    test "a completed lease owner survives a later runtime crash" do
      {_agent, scope, pid} = start_history_runtime("completed-owner")
      parent = self()

      {owner, _, _lease} =
        start_history_owner(scope, pid, fn lease ->
          assert :ok =
                   ServerManager.complete_history_request(
                     scope,
                     lease.token,
                     AIContext.new(),
                     %{"transcript" => 0}
                   )

          send(parent, {:history_owner_completed, self()})

          receive do
            :stop -> :ok
          end
        end)

      assert_receive {:history_owner_completed, ^owner}, 1_000
      state = :sys.get_state(ServerManager)
      assert state.history[scope].lease == nil
      monitor = state.monitors[scope]

      :erlang.trace(Process.whereis(ServerManager), true, [:receive])
      on_exit(fn -> :erlang.trace(Process.whereis(ServerManager), false, [:receive]) end)
      Process.exit(pid, :kill)

      assert_receive {:trace, _, :receive, {:DOWN, ^monitor, :process, ^pid, :killed}}, 1_000
      refute Map.has_key?(:sys.get_state(ServerManager).history, scope)
      assert Process.alive?(owner)
    end

    test "explicit stop and forced drain do not terminate the lease owner" do
      previous = Application.get_env(:zaq, :agent_server_force_drain)
      on_exit(fn -> restore_env(:agent_server_force_drain, previous) end)

      for force_drain? <- [false, true] do
        Application.put_env(:zaq, :agent_server_force_drain, force_drain?)
        {agent, scope, pid} = start_history_runtime("managed-stop")
        {owner, _, _lease} = start_history_owner(scope, pid)
        assert :ok = ServerManager.stop_server(agent, scope)
        state = :sys.get_state(ServerManager)

        if force_drain? do
          ref = Map.fetch!(state.draining, scope)
          send(ServerManager, {:force_stop_server, scope, ref})
        end

        refute Map.has_key?(:sys.get_state(ServerManager).history, scope)
        assert Process.alive?(owner)
      end
    end

    test "an abandoned owner still stops its runtime" do
      {_agent, scope, pid} = start_history_runtime("abandoned-owner")
      {owner, owner_monitor, _lease} = start_history_owner(scope, pid)
      runtime_monitor = Process.monitor(pid)

      send(owner, :stop)
      assert_receive {:DOWN, ^owner_monitor, :process, ^owner, :normal}, 1_000
      assert_receive {:DOWN, ^runtime_monitor, :process, ^pid, _reason}, 1_000
      refute Map.has_key?(:sys.get_state(ServerManager).history, scope)
    end

    property "only an unexpected crash of the leased incarnation terminates its owner" do
      check all(
              boundary <-
                member_of([
                  :unknown_monitor,
                  :other_pid,
                  :normal,
                  :shutdown,
                  :shutdown_tuple,
                  :draining
                ]),
              max_runs: 20
            ) do
        owner = start_supervised!({Elixir.Agent, fn -> :owner end}, id: make_ref())
        pid = self()
        monitor = make_ref()
        scope = "crash-boundary"

        history =
          HistoryLifecycle.initialize(%{}, scope, pid, %{"transcript" => 0})

        {:reply, {:ok, _lease}, history} =
          HistoryLifecycle.begin_request(history, scope, pid, {owner, make_ref()})

        state = %{
          empty_server_manager_state()
          | monitors: %{scope => monitor},
            history: history,
            draining: if(boundary == :draining, do: %{scope => make_ref()}, else: %{})
        }

        ref = if boundary == :unknown_monitor, do: make_ref(), else: monitor
        dead_pid = if boundary == :other_pid, do: owner, else: pid

        reason =
          case boundary do
            :normal -> :normal
            :shutdown -> :shutdown
            :shutdown_tuple -> {:shutdown, :managed}
            _ -> :killed
          end

        assert {:noreply, _state} =
                 ServerManager.handle_info({:DOWN, ref, :process, dead_pid, reason}, state)

        assert Elixir.Agent.get(owner, & &1) == :owner
        HistoryLifecycle.drop(history, scope)
      end
    end
  end

  test "a native target without a live lease accepts nil but rejects a stale token" do
    {_agent, scope, pid} = start_history_runtime("target-without-lease")
    target = %{server_id: scope, runtime_pid: pid, lease_token: nil, request_id: "native-target"}

    assert :ok = ServerManager.current_request_target(target)

    assert {:error, :stale_runtime} =
             ServerManager.current_request_target(%{target | lease_token: make_ref()})

    assert Process.alive?(pid)
  end

  test "aborting an old owned lease clears its history without stopping its replacement" do
    server_id = "abort-replaced:#{System.unique_integer([:positive])}"
    registry = Jido.registry_name(Zaq.Agent.Jido)
    replacement_pid = start_registered_dummy_server(registry, server_id)
    on_exit(fn -> stop_registered_dummy_server(replacement_pid) end)
    replacement_pid_monitor = Process.monitor(replacement_pid)

    old_pid =
      start_supervised!(
        {Task,
         fn ->
           receive do
             :stop -> :ok
           end
         end},
        id: make_ref()
      )

    old_pid_monitor = Process.monitor(old_pid)

    history =
      HistoryLifecycle.initialize(%{}, server_id, old_pid, %{"transcript" => 0}, @execution_actor)

    {:reply, {:ok, lease}, history} =
      HistoryLifecycle.begin_request(history, server_id, old_pid, {self(), make_ref()})

    send(old_pid, :stop)
    assert_receive {:DOWN, ^old_pid_monitor, :process, ^old_pid, :normal}, 1_000

    state = %{
      empty_server_manager_state()
      | server_to_agent: %{server_id => 77},
        history: history
    }

    rest = Map.delete(state, :history)

    assert {:reply, :ok, next_state} =
             ServerManager.handle_call(
               {:abort_history_request, server_id, lease.token},
               {self(), make_ref()},
               state
             )

    assert next_state.history == %{}
    assert Map.delete(next_state, :history) == rest
    assert Registry.lookup(registry, server_id) == [{replacement_pid, nil}]
    assert Process.alive?(replacement_pid)

    assert {:reply, {:error, :stale_history_lease}, ^next_state} =
             ServerManager.handle_call(
               {:abort_history_request, server_id, lease.token},
               {self(), make_ref()},
               next_state
             )

    stop_registered_dummy_server(replacement_pid)
    assert_receive {:DOWN, ^replacement_pid_monitor, :process, ^replacement_pid, :normal}, 1_000
  end

  test "legacy idle retirement retries a busy result and then stops the runtime" do
    {_agent, scope, pid} = start_history_runtime("legacy-idle-retry")
    monitor = Process.monitor(pid)
    empty_state = empty_server_manager_state()

    assert {:noreply, ^empty_state} =
             ServerManager.handle_info(
               {:history_idle_result, scope, pid, :idle, {:error, :runtime_busy}},
               empty_state
             )

    assert_receive {:expire_server, ^scope, ^pid}, 1_000

    assert {:noreply, ^empty_state} =
             ServerManager.handle_info({:expire_server, scope, pid}, empty_state)

    assert_receive {:history_idle_result, ^scope, ^pid, :idle, _actual_result}, 1_000

    assert {:noreply, ^empty_state} =
             ServerManager.handle_info(
               {:history_idle_result, scope, pid, :idle, :ok},
               empty_state
             )

    assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}, 1_000

    registry = Jido.registry_name(Zaq.Agent.Jido)

    assert eventually(fn ->
             case Jido.AgentServer.whereis(registry, scope) do
               nil -> true
               ^pid -> false
               replacement -> flunk("retired runtime was replaced by #{inspect(replacement)}")
             end
           end)
  end

  test "history retirement retries busy probes and ignores superseded replies" do
    {_agent, scope, pid} = start_history_runtime("history-retirement-retry")
    monitor = Process.monitor(pid)
    live_state = :sys.get_state(ServerManager)
    history_entry = Map.fetch!(live_state.history, scope)
    state = %{empty_server_manager_state() | history: %{scope => history_entry}}

    assert {:noreply, requested} =
             ServerManager.handle_info({:expire_server, scope, pid}, state)

    first_ref = requested.history[scope].retirement
    assert is_reference(first_ref)
    assert_receive {:history_idle_result, ^scope, ^pid, ^first_ref, _actual_result}, 1_000

    assert {:noreply, retrying} =
             ServerManager.handle_info(
               {:history_idle_result, scope, pid, first_ref, {:error, :runtime_busy}},
               requested
             )

    assert retrying.history[scope].retirement == :requested
    assert Process.alive?(pid)

    assert {:noreply, ^retrying} =
             ServerManager.handle_info(
               {:history_idle_result, scope, pid, first_ref, :ok},
               retrying
             )

    assert_receive {:check_history_retirements, ^scope, ^pid}, 1_000

    assert {:noreply, checking} =
             ServerManager.handle_info({:check_history_retirements, scope, pid}, retrying)

    second_ref = checking.history[scope].retirement
    assert is_reference(second_ref)
    refute second_ref == first_ref
    assert_receive {:history_idle_result, ^scope, ^pid, ^second_ref, _actual_result}, 1_000

    assert {:noreply, stopping} =
             ServerManager.handle_info(
               {:history_idle_result, scope, pid, second_ref, :ok},
               checking
             )

    assert stopping.history[scope].retirement == :stopping
    assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}, 1_000
  end

  test "authentication ticks without an expiry leave the current runtime alone" do
    {_agent, scope, pid} = start_history_runtime("authentication-without-expiry")

    for credential_dependencies <- [
          %{},
          %{scope => %{credential_id: 1, effective_person_id: nil, grant_id: 2, expires_at: nil}}
        ] do
      state = %{empty_server_manager_state() | credential_dependencies: credential_dependencies}

      assert {:noreply, ^state} =
               ServerManager.handle_info({:expire_authentication, scope, pid}, state)

      assert Process.alive?(pid)
    end
  end

  test "ensure_server fails closed for a live registry entry with a non-Jido status reply" do
    config = valid_configured_agent(System.unique_integer([:positive]))
    scope = "invalid-status:#{config.id}"
    registry = Jido.registry_name(Zaq.Agent.Jido)
    pid = start_registered_status_stub(registry, scope)
    on_exit(fn -> stop_registered_dummy_server(pid) end)
    before = :sys.get_state(ServerManager)

    assert {:error, :missing_execution_actor} =
             ServerManager.ensure_server(config, scope, nil, actor: @execution_actor)

    assert Registry.lookup(registry, scope) == [{pid, nil}]
    assert :sys.get_state(ServerManager) == before
  end

  test "ensure_server fails closed when the current runtime status snapshot raises" do
    config = valid_configured_agent(System.unique_integer([:positive]))
    scope = "raising-status:#{config.id}"
    registry = Jido.registry_name(Zaq.Agent.Jido)

    pid =
      start_registered_status_stub(
        registry,
        scope,
        %Jido.AgentServer.State{
          id: scope,
          agent_module: RaisingStrategyAgent,
          agent: %{state: %{requests: %{}}},
          lifecycle: %{},
          registry: registry,
          jido: Zaq.Agent.Jido
        }
      )

    on_exit(fn -> stop_registered_dummy_server(pid) end)
    before = :sys.get_state(ServerManager)

    assert {:error, :missing_execution_actor} =
             ServerManager.ensure_server(config, scope, nil, actor: @execution_actor)

    assert Registry.lookup(registry, scope) == [{pid, nil}]
    assert :sys.get_state(ServerManager) == before
  end

  test "ensure_server handles a runtime exit while requesting its status" do
    config = valid_configured_agent(System.unique_integer([:positive]))
    scope = "exiting-status-ensure:#{config.id}"
    pid = start_registered_exiting_status_stub(Jido.registry_name(Zaq.Agent.Jido), scope)
    monitor = Process.monitor(pid)
    manager_pid = Process.whereis(ServerManager)
    before = :sys.get_state(ServerManager)

    assert {:error, :missing_execution_actor} =
             ServerManager.ensure_server(config, scope, nil, actor: @execution_actor)

    assert_receive {:DOWN, ^monitor, :process, ^pid, :shutdown}, 1_000
    assert Process.whereis(ServerManager) == manager_pid
    assert :sys.get_state(ServerManager) == before
  end

  test "history admission handles a runtime exit while requesting its status" do
    scope = "exiting-status-history:#{System.unique_integer([:positive])}"
    pid = start_registered_exiting_status_stub(Jido.registry_name(Zaq.Agent.Jido), scope)
    monitor = Process.monitor(pid)
    history = HistoryLifecycle.initialize(%{}, scope, pid, %{"transcript" => 0})

    state = %{empty_server_manager_state() | history: history}

    assert {:reply, {:error, :stale_runtime}, next_state} =
             ServerManager.handle_call(
               {:begin_history_request, scope, pid, @execution_actor},
               {self(), make_ref()},
               state
             )

    assert next_state.history == history

    assert_receive {:DOWN, ^monitor, :process, ^pid, :shutdown}, 1_000
  end

  test "startup skips restarting children and kills survivors reported not found" do
    survivor =
      start_supervised!(
        {Task,
         fn ->
           receive do
             :release -> :ok
           end
         end},
        id: make_ref()
      )

    monitor = Process.monitor(survivor)

    swap_dynamic_supervisor(
      which_children_response: [
        {:undefined, :restarting, :worker, []},
        {:undefined, survivor, :worker, []}
      ],
      terminate_child_response: {:error, :not_found}
    )

    assert {:ok, state} = ServerManager.init([])
    assert state == empty_server_manager_state()
    assert_receive {:terminate_child, ^survivor}
    refute_receive {:terminate_child, _}
    assert_receive {:DOWN, ^monitor, :process, ^survivor, :killed}, 1_000
  end

  test "startup tolerates an absent dynamic supervisor" do
    assert :ok =
             Supervisor.terminate_child(Zaq.Agent.Supervisor, Zaq.Agent.AgentServerSupervisor)

    on_exit(fn ->
      assert {:ok, restored_pid} =
               Supervisor.restart_child(Zaq.Agent.Supervisor, Zaq.Agent.AgentServerSupervisor)

      assert is_pid(restored_pid)
    end)

    assert Process.whereis(Zaq.Agent.AgentServerSupervisor) == nil
    assert {:ok, state} = ServerManager.init([])
    assert state == empty_server_manager_state()
  end

  defp start_history_runtime(label) do
    agent = valid_configured_agent(System.unique_integer([:positive]))
    scope = "#{label}:#{agent.id}"

    assert {:ok, ref} =
             ServerManager.ensure_server(agent, scope, nil,
               actor: @execution_actor,
               history_cursors: %{"transcript" => 0}
             )

    on_exit(fn -> ServerManager.stop_server(agent, scope) end)
    {agent, scope, GenServer.whereis(ref)}
  end

  defp start_history_owner(
         scope,
         pid,
         consume \\ fn _lease ->
           receive do
             :stop -> :ok
           end
         end
       ) do
    parent = self()

    owner =
      start_supervised!(
        {Task,
         fn ->
           assert {:ok, lease} = ServerManager.begin_history_request(scope, pid, @execution_actor)
           send(parent, {:history_owner_ready, self(), lease})
           consume.(lease)
         end},
        id: make_ref()
      )

    monitor = Process.monitor(owner)
    assert_receive {:history_owner_ready, ^owner, lease}, 1_000
    {owner, monitor, lease}
  end

  defp restart_manager do
    assert :ok = Supervisor.terminate_child(Zaq.Agent.Supervisor, ServerManager)
    assert {:ok, pid} = Supervisor.restart_child(Zaq.Agent.Supervisor, ServerManager)
    :sys.get_state(pid)
  end

  defp empty_server_manager_state do
    %{
      fingerprints: %{},
      agent_servers: %{},
      server_to_agent: %{},
      runtime_bindings: %{},
      credential_dependencies: %{},
      draining: %{},
      monitors: %{},
      history: %{}
    }
  end

  defp valid_configured_agent(id) do
    %ConfiguredAgent{
      id: id,
      name: "Fake Supervisor Agent #{id}",
      job: "test job",
      model: "gpt-4.1-mini",
      credential: %{provider: "openai", endpoint: "https://api.openai.com/v1"},
      credential_id: nil,
      strategy: "react",
      enabled_tool_keys: [],
      enabled_mcp_endpoint_ids: [],
      conversation_enabled: false,
      active: true,
      advanced_options: %{}
    }
  end

  defp swap_dynamic_supervisor(opts) do
    assert :ok = Supervisor.terminate_child(Zaq.Agent.Supervisor, Zaq.Agent.AgentServerSupervisor)
    {:ok, pid} = FakeDynamicSupervisor.start_link(Keyword.put_new(opts, :notify_pid, self()))
    Process.unlink(pid)

    on_exit(fn ->
      if Process.alive?(pid), do: GenServer.stop(pid)

      assert {:ok, restored_pid} =
               Supervisor.restart_child(Zaq.Agent.Supervisor, Zaq.Agent.AgentServerSupervisor)

      assert is_pid(restored_pid)
    end)

    pid
  end

  defp stop_jido_registry do
    registry = Jido.registry_name(Zaq.Agent.Jido)
    assert :ok = Supervisor.terminate_child(Zaq.Agent.Jido, registry)

    on_exit(fn ->
      assert {:ok, pid} = Supervisor.restart_child(Zaq.Agent.Jido, registry)
      assert is_pid(pid)
    end)
  end

  defp restore_env(key, nil), do: Application.delete_env(:zaq, key)
  defp restore_env(key, value), do: Application.put_env(:zaq, key, value)

  defp start_registered_dummy_server(registry, server_id) do
    parent = self()

    pid =
      spawn(fn ->
        {:ok, _} = Registry.register(registry, server_id, nil)
        send(parent, {:dummy_server_registered, self(), server_id})

        receive do
          :stop -> :ok
        end
      end)

    assert_receive {:dummy_server_registered, ^pid, ^server_id}, 1_000
    pid
  end

  defp start_registered_status_stub(registry, server_id, get_state \\ %{raw_state: %{}}) do
    parent = self()

    pid =
      spawn(fn ->
        {:ok, _} = Registry.register(registry, server_id, nil)
        send(parent, {:status_stub_registered, self(), server_id})
        status_stub_loop(get_state)
      end)

    assert_receive {:status_stub_registered, ^pid, ^server_id}, 1_000
    pid
  end

  defp start_registered_exiting_status_stub(registry, server_id) do
    parent = self()

    pid =
      spawn(fn ->
        {:ok, _} = Registry.register(registry, server_id, nil)
        send(parent, {:exiting_status_stub_registered, self(), server_id})

        receive do
          {:"$gen_call", _from, :get_state} -> exit(:shutdown)
          :stop -> :ok
        end
      end)

    assert_receive {:exiting_status_stub_registered, ^pid, ^server_id}, 1_000
    pid
  end

  defp status_stub_loop(get_state) do
    receive do
      {:"$gen_call", from, :get_state} ->
        GenServer.reply(from, {:ok, get_state})
        status_stub_loop(get_state)

      :stop ->
        :ok
    end
  end

  defp stop_registered_dummy_server(pid) when is_pid(pid) do
    if Process.alive?(pid), do: send(pid, :stop)
  end

  defp eventually(fun, attempts \\ 50)

  defp eventually(fun, attempts) when attempts > 0 do
    if fun.() do
      true
    else
      Process.sleep(10)
      eventually(fun, attempts - 1)
    end
  end

  defp eventually(_fun, 0), do: false
end
