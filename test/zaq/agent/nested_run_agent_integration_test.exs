defmodule Zaq.Agent.NestedRunAgentIntegrationTest do
  @moduledoc """
  Integration tests T1 & T2 from the run_agent per-execution plan: `run_agent`
  must work as an **LLM tool call inside another agent** — Agent X's LLM decides
  to call `run_agent(Y)` to get an answer — from BOTH a workflow origin (T1) and
  a channel-message origin (T2).

  Chain per test: parent X runs → X's LLM emits a `run_agent` tool call → the
  RunAgent tool dispatches to Agent Y (real NodeRouter) → Y answers → the answer
  returns to X as the tool result → X produces its final answer. Only the LLM
  HTTP edge is mocked; both agents share one stub that branches on the
  system-prompt marker and on whether a tool result is being fed back.

  RED until `run_agent` is registered as a tool (G1) and builds its incoming from
  the tool-call context (G4).
  """
  use Zaq.DataCase, async: false

  import Zaq.SystemConfigFixtures

  alias Jido.AI.Context, as: AIContext
  alias Zaq.Accounts.Person
  alias Zaq.Agent
  alias Zaq.Agent.Executor
  alias Zaq.Agent.Factory
  alias Zaq.Agent.ServerManager
  alias Zaq.Agent.Tools.DataSource.GetDocument
  alias Zaq.Agent.Tools.Workflow.RunAgent
  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Engine.Connect
  alias Zaq.Engine.Messages.Incoming
  alias Zaq.Engine.Workflows
  alias Zaq.Identity.ExecutionActor
  alias Zaq.Materialization.Handle
  alias Zaq.System, as: ZaqSystem
  alias Zaq.TestSupport.{AgentConfig, CredentialMutationJob, MultiAgentOpenAIStub, OpenAIStub}

  defmodule SlowDrainConfig do
    def get(:zaq, :agent_server_drain_timeout_ms, _default), do: 200
    def get(app, key, default), do: Zaq.Config.get(app, key, default)
  end

  setup do
    # Workflow lifecycle events (T1) dispatch through Zaq.NodeRouterMock in test;
    # the agent path uses the real router. Make the stub global so any process in
    # the chain sees it.
    Mox.set_mox_global()
    stub(Zaq.NodeRouterMock, :dispatch, fn event -> event end)
    :ok
  end

  # X's LLM: first turn → call run_agent(Y); after the tool result → final text.
  # Y's LLM: answer. `y_id_ref` is an :atomics cell filled once Y exists, so one
  # stub can be started before the agents are created.
  defp nested_handler(test_pid, y_id_ref, extra_arguments) do
    fn conn, body ->
      send(test_pid, {:llm_request, body})

      send(
        test_pid,
        {:nested_llm_authorization, Plug.Conn.get_req_header(conn, "authorization")}
      )

      sse =
        cond do
          body =~ "MARKER_AGENT_Y" ->
            MultiAgentOpenAIStub.text_sse("ANSWER_FROM_Y", "gpt-4.1-mini")

          MultiAgentOpenAIStub.tool_result?(body) ->
            MultiAgentOpenAIStub.text_sse("X_FINAL_OK", "gpt-4.1-mini")

          true ->
            MultiAgentOpenAIStub.tool_call_sse(
              "run_agent",
              Map.merge(
                %{agent_id: :atomics.get(y_id_ref, 1), input: "ask Y"},
                extra_arguments.(body)
              ),
              model: "gpt-4.1-mini"
            )
        end

      {200, sse}
    end
  end

  # X's LLM calls run_agent(Y) WITH a `context` argument on the first turn, then
  # returns a final answer once the tool result comes back. Y never runs — the
  # CaptureIncomingRouter intercepts the run_agent dispatch — so no MARKER_AGENT_Y
  # branch is needed.
  defp context_tool_call_handler(test_pid, y_id_ref) do
    fn _conn, body ->
      send(test_pid, {:llm_request, body})

      sse =
        if MultiAgentOpenAIStub.tool_result?(body) do
          MultiAgentOpenAIStub.text_sse("X_FINAL_OK", "gpt-4.1-mini")
        else
          MultiAgentOpenAIStub.tool_call_sse(
            "run_agent",
            %{
              agent_id: :atomics.get(y_id_ref, 1),
              input: "ask Y",
              context: [
                %{role: "user", content: "earlier user turn"},
                %{
                  role: "tool",
                  content: "earlier tool output",
                  tool_call_id: "t1",
                  name: "lookup"
                }
              ]
            },
            model: "gpt-4.1-mini"
          )
        end

      {200, sse}
    end
  end

  defp create_x_and_y(endpoint) do
    credential =
      ai_credential_fixture(%{
        name: "Nested Cred #{System.unique_integer([:positive, :monotonic])}",
        provider: "openai",
        endpoint: endpoint,
        api_key: "test-key"
      })

    {:ok, agent_y} =
      Agent.create_agent(%{
        name: "Nested Y #{System.unique_integer([:positive])}",
        description: "",
        job: "MARKER_AGENT_Y. Answer briefly.",
        model: "gpt-4.1-mini",
        model_max_context_tokens: 6_000,
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{"stream" => false}
      })

    {:ok, agent_x} =
      Agent.create_agent(%{
        name: "Nested X #{System.unique_integer([:positive])}",
        description: "",
        job: "MARKER_AGENT_X. Use the run_agent tool to consult agent Y, then answer.",
        model: "gpt-4.1-mini",
        model_max_context_tokens: 6_000,
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: ["workflow.run_agent"],
        conversation_enabled: false,
        active: true,
        advanced_options: %{"stream" => false}
      })

    {agent_x, agent_y}
  end

  defp setup_nested(test_pid, extra_arguments \\ fn _body -> %{} end) do
    y_id_ref = :atomics.new(1, [])

    {child_spec, endpoint} =
      OpenAIStub.server(nested_handler(test_pid, y_id_ref, extra_arguments), test_pid)

    start_supervised!(child_spec)

    {agent_x, agent_y} = create_x_and_y(endpoint)
    :atomics.put(y_id_ref, 1, agent_y.id)

    on_exit(fn ->
      _ = ServerManager.stop_server(agent_x)
      _ = ServerManager.stop_server(agent_y)
    end)

    {agent_x, agent_y}
  end

  defp source_event(actor \\ %{kind: :system, subject: "nested-integration"}) do
    %{
      "actor" => actor,
      "request" => nil,
      "assigns" => %{"trigger_type" => "manual"},
      "trace_id" => Ecto.UUID.generate()
    }
  end

  defp lazy_records do
    for id <- ["second.pdf", "first.pdf"] do
      {:ok, handle} =
        Handle.issue("data_source_document", %{"provider" => "disk", "file_id" => id})

      {:ok, record} =
        Provenance.seal(%Record{
          id: id,
          name: id,
          kind: :file,
          mime_type: "application/pdf",
          materialization_handle: handle
        })

      record
    end
  end

  defp prompt_attachments(body) do
    [_text, attachments] =
      body
      |> MultiAgentOpenAIStub.latest_user_message()
      |> String.split("\nAttachments:\n", parts: 2)

    attachments |> String.split("\n", parts: 2) |> hd() |> Jason.decode!()
  end

  defp drain_llm_bodies(acc) do
    receive do
      {:llm_request, body} -> drain_llm_bodies([body | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp drain_authorizations(tag, acc \\ []) do
    receive do
      {^tag, authorization} -> drain_authorizations(tag, [authorization | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # Base server ids registered in the Jido agent registry, each shaped
  # "<agent_name>:<scope>". The react strategy also registers internal worker
  # children under "<server_id>/react_worker"; those are excluded so we assert on
  # the spawned agent server itself.
  defp spawned_server_ids do
    Zaq.Agent.Jido
    |> Jido.registry_name()
    |> Registry.select([{{:"$1", :_, :_}, [], [:"$1"]}])
    |> Enum.reject(&String.contains?(&1, "/"))
  end

  defp server_ids_for(agent_name) do
    Enum.filter(spawned_server_ids(), &String.starts_with?(&1, agent_name <> ":"))
  end

  defp assert_server_actor(server_id, actor) do
    server = Jido.AgentServer.whereis(Jido.registry_name(Zaq.Agent.Jido), server_id)
    assert {:ok, status} = Jido.AgentServer.status(server)
    assert {:ok, expected} = ExecutionActor.validate(actor)
    assert Map.take(status.raw_state.execution_actor, Map.keys(expected)) == expected
    assert status.raw_state.runtime_config.execution_actor == status.raw_state.execution_actor

    assert ExecutionActor.identity(status.raw_state.execution_actor) ==
             ExecutionActor.identity(expected)
  end

  defp server_pid(server_id) do
    registry = Jido.registry_name(Zaq.Agent.Jido)
    assert [{pid, _value}] = Registry.lookup(registry, server_id)
    pid
  end

  defp capture_credential_notification(credential_id, mutation) do
    CredentialMutationJob.capture!(credential_id, mutation)
  end

  defp deliver_credential_notification(job) do
    assert :ok = CredentialMutationJob.deliver!(job, "workflow-credential-test")
  end

  test "workflow runs preserve distinct originating identities and per-step isolation" do
    test_pid = self()

    {child, endpoint} =
      OpenAIStub.server(
        fn conn, _body ->
          send(
            test_pid,
            {:workflow_llm_authorization, Plug.Conn.get_req_header(conn, "authorization")}
          )

          {200, MultiAgentOpenAIStub.text_sse("STEP_OK", "gpt-4.1-mini")}
        end,
        test_pid
      )

    start_supervised!(child)
    {unused_x, agent} = create_x_and_y(endpoint)
    first_person = Repo.insert!(Person.changeset(%Person{}, %{full_name: "First Actor"}))
    second_person = Repo.insert!(Person.changeset(%Person{}, %{full_name: "Second Actor"}))
    ai_credential = ZaqSystem.get_ai_provider_credential(agent.credential_id)
    connect_credential = Connect.get_credential!(ai_credential.connect_credential_id)

    assert {:ok, connect_credential} =
             Connect.update_credential(connect_credential, %{
               personal_credential_policy: :optional
             })

    assert {:ok, _} =
             Connect.replace_credential_grant(
               connect_credential,
               {:person, first_person.id},
               %{api_key: "workflow-first-key"}
             )

    assert {:ok, _} =
             Connect.replace_credential_grant(
               connect_credential,
               {:person, second_person.id},
               %{api_key: "workflow-second-key"}
             )

    on_exit(fn ->
      ServerManager.stop_server(unused_x)
      ServerManager.stop_server(agent)
    end)

    {:ok, workflow} =
      Workflows.create_workflow(%{
        name: "Actor isolation #{System.unique_integer([:positive])}",
        status: "active",
        nodes:
          Enum.map(0..1, fn index ->
            %{
              name: "step#{index}",
              type: "action",
              module: "Zaq.Agent.Tools.Workflow.RunAgent",
              params: %{"agent_id" => agent.id, "input" => "hello"},
              index: index
            }
          end),
        edges: [%{from: "step0", to: "step1", mapping: %{}}]
      })

    for {actor, expected_authorization} <- [
          {%{person: %{id: first_person.id}}, "Bearer workflow-first-key"},
          {%{person: %{id: second_person.id}}, "Bearer workflow-second-key"},
          {%{kind: :system, subject: "workflow-system-test"}, "Bearer test-key"}
        ] do
      assert {:ok, run} = Workflows.create_and_start_run(workflow, source_event(actor))
      assert run.status == "completed"
      assert Enum.map(Workflows.list_step_runs(run.id), & &1.status) == ["completed", "completed"]

      assert drain_authorizations(:workflow_llm_authorization) ==
               List.duplicate([expected_authorization], 2)

      for index <- 0..1 do
        assert_server_actor("#{agent.name}:workflow:run:#{run.id}:step:#{index}", actor)
      end
    end

    assert length(server_ids_for(agent.name)) == 6
  end

  test "Person grant replacement invalidates only matching opaque workflow runtimes" do
    test_pid = self()

    {child, endpoint} =
      OpenAIStub.server(
        fn conn, _body ->
          send(
            test_pid,
            {:workflow_mutation_authorization, Plug.Conn.get_req_header(conn, "authorization")}
          )

          {200, MultiAgentOpenAIStub.text_sse("STEP_OK", "gpt-4.1-mini")}
        end,
        test_pid
      )

    start_supervised!(child)
    {unused_x, agent} = create_x_and_y(endpoint)
    alice = Repo.insert!(Person.changeset(%Person{}, %{full_name: "Workflow Mutation Alice"}))
    bob = Repo.insert!(Person.changeset(%Person{}, %{full_name: "Workflow Mutation Bob"}))
    ai_credential = ZaqSystem.get_ai_provider_credential(agent.credential_id)
    connect_credential = Connect.get_credential!(ai_credential.connect_credential_id)

    assert {:ok, connect_credential} =
             Connect.update_credential(connect_credential, %{
               personal_credential_policy: :optional
             })

    assert {:ok, _grant} =
             Connect.replace_credential_grant(
               connect_credential,
               {:person, alice.id},
               %{api_key: "workflow-alice-original"}
             )

    assert {:ok, _grant} =
             Connect.replace_credential_grant(
               connect_credential,
               {:person, bob.id},
               %{api_key: "workflow-bob-key"}
             )

    on_exit(fn ->
      ServerManager.stop_server(unused_x)
      ServerManager.stop_server(agent)
    end)

    {:ok, workflow} =
      Workflows.create_workflow(%{
        name: "Credential mutation #{System.unique_integer([:positive])}",
        status: "active",
        nodes: [
          %{
            name: "run_agent",
            type: "action",
            module: "Zaq.Agent.Tools.Workflow.RunAgent",
            params: %{"agent_id" => agent.id, "input" => "hello"},
            index: 0
          }
        ],
        edges: []
      })

    assert {:ok, alice_run} =
             Workflows.create_and_start_run(
               workflow,
               source_event(%{person: %{id: alice.id}})
             )

    assert alice_run.status == "completed"
    assert_receive {:workflow_mutation_authorization, ["Bearer workflow-alice-original"]}
    alice_server_id = "#{agent.name}:workflow:run:#{alice_run.id}:step:0"
    alice_pid = server_pid(alice_server_id)

    assert {:ok, bob_run} =
             Workflows.create_and_start_run(
               workflow,
               source_event(%{person: %{id: bob.id}})
             )

    assert bob_run.status == "completed"
    assert_receive {:workflow_mutation_authorization, ["Bearer workflow-bob-key"]}
    bob_server_id = "#{agent.name}:workflow:run:#{bob_run.id}:step:0"
    bob_pid = server_pid(bob_server_id)
    alice_ref = Process.monitor(alice_pid)

    {{:ok, _grant}, replacement_job} =
      capture_credential_notification(connect_credential.id, fn ->
        Connect.replace_credential_grant(
          connect_credential,
          {:person, alice.id},
          %{api_key: "workflow-alice-replaced"}
        )
      end)

    deliver_credential_notification(replacement_job)
    assert_receive {:DOWN, ^alice_ref, :process, ^alice_pid, _reason}, 5_000
    assert Process.alive?(bob_pid)

    assert {:ok, replacement_run} =
             Workflows.create_and_start_run(
               workflow,
               source_event(%{person: %{id: alice.id}})
             )

    assert replacement_run.status == "completed"
    assert_receive {:workflow_mutation_authorization, ["Bearer workflow-alice-replaced"]}
    assert Process.alive?(bob_pid)

    replacement_server_id = "#{agent.name}:workflow:run:#{replacement_run.id}:step:0"
    refute server_pid(replacement_server_id) == alice_pid
    assert_server_actor(replacement_server_id, %{person: %{id: alice.id}})
  end

  test "RunAgent cannot start a server when its originating actor is missing or malformed" do
    {agent, _nested} = setup_nested(self())

    for actor <- [nil, %{}, %{"person" => %{"id" => 2}, person: %{id: 1}}] do
      assert {:error, _} =
               RunAgent.run(
                 %{agent_id: agent.id, input: "hello"},
                 %{actor: actor, node_router: Zaq.NodeRouter}
               )

      assert server_ids_for(agent.name) == []
    end

    refute_received {:llm_request, _}
  end

  # Captures the %Incoming{} and %Event{} a `run_agent` dispatch carries (the
  # `:run_pipeline` event), and returns a canned %Outgoing{} so the caller completes
  # without a live target agent. The event exposes the seeded `Jido.AI.Context` on
  # `opts[:pipeline_opts][:context]`. Every other event (typing, status, the parent
  # agent's own hops) is delegated to the real router so the surrounding flow behaves
  # normally. The target pid comes from app env so it works regardless of which
  # process dispatches.
  defmodule CaptureIncomingRouter do
    @moduledoc false
    alias Zaq.Engine.Messages.{Incoming, Outgoing}

    def dispatch(%Zaq.Event{request: %Incoming{} = incoming, opts: opts} = event) do
      if Keyword.get(opts, :action) == :run_pipeline do
        pid = Application.get_env(:zaq, :run_agent_capture_pid)
        if is_pid(pid), do: send(pid, {:captured_incoming, incoming, event})

        %{
          event
          | response: %Outgoing{body: "captured", channel_id: incoming.channel_id, provider: nil}
        }
      else
        Zaq.NodeRouter.dispatch(event)
      end
    end

    def dispatch(%Zaq.Event{} = event), do: Zaq.NodeRouter.dispatch(event)
  end

  defp capture_workflow_agent_dispatch do
    Application.put_env(:zaq, :workflow_step_node_router, CaptureIncomingRouter)
    Application.put_env(:zaq, :run_agent_capture_pid, self())

    on_exit(fn ->
      Application.delete_env(:zaq, :workflow_step_node_router)
      Application.delete_env(:zaq, :run_agent_capture_pid)
    end)
  end

  # Intercept the agent dispatch to observe the seeded context after the
  # workflow's JSONB round-trip and StepRunner validation.
  test "T1 carrier: run_agent node delivers a normalised seeded context on the dispatched event" do
    capture_workflow_agent_dispatch()

    {:ok, workflow} =
      Workflows.create_workflow(%{
        name: "Ctx Carrier WF #{System.unique_integer()}",
        status: "active",
        nodes: [
          %{
            name: "run_agent",
            type: "action",
            module: "Zaq.Agent.Tools.Workflow.RunAgent",
            params: %{
              "agent_id" => 4242,
              "input" => "hello {{who}}",
              "who" => "world",
              # String-keyed, all three roles + optional fields — the JSONB shape.
              "context" => [
                %{"role" => "user", "content" => "earlier question about {{who}}"},
                %{"role" => "assistant", "content" => "earlier answer"},
                %{
                  "role" => "tool",
                  "content" => "42",
                  "tool_call_id" => "c1",
                  "name" => "calc"
                },
                %{"role" => "system", "content" => "should be dropped"}
              ]
            },
            index: 0
          }
        ],
        edges: []
      })

    assert {:ok, run} = Workflows.create_and_start_run(workflow, source_event(), %{})

    assert run.status == "completed"

    assert_received {:captured_incoming, %Incoming{} = incoming, event}

    # Unknown-role entry dropped; the three valid turns are normalised in order,
    # with {{variable}} substitution applied to content.
    assert [
             %{role: :user, content: "earlier question about world"},
             %{role: :assistant, content: "earlier answer"},
             %{role: :tool, content: "42", tool_call_id: "c1", name: "calc"}
           ] = AIContext.to_messages(event.opts[:pipeline_opts][:context])

    # The run's own user message is still substituted independently of the turns.
    assert incoming.content == "hello world"
  end

  test "a workflow node forwards ordered lazy Records after the JSONB round-trip" do
    capture_workflow_agent_dispatch()
    attachments = lazy_records()
    actor = %{kind: :system, subject: "attachment-workflow"}

    {:ok, workflow} =
      Workflows.create_workflow(%{
        name: "Attachment Carrier WF #{System.unique_integer()}",
        status: "active",
        nodes: [
          %{
            name: "run_agent",
            type: "action",
            module: "Zaq.Agent.Tools.Workflow.RunAgent",
            params: %{"agent_id" => 4242, "input" => "review files", "attachments" => attachments},
            index: 0
          }
        ],
        edges: []
      })

    assert {:ok, run} = Workflows.create_and_start_run(workflow, source_event(actor), %{})
    assert run.status == "completed"
    assert_received {:captured_incoming, %Incoming{} = incoming, event}
    assert incoming.attachments == attachments
    assert incoming.content == "review files"
    assert incoming.metadata.run_id == run.id
    assert ExecutionActor.identity(event.actor) == ExecutionActor.identity(actor)
    assert event.opts[:pipeline_opts][:skip_permissions] == false
  end

  test "a resumed qualified mapping forwards the Record without making its fields template variables" do
    capture_workflow_agent_dispatch()
    [record | _] = lazy_records()
    record = %{record | content: "body kept with the attachment"}
    prompt = "Read {{title}}: {{content}}{{materialization_handle}}"

    {:ok, workflow} =
      Workflows.create_workflow(%{
        name: "Resume with an attachment",
        status: "active",
        nodes: [
          %{name: "get_document", type: "action", module: inspect(GetDocument), index: 0},
          %{
            name: "read",
            type: "action",
            module: inspect(RunAgent),
            index: 1,
            params: %{
              "agent_id" => 4242,
              "input" => prompt,
              "context" => [%{"role" => "user", "content" => prompt}]
            }
          }
        ],
        edges: [
          %{
            "from" => "get_document",
            "to" => "read",
            "mapping" => %{
              "attachments" => "get_document.record"
            }
          }
        ]
      })

    {:ok, run} = Workflows.create_run(workflow, source_event())

    {:ok, step} =
      Workflows.create_step_run(run, %{
        step_name: "get_document",
        step_index: 0,
        status: "running"
      })

    results = %{record: record, row: %{id: "row", kind: "report", title: "the report"}}

    assert {:ok, _} =
             Workflows.complete_step_run(
               step,
               Map.put(results, :__cascade__, %{get_document: results})
             )

    assert {:ok, %{status: "completed"}} = Workflows.start_run(Workflows.get_run!(run.id))
    assert_received {:captured_incoming, %Incoming{} = incoming, event}
    assert [attachment] = incoming.attachments

    assert Jason.encode!(attachment) |> Jason.decode!() ==
             Jason.encode!(record) |> Jason.decode!()

    assert incoming.content == "Read the report: "

    assert [%{content: "Read the report: "}] =
             AIContext.to_messages(event.opts[:pipeline_opts][:context])
  end

  test "T1: workflow → agent(X) → tool call run_agent(Y)" do
    {agent_x, agent_y} = setup_nested(self())
    person = Repo.insert!(Person.changeset(%Person{}, %{full_name: "Workflow Actor"}))
    ai_credential = ZaqSystem.get_ai_provider_credential(agent_x.credential_id)
    connect_credential = Connect.get_credential!(ai_credential.connect_credential_id)

    assert {:ok, connect_credential} =
             Connect.update_credential(connect_credential, %{
               personal_credential_policy: :optional
             })

    assert {:ok, _} =
             Connect.replace_credential_grant(
               connect_credential,
               {:person, person.id},
               %{api_key: "nested-workflow-person-key"}
             )

    {:ok, workflow_b} =
      Workflows.create_workflow(%{
        name: "Nested WF #{System.unique_integer()}",
        status: "active",
        nodes: [
          %{
            name: "run_agent",
            type: "action",
            module: "Zaq.Agent.Tools.Workflow.RunAgent",
            params: %{"agent_id" => agent_x.id, "input" => "hello"},
            index: 0
          }
        ],
        edges: []
      })

    actor = %{person: %{id: person.id}}

    assert {:ok, run} =
             Workflows.create_and_start_run(workflow_b, source_event(actor), %{},
               config: AgentConfig
             )

    assert run.status == "completed"

    [step] = Workflows.list_step_runs(run.id)
    assert step.status == "completed"
    assert inspect(step.results) =~ "X_FINAL_OK"

    bodies = drain_llm_bodies([])
    assert Enum.any?(bodies, &(&1 =~ "MARKER_AGENT_Y")), "agent Y must run via the run_agent tool"
    assert Enum.any?(bodies, &(&1 =~ "ANSWER_FROM_Y")), "Y's answer must feed back to X"

    assert drain_authorizations(:nested_llm_authorization) ==
             List.duplicate(["Bearer nested-workflow-person-key"], 3)

    # Parent X and nested Y are spawned as DISTINCT Jido servers — if their
    # server ids (`<name>:<scope>`) collided, one run would reject the other as
    # `:busy`. X is the workflow node, scoped per run and step (`run_agent` is
    # the index-0 node); Y is a different agent name reached via the tool call.
    assert [x_server] = server_ids_for(agent_x.name)
    assert [y_server] = server_ids_for(agent_y.name)
    assert x_server == "#{agent_x.name}:workflow:run:#{run.id}:step:0"
    assert x_server != y_server
    assert_server_actor(x_server, actor)
    assert_server_actor(y_server, actor)

    for {opts, timeout} <- [{[config: SlowDrainConfig], {:ok, 200}}, {[], :error}] do
      existing_children = server_ids_for(agent_y.name)

      assert {:ok, %{status: "completed", id: other_run_id}} =
               Workflows.create_and_start_run(workflow_b, source_event(actor), %{}, opts)

      other_parent = "#{agent_x.name}:workflow:run:#{other_run_id}:step:0"
      assert [other_child] = server_ids_for(agent_y.name) -- existing_children
      assert_server_actor(other_parent, actor)
      assert_server_actor(other_child, actor)

      timeouts = :sys.get_state(ServerManager).drain_timeouts
      assert Map.fetch(timeouts, other_parent) == timeout
      assert Map.fetch(timeouts, other_child) == timeout
    end

    timeouts = :sys.get_state(ServerManager).drain_timeouts
    assert timeouts[x_server] == 20
    assert timeouts[y_server] == 20
  end

  test "T2: channel message → agent(X) → tool call run_agent(Y)" do
    {agent_x, agent_y} = setup_nested(self())
    person = Repo.insert!(Person.changeset(%Person{}, %{full_name: "Channel Actor"}))

    # A channel-origin incoming (provider + person). The channel bridge ultimately
    # routes to Executor.run via :run_pipeline; we drive that directly so the
    # %Outgoing{} is returned instead of delivered through a channel return-hop.
    incoming = %Incoming{
      content: "consult Y for me",
      channel_id: "chan-1",
      provider: :web,
      person: %{id: person.id}
    }

    outgoing =
      Executor.run(incoming, agent_id: to_string(agent_x.id), config: SlowDrainConfig)

    assert outgoing.metadata.error == false
    assert outgoing.body =~ "X_FINAL_OK"

    bodies = drain_llm_bodies([])
    assert Enum.any?(bodies, &(&1 =~ "MARKER_AGENT_Y")), "agent Y must run via the run_agent tool"
    assert Enum.any?(bodies, &(&1 =~ "ANSWER_FROM_Y")), "Y's answer must feed back to X"

    # X (channel-scoped to the person) and Y (reached via the tool call) are
    # distinct spawned servers — different names, so they cannot collide.
    assert [x_server] = server_ids_for(agent_x.name)
    assert [y_server] = server_ids_for(agent_y.name)
    assert x_server == "#{agent_x.name}:scope:bo:person:#{person.id}"
    assert x_server != y_server
    assert_server_actor(x_server, %{provider: :web, person: %{id: person.id}})
    assert_server_actor(y_server, %{provider: :web, person: %{id: person.id}})

    for {opts, timeout} <- [{[config: AgentConfig], {:ok, 20}}, {[], :error}] do
      other_person =
        Repo.insert!(Person.changeset(%Person{}, %{full_name: "Other Channel Actor"}))

      existing_children = server_ids_for(agent_y.name)

      assert %{metadata: %{error: false}, body: body} =
               Executor.run(
                 %{incoming | person: %{id: other_person.id}},
                 Keyword.put(opts, :agent_id, to_string(agent_x.id))
               )

      assert body =~ "X_FINAL_OK"
      other_parent = "#{agent_x.name}:scope:bo:person:#{other_person.id}"
      assert [other_child] = server_ids_for(agent_y.name) -- existing_children
      assert is_pid(server_pid(other_parent))

      timeouts = :sys.get_state(ServerManager).drain_timeouts
      assert Map.fetch(timeouts, other_parent) == timeout
      assert Map.fetch(timeouts, other_child) == timeout
    end

    timeouts = :sys.get_state(ServerManager).drain_timeouts
    assert timeouts[x_server] == 200
    assert timeouts[y_server] == 200
  end

  for outcome <- [:success, :error, :cancel] do
    @tag :tmp_dir
    test "nested browser ownership is independent on child #{outcome}", %{tmp_dir: tmp_dir} do
      outcome = unquote(outcome)
      binary = nested_browser_binary(tmp_dir)
      previous_binary = System.get_env("AGENT_BROWSER_BIN")
      System.put_env("AGENT_BROWSER_BIN", binary)

      on_exit(fn ->
        if previous_binary do
          System.put_env("AGENT_BROWSER_BIN", previous_binary)
        else
          System.delete_env("AGENT_BROWSER_BIN")
        end
      end)

      assert {:ok, _} = ZaqSystem.save_web_browsing_config(%{})
      test_pid = self()
      y_id = :atomics.new(1, [])
      session = "nested-#{Ecto.UUID.generate()}"

      {child, endpoint} =
        OpenAIStub.server(
          fn _conn, body ->
            nested_browser_response(body, y_id, session, outcome, test_pid, tmp_dir)
          end,
          test_pid
        )

      start_supervised!(child)
      {parent, child} = create_x_and_y(endpoint)

      {:ok, parent} =
        Agent.update_agent(parent, %{enabled_tool_keys: ["web.browsing", "workflow.run_agent"]})

      {:ok, child} = Agent.update_agent(child, %{enabled_tool_keys: ["web.browsing"]})
      :atomics.put(y_id, 1, child.id)

      on_exit(fn ->
        _ = ServerManager.stop_server(parent)
        _ = ServerManager.stop_server(child)
      end)

      person = Repo.insert!(Person.changeset(%Person{}, %{full_name: "Browser Actor"}))

      incoming = %Incoming{
        content: "consult Y",
        channel_id: session,
        provider: :web,
        person: %{id: person.id}
      }

      request = Task.async(fn -> Executor.run(incoming, agent_id: to_string(parent.id)) end)
      maybe_cancel_child(outcome, child)
      outgoing = Task.await(request, 15_000)
      assert outgoing.body == "PARENT_STILL_OPEN"
      assert outgoing.metadata.error == false
      child_succeeded? = unquote(outcome == :success)
      assert_received {:child_browser_result, %{"ok" => ^child_succeeded?}}
      assert_received {:child_browser_closed, true}
      assert_received {:parent_browser_result, %{"ok" => true}}

      for payload <- [inspect(outgoing.metadata) | drain_llm_bodies([])],
          internal_key <- ["resource_holder", "resource_owners", "settle_resource_use"] do
        refute payload =~ internal_key
      end

      assert await_browser_close(Path.join(tmp_dir, "#{session}-parent.closed"))
    end
  end

  defp nested_browser_binary(tmp_dir) do
    binary = Path.join(tmp_dir, "agent-browser")

    File.write!(binary, """
    #!/bin/sh
    for session in "$@"; do :; done
    pid_file="$AGENT_BROWSER_SOCKET_DIR/$session.pid"
    case "$1" in
      open) touch "$pid_file"; echo "opened" ;;
      snapshot) test -f "$pid_file" && echo "still open" ;;
      close) rm -f "$pid_file"; touch "#{tmp_dir}/$session.closed" ;;
    esac
    """)

    File.chmod!(binary, 0o700)
    binary
  end

  defp nested_browser_response(body, child_id, session, outcome, test_pid, tmp_dir) do
    send(test_pid, {:llm_request, body})
    model = "gpt-4.1-mini"
    results = MultiAgentOpenAIStub.tool_results(body)

    case {body =~ "MARKER_AGENT_Y", results} do
      {true, []} ->
        browser_call("open", session <> "-child", "child_open", model)

      {true, [_opened]} when outcome == :success ->
        {200, MultiAgentOpenAIStub.text_sse("CHILD_OPENED", model)}

      {true, [_opened]} when outcome == :cancel ->
        send(test_pid, :child_browser_waiting)
        Process.sleep(5_000)
        {200, MultiAgentOpenAIStub.text_sse("CHILD_WAIT_EXPIRED", model)}

      {true, [_opened]} ->
        {400, Jason.encode!(%{error: %{message: "Child completion refused"}})}

      {false, []} ->
        browser_call("open", session <> "-parent", "parent_open", model)

      {false, [%{output: %{"ok" => true}}]} ->
        {200,
         MultiAgentOpenAIStub.tool_call_sse(
           "run_agent",
           %{agent_id: :atomics.get(child_id, 1), input: "child task"},
           model: model,
           call_id: "run_child",
           fc_id: "fc_run_child"
         )}

      {false, [_opened, %{output: child_result}]} ->
        send(test_pid, {:child_browser_result, child_result})

        send(
          test_pid,
          {:child_browser_closed,
           await_browser_close(Path.join(tmp_dir, "#{session}-child.closed"))}
        )

        browser_call("snapshot", session <> "-parent", "parent_snapshot", model)

      {false, [_opened, _child_result, %{output: output}]} ->
        send(test_pid, {:parent_browser_result, output})
        {200, MultiAgentOpenAIStub.text_sse("PARENT_STILL_OPEN", model)}
    end
  end

  defp browser_call(command, session, call_id, model) do
    {200,
     MultiAgentOpenAIStub.tool_call_sse("web_browsing", %{command: command, session: session},
       model: model,
       call_id: call_id,
       fc_id: "fc_#{call_id}"
     )}
  end

  defp maybe_cancel_child(:cancel, child) do
    assert_receive :child_browser_waiting, 5_000
    [server_id] = server_ids_for(child.name)
    runtime = server_pid(server_id)

    assert {:ok, %{raw_state: %{__strategy__: %{active_request_id: id}}}} =
             Jido.AgentServer.status(runtime)

    assert is_binary(id)
    assert :ok = Factory.cancel(runtime, request_id: id)
  end

  defp maybe_cancel_child(_outcome, _child), do: :ok

  defp await_browser_close(path, attempts \\ 100) do
    if attempts > 0 and not File.exists?(path) do
      Process.sleep(25)
      await_browser_close(path, attempts - 1)
    else
      File.exists?(path)
    end
  end

  test "a nested agent tool call forwards lazy attachments from model-facing aliases" do
    {agent_x, agent_y} =
      setup_nested(self(), fn body -> %{attachments: prompt_attachments(body)} end)

    person = Repo.insert!(Person.changeset(%Person{}, %{full_name: "Attachment Actor"}))
    attachments = lazy_records()

    incoming = %Incoming{
      content: "consult Y about these files",
      channel_id: "attachment-tool-call",
      provider: :web,
      person: %{id: person.id},
      attachments: attachments
    }

    outgoing = Executor.run(incoming, agent_id: to_string(agent_x.id))
    assert outgoing.metadata.error == false
    assert outgoing.body =~ "X_FINAL_OK"

    requests = drain_llm_bodies([])
    assert [child_request] = Enum.filter(requests, &String.contains?(&1, "MARKER_AGENT_Y"))

    assert [
             %{"id" => "second.pdf", "materialization_handle" => "mat_" <> _},
             %{"id" => "first.pdf", "materialization_handle" => "mat_" <> _}
           ] = prompt_attachments(child_request)

    assert MultiAgentOpenAIStub.latest_user_message(child_request) =~ "ask Y"

    assert [%{"name" => "run_agent", "arguments" => %{"attachments" => traced_attachments}}] =
             outgoing.metadata.tool_calls

    assert [
             %{
               "id" => "second.pdf",
               "materialization_handle" => "[REDACTED]",
               "provenance_ref" => "[REDACTED]"
             },
             %{
               "id" => "first.pdf",
               "materialization_handle" => "[REDACTED]",
               "provenance_ref" => "[REDACTED]"
             }
           ] = traced_attachments

    trace = Jason.encode!(outgoing.metadata.trace)

    for attachment <- attachments do
      refute trace =~ attachment.materialization_handle
      refute trace =~ attachment.provenance_ref
    end

    for attachment <- attachments, request <- requests do
      refute request =~ attachment.materialization_handle
      refute request =~ attachment.provenance_ref
    end

    assert [child_server] = server_ids_for(agent_y.name)
    assert_server_actor(child_server, %{provider: :web, person: %{id: person.id}})
  end

  # Carrier through the agent-tool-call seam (Issue 1): when Agent X's LLM calls
  # `run_agent(Y)` WITH a `context` argument, those turns must be normalised into the
  # `Jido.AI.Context` carried on the event dispatched to Y. We intercept the run_agent
  # dispatch (Y never runs) and assert the seeded context; consuming the turns is
  # Issue 2.
  test "T2 carrier: agent(X)'s run_agent tool call carries a seeded context toward agent(Y)" do
    y_id_ref = :atomics.new(1, [])

    {child_spec, endpoint} =
      OpenAIStub.server(context_tool_call_handler(self(), y_id_ref), self())

    start_supervised!(child_spec)

    {agent_x, agent_y} = create_x_and_y(endpoint)
    person = Repo.insert!(Person.changeset(%Person{}, %{full_name: "Carrier Actor"}))
    :atomics.put(y_id_ref, 1, agent_y.id)

    on_exit(fn ->
      _ = ServerManager.stop_server(agent_x)
      _ = ServerManager.stop_server(agent_y)
    end)

    Application.put_env(:zaq, :run_agent_capture_pid, self())
    on_exit(fn -> Application.delete_env(:zaq, :run_agent_capture_pid) end)

    incoming = %Incoming{
      content: "consult Y for me",
      channel_id: "chan-1",
      provider: :web,
      person: %{id: person.id}
    }

    # Route X's run through the capture router so the nested run_agent(Y) dispatch is
    # intercepted; every other hop (typing/status) is delegated to the real router.
    outgoing =
      Executor.run(incoming, agent_id: to_string(agent_x.id), node_router: CaptureIncomingRouter)

    assert outgoing.metadata.error == false
    assert outgoing.body =~ "X_FINAL_OK"

    assert_received {:captured_incoming, %Incoming{} = _y_incoming, event}

    assert [
             %{role: :user, content: "earlier user turn"},
             %{
               role: :tool,
               content: "earlier tool output",
               tool_call_id: "t1",
               name: "lookup"
             }
           ] = AIContext.to_messages(event.opts[:pipeline_opts][:context])
  end
end
