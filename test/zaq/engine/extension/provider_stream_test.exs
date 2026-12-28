defmodule Zaq.Engine.Extension.ProviderStreamTest do
  use Zaq.DataCase, async: false

  import Zaq.ActionScheduleFixtures
  import Zaq.SystemConfigFixtures, only: [ai_credential_fixture: 1]

  alias Jido.AI.Reasoning.ReAct
  alias Jido.AI.Turn
  alias Jido.Tools.Basic.Increment
  alias Zaq.Agent.{Factory, ServerManager}
  alias Zaq.Agent.Tools.{ActionContract, Registry}
  alias Zaq.Contracts.ExternalAction
  alias Zaq.Engine.ActionSchedules
  alias Zaq.Engine.ActionSchedules.Worker
  alias Zaq.Engine.Extension
  alias Zaq.Engine.Extension.{ActionProtocol, ProviderCatalog}
  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.StepRunner
  alias Zaq.Event

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    ActionDescription,
    ActionMetadata,
    ActionReceipt,
    ActionReply,
    ActionRequest,
    ExecuteAction,
    ExternalActionContext,
    GatewayActionCatalog,
    GatewayEnvelope,
    GatewayHello,
    HealthRequest,
    ListActions,
    Relayed
  }

  alias Zaq.ExtensionGateway
  alias Zaq.TestSupport.{MultiAgentOpenAIStub, OpenAIStub}

  @moduletag capture_log: true
  @epoch "00000000-0000-4000-8000-000000000001"

  defmodule Config do
    def get(:zaq, :extension_action_trust_epoch, _default, opts), do: opts[:trust_epoch]
    def get(app, key, default, _opts), do: Application.get_env(app, key, default)
  end

  setup do
    directory = Path.join(System.tmp_dir!(), "zp-#{System.unique_integer([:positive])}")
    settings = ExtensionGateway.certificates!(directory)

    action_limits = %{ActionProtocol.offer(262_144) | max_unreceipted_bytes: 4_194_304}

    hello = %GatewayHello{
      selected_version: 1,
      capabilities: ~w(health.v1 actions.v1 actions.providers.v1),
      max_envelope_bytes: 262_144,
      action_limits: action_limits
    }

    gateway = ExtensionGateway.start!(directory, hello: {:hello, hello})

    on_exit(fn ->
      ExtensionGateway.stop(gateway)
      File.rm_rf!(directory)
    end)

    runtime =
      start_supervised!(
        {Extension,
         name: nil,
         settings: settings,
         config: Config,
         trust_epoch: @epoch,
         poll_interval_ms: 60_000}
      )

    set_runtime(runtime)
    assert_receive {:gateway_connected, ^gateway, handler}, 3_000
    assert_receive {:gateway_request, ^gateway, ^handler, %HealthRequest{}}, 3_000

    %{gateway: gateway, runtime: runtime, handler: handler}
  end

  test "renders concurrent inbound Actions while an outbound call awaits its receipt", ctx do
    %{gateway: gateway, runtime: runtime} = ctx
    advertise(gateway, 7, [declaration()])
    target = target(runtime)

    assert {:error, :unavailable} =
             Extension.provider_execute(
               %{target | version: "wrong"},
               %{},
               %ExternalActionContext{},
               server: runtime
             )

    task =
      Task.async(fn ->
        Extension.provider_execute(target, %{}, %ExternalActionContext{}, server: runtime)
      end)

    assert_receive {:gateway_provider_frame, ^gateway,
                    %{
                      request_id: id,
                      payload:
                        {:provider_action_request,
                         %ActionRequest{
                           provider_catalog_revision: 7,
                           operation:
                             {:execute,
                              %ExecuteAction{
                                mode: :SYNC,
                                arguments_json: "{}",
                                context: %ExternalActionContext{}
                              }}
                         }}
                    }},
                   2_000

    # The same UUID may independently identify a call in the other direction.
    push(
      gateway,
      id,
      {:action_request,
       %ActionRequest{timeout_ms: 1_000, operation: {:list, %ListActions{page_size: 1}}}}
    )

    assert_receive {:gateway_action_reply, ^gateway, ^id,
                    %ActionReply{sequence: 1, outcome: {:listed, _}}},
                   2_000

    push(gateway, id, {:action_receipt, %ActionReceipt{sequence: 1}})
    advertise(gateway, 8, [])

    push(
      gateway,
      id,
      {:provider_action_reply,
       %ActionReply{sequence: 1, outcome: {:result_json, ~s({"ok":false})}}}
    )

    assert {:ok, %{"ok" => false}} = Task.await(task)

    assert_receive {:gateway_provider_frame, ^gateway,
                    %{
                      request_id: ^id,
                      payload: {:provider_action_receipt, %ActionReceipt{sequence: 1}}
                    }},
                   2_000

    assert {:ok, @epoch, %{}} = Extension.provider_catalog(server: runtime)
  end

  test "an invalid catalog withdraws the directory without partially registering entries", ctx do
    %{gateway: gateway, runtime: runtime} = ctx
    advertise(gateway, 1, [declaration()])
    _ = target(runtime)
    advertise(gateway, 2, [declaration(), declaration()])

    assert :ok =
             await(fn ->
               if Extension.provider_catalog(server: runtime) == {:error, :unavailable}, do: :ok
             end)
  end

  test "an ASYNC call receipts the relay and terminal independently", %{
    runtime: runtime,
    gateway: gateway
  } do
    advertise(gateway, 1, [declaration()])
    target = target(runtime)

    task =
      Task.async(fn ->
        Extension.provider_execute(target, %{}, %ExternalActionContext{},
          server: runtime,
          mode: :ASYNC
        )
      end)

    assert_receive {:gateway_provider_frame, ^gateway,
                    %{
                      request_id: id,
                      payload:
                        {:provider_action_request,
                         %ActionRequest{operation: {:execute, %ExecuteAction{mode: :ASYNC}}}}
                    }},
                   2_000

    push(
      gateway,
      id,
      {:provider_action_reply, %ActionReply{sequence: 1, outcome: {:relayed, %Relayed{}}}}
    )

    assert_receive {:gateway_provider_frame, ^gateway,
                    %{
                      request_id: ^id,
                      payload: {:provider_action_receipt, %ActionReceipt{sequence: 1}}
                    }},
                   2_000

    refute Task.yield(task, 0)

    push(
      gateway,
      id,
      {:provider_action_reply,
       %ActionReply{sequence: 2, outcome: {:result_json, ~s({"ok":true})}}}
    )

    assert {:ok, %{"ok" => true}} = Task.await(task)

    assert_receive {:gateway_provider_frame, ^gateway,
                    %{
                      request_id: ^id,
                      payload: {:provider_action_receipt, %ActionReceipt{sequence: 2}}
                    }},
                   2_000
  end

  test "Gateway can schedule its declared Action and the Oban worker returns through Connect",
       ctx do
    %{runtime: runtime, gateway: gateway} = ctx
    advertise(gateway, 1, [declaration()])
    _ = target(runtime)
    id = Ecto.UUID.generate()

    json =
      Jason.encode!(%{
        schedule_id: "inventory",
        action_key: "gateway.test.read",
        params: %{},
        scheduled_at: DateTime.utc_now() |> DateTime.add(3_600) |> DateTime.to_iso8601()
      })

    request = %ActionRequest{
      timeout_ms: 5_000,
      operation:
        {:execute,
         %ExecuteAction{key: "workflow.schedule_action", arguments_json: json, mode: :SYNC}}
    }

    push(gateway, id, {:action_request, request})

    assert_receive {:gateway_action_reply, ^gateway, ^id,
                    %ActionReply{sequence: 1, outcome: {:result_json, json}}},
                   3_000

    job = Repo.get!(Oban.Job, Jason.decode!(json)["job_id"])
    assert job.meta["provider_owner"] == @epoch
    assert job.max_attempts == 1
    assert "enc:" <> _ = job.args["encrypted_params"]
    refute Map.has_key?(job.args, "params")
    push(gateway, id, {:action_receipt, %ActionReceipt{sequence: 1}})

    task = Task.async(fn -> Worker.perform(job) end)

    assert_receive {:gateway_provider_frame, ^gateway,
                    %{
                      request_id: callback_id,
                      payload:
                        {:provider_action_request,
                         %ActionRequest{
                           operation:
                             {:execute,
                              %ExecuteAction{
                                key: "gateway.test.read",
                                context: %ExternalActionContext{
                                  actor_type: :ACTOR_TYPE_SYSTEM,
                                  schedule_id: "inventory",
                                  execution_source: :EXECUTION_SOURCE_SCHEDULE
                                }
                              }}
                         }}
                    }},
                   3_000

    push(
      gateway,
      callback_id,
      {:provider_action_reply,
       %ActionReply{sequence: 1, outcome: {:result_json, ~s({"ok":true})}}}
    )

    assert {:ok, %{"ok" => true}} = Task.await(task)
  end

  test "a configured agent executes the granted catalog entry and revocation prevents dispatch",
       ctx do
    %{runtime: runtime, gateway: gateway} = ctx
    advertise(gateway, 1, [declaration()])
    target = target(runtime)
    reference = ExternalAction.reference(@epoch, target.key, target.version, target.contract)
    agent = scheduling_agent_fixture([reference])
    actor = scheduling_actor(agent)
    assert [entry] = Registry.resolve_entries(agent.enabled_tool_keys)

    model = "gpt-4.1-mini"

    {_server, endpoint} =
      OpenAIStub.start!(
        fn _conn, body ->
          case MultiAgentOpenAIStub.tool_results(body) do
            [] ->
              {200,
               MultiAgentOpenAIStub.tool_calls_sse(
                 [{entry.name, %{}, "call_external", "fc_external"}],
                 model
               )}

            _ ->
              {200, MultiAgentOpenAIStub.text_sse("Done.", model)}
          end
        end,
        self()
      )

    context = %{actor: actor}

    task =
      Task.async(fn ->
        "Check status"
        |> ReAct.stream(
          %{
            model: "openai:#{model}",
            llm_opts: [api_key: "test-key", base_url: endpoint],
            tools: [entry],
            tool_max_retries: 0
          },
          context: context
        )
        |> Enum.to_list()
      end)

    assert_receive {:gateway_provider_frame, ^gateway,
                    %{
                      request_id: id,
                      payload:
                        {:provider_action_request,
                         %ActionRequest{
                           operation:
                             {:execute,
                              %ExecuteAction{
                                key: "gateway.test.read",
                                context: %ExternalActionContext{
                                  execution_source: :EXECUTION_SOURCE_AGENT,
                                  tool_call_id: "call_external"
                                }
                              }}
                         }}
                    }},
                   3_000

    push(
      gateway,
      id,
      {:provider_action_reply,
       %ActionReply{sequence: 1, outcome: {:result_json, ~s({"ok":true})}}}
    )

    assert [%{data: %{result: {:ok, %{"ok" => true}, _}}}] =
             Enum.filter(Task.await(task), &(&1.kind == :tool_completed))

    assert {:ok, job} =
             ActionSchedules.schedule_action(
               %{
                 schedule_id: "agent-inventory",
                 action_key: entry.name,
                 params: %{},
                 scheduled_at: DateTime.add(DateTime.utc_now(), 3_600)
               },
               actor
             )

    assert Repo.get!(Oban.Job, job.id).args["action_key"] == reference
    assert job.max_attempts == 1

    Repo.update!(Ecto.Changeset.change(agent, enabled_tool_keys: []))

    assert {:error, %{retryable?: false}, _} =
             Turn.execute(entry.name, %{}, context, tools: [entry])

    refute_receive {:gateway_provider_frame, ^gateway, %{payload: {:provider_action_request, _}}}
  end

  test "Factory resolves distinct entries using the same Action and keeps native tools on withdrawal",
       %{gateway: gateway, runtime: runtime} do
    read = declaration()

    write = %{
      read
      | metadata: %{read.metadata | key: "gateway.test.write", name: "Write"},
        input_schema_json:
          declare_schema(%{
            "enabled" => %{"type" => "boolean"},
            "count" => %{"type" => "integer"}
          })
    }

    advertise(gateway, 1, [read, write])
    target(runtime)
    assert {:ok, read_key, read_entry} = Registry.resolve_action("gateway.test.read")
    assert {:ok, write_key, write_entry} = Registry.resolve_action("gateway.test.write")
    assert read_entry.module == write_entry.module
    refute read_key == write_key

    assert {:ok, %{"enabled" => false, "count" => 0}} =
             ActionContract.validate(write_entry, %{enabled: false, count: 0})

    assert {:error, :invalid_argument} =
             ActionContract.validate(write_entry, %{enabled: false, count: 0.0})

    model = "gpt-4.1-mini"
    native_name = Increment.name()

    {_server, endpoint} =
      OpenAIStub.start!(
        fn _conn, body ->
          names = body |> Jason.decode!() |> Map.fetch!("tools") |> Enum.map(& &1["name"])
          assert native_name in names

          case {MultiAgentOpenAIStub.tool_results(body),
                [read_entry.name, write_entry.name] -- names} do
            {[], []} ->
              calls = [
                {read_entry.name, %{}, "call_read", "fc_read"},
                {write_entry.name, %{"enabled" => false, "count" => 0}, "call_write", "fc_write"}
              ]

              {200, MultiAgentOpenAIStub.tool_calls_sse(calls, model)}

            _ ->
              {200, MultiAgentOpenAIStub.text_sse("Done.", model)}
          end
        end,
        self()
      )

    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: endpoint, api_key: "test-key"})

    agent =
      scheduling_agent_fixture(["basic.increment", read_key, write_key], %{
        credential_id: credential.id,
        model: model,
        model_max_context_tokens: 32_000
      })

    actor = scheduling_actor(agent)
    server_id = "catalog-#{agent.id}"
    on_exit(fn -> ServerManager.stop_server(agent, server_id) end)
    assert {:ok, server} = ServerManager.ensure_server(agent, server_id, nil, actor: actor)
    assert {:ok, request} = Factory.ask_with_config(server, "Run both actions", agent)

    calls =
      for sequence <- 1..2, into: %{} do
        assert_receive {:gateway_provider_frame, ^gateway,
                        %{
                          request_id: id,
                          payload:
                            {:provider_action_request,
                             %ActionRequest{operation: {:execute, execute}}}
                        }},
                       3_000

        push(
          gateway,
          id,
          {:provider_action_reply,
           %ActionReply{sequence: sequence, outcome: {:result_json, ~s({"ok":true})}}}
        )

        {execute.key, Jason.decode!(execute.arguments_json)}
      end

    assert calls == %{
             "gateway.test.read" => %{},
             "gateway.test.write" => %{"enabled" => false, "count" => 0}
           }

    assert {:ok, "Done."} = Factory.await(request, timeout: 10_000)

    advertise(gateway, 2, [])
    await(fn -> if Registry.resolve_entries([read_key, write_key]) == [], do: :withdrawn end)
    assert {:ok, request} = Factory.ask_with_config(server, "Use your native tools", agent)
    assert {:ok, "Done."} = Factory.await(request, timeout: 10_000)
    refute_receive {:gateway_provider_frame, ^gateway, %{payload: {:provider_action_request, _}}}
  end

  test "a workflow binds its snapshotted target and sends persisted step provenance", ctx do
    %{runtime: runtime, gateway: gateway} = ctx
    advertise(gateway, 1, [declaration()])
    target = target(runtime)
    reference = ExternalAction.reference(@epoch, target.key, target.version, target.contract)
    user = super_admin_fixture(%{must_change_password: false})
    actor = %{kind: :bo_user, subject: Integer.to_string(user.id), user_id: user.id}

    stub(Zaq.NodeRouterMock, :dispatch, fn %Event{} = event -> event end)

    {:ok, workflow} =
      Workflows.create_workflow(%{
        name: "External Action test",
        status: "draft",
        nodes: [
          %{
            "name" => "status",
            "type" => "action",
            "index" => 0,
            "module" => reference,
            "params" => %{}
          }
        ],
        edges: []
      })

    {:ok, run} = Workflows.create_run(workflow, Event.new(%{}, :engine, actor: actor))
    task = Task.async(fn -> Workflows.start_run(run) end)
    run_id = run.id
    workflow_id = workflow.id

    assert_receive {:gateway_provider_frame, ^gateway,
                    %{
                      request_id: id,
                      payload:
                        {:provider_action_request,
                         %ActionRequest{
                           operation:
                             {:execute,
                              %ExecuteAction{
                                arguments_json: "{}",
                                context: %ExternalActionContext{
                                  execution_source: :EXECUTION_SOURCE_WORKFLOW,
                                  workflow_id: ^workflow_id,
                                  workflow_run_id: ^run_id,
                                  workflow_step_id: step_id,
                                  workflow_step_name: "status",
                                  workflow_step_index: 0
                                }
                              }}
                         }}
                    }},
                   3_000

    assert Workflows.get_step_run_by_name(run_id, "status").id == step_id

    push(
      gateway,
      id,
      {:provider_action_reply,
       %ActionReply{sequence: 1, outcome: {:result_json, ~s({"ok":true})}}}
    )

    assert {:ok, %{status: "completed"}} = Task.await(task)

    {:ok, interrupted} = Workflows.create_run(workflow, Event.new(%{}, :engine, actor: actor))
    {:ok, entry} = Workflows.Action.resolve(reference)

    {:ok, _step} =
      Workflows.create_step_run(interrupted, %{
        step_name: "status",
        step_index: 0,
        status: "running"
      })

    assert {:error, :outcome_unknown} =
             StepRunner.run(
               %{
                 wrapped_module: entry.module,
                 run_id: interrupted.id,
                 step_name: "status",
                 step_index: 0
               },
               %{action_entry: entry}
             )

    refute_receive {:gateway_provider_frame, ^gateway, %{payload: {:provider_action_request, _}}}
  end

  defp set_runtime(runtime) do
    old_runtime = Application.get_env(:zaq, :extension_runtime)
    Application.put_env(:zaq, :extension_runtime, runtime)

    on_exit(fn ->
      if old_runtime,
        do: Application.put_env(:zaq, :extension_runtime, old_runtime),
        else: Application.delete_env(:zaq, :extension_runtime)
    end)
  end

  defp target(runtime) do
    await(fn ->
      case Extension.provider_catalog(server: runtime) do
        {:ok, @epoch, %{"gateway.test.read" => entry}} ->
          %{
            key: entry.key,
            owner: @epoch,
            version: entry.version,
            contract: ProviderCatalog.contract(entry)
          }

        _ ->
          nil
      end
    end)
  end

  defp await(fun, attempts \\ 100)
  defp await(_fun, 0), do: flunk("expected provider stream state was not installed")

  defp await(fun, attempts) do
    case fun.() do
      nil ->
        Process.sleep(10)
        await(fun, attempts - 1)

      result ->
        result
    end
  end

  defp declare_schema(properties),
    do:
      Jason.encode!(%{
        type: "object",
        properties: properties,
        required: Map.keys(properties),
        additionalProperties: false
      })

  defp declaration do
    %ActionDescription{
      metadata: %ActionMetadata{
        key: "gateway.test.read",
        version: "1",
        name: "Read",
        description: "Read test status"
      },
      input_schema_json: declare_schema(%{}),
      output_schema_json: declare_schema(%{"ok" => %{type: "boolean"}})
    }
  end

  defp advertise(gateway, revision, actions),
    do:
      push(
        gateway,
        Ecto.UUID.generate(),
        {:gateway_action_catalog, %GatewayActionCatalog{revision: revision, actions: actions}}
      )

  defp push(gateway, request_id, payload),
    do:
      ExtensionGateway.push(gateway, %GatewayEnvelope{
        request_id: request_id,
        protocol_version: 1,
        payload: payload
      })
end
