defmodule Zaq.Engine.Extension.ProviderStreamTest do
  use Zaq.DataCase, async: false

  import Phoenix.ConnTest, only: [build_conn: 0, get: 2, init_test_session: 2]
  import Phoenix.LiveViewTest
  import Zaq.ActionScheduleFixtures
  import Zaq.TestSupport.WorkflowExecutionFixtures, only: [run_step: 2]
  import Zaq.SystemConfigFixtures, only: [ai_credential_fixture: 1]

  alias Jido.Action.Error
  alias Jido.Action.Error.ExecutionFailureError
  alias Jido.AI.Reasoning.ReAct
  alias Jido.AI.Turn
  alias Jido.Tools.Basic.Increment
  alias Zaq.Accounts.{People, PeoplePermissions}
  alias Zaq.ActionCatalog
  alias Zaq.Agent.{Factory, ServerManager}
  alias Zaq.Agent.Skills
  alias Zaq.Agent.Tools.{ActionContract, Registry}
  alias Zaq.Agent.Tools.Workflow.ScheduleAction
  alias Zaq.Contracts.ExternalAction, as: ExternalActionContract
  alias Zaq.Engine.ActionSchedules
  alias Zaq.Engine.ActionSchedules.Worker
  alias Zaq.Engine.Extension
  alias Zaq.Engine.PeopleGateway

  alias Zaq.Engine.Extension.{
    ActionProtocol,
    Credentials,
    ExternalAction,
    ProviderCatalog,
    ProviderExchange,
    ProviderPermissions
  }

  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.ExecutionStore
  alias Zaq.Engine.Workflows.Test.{CaptureValue, ContextCaptureAction, ContextProbe}
  alias Zaq.Engine.Workflows.Test.{Noop, NotifyThenBlock, OkAction, SignalListener}
  alias Zaq.Event
  alias Zaq.NodeRouter
  alias Zaq.Repo

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    ActionDescription,
    ActionFailure,
    ActionMetadata,
    ActionReceipt,
    ActionReply,
    ActionRequest,
    ExecuteAction,
    ExternalActionContext,
    ExternalPermission,
    GatewayActionCatalog,
    GatewayEnvelope,
    GatewayHello,
    HealthRequest,
    ListActions,
    Relayed,
    TlsRotation
  }

  alias Zaq.ExtensionGateway
  alias Zaq.ExtensionGateway.Certificates
  alias Zaq.TestSupport.{MultiAgentOpenAIStub, OpenAIStub}

  @moduletag capture_log: true
  @endpoint ZaqWeb.Endpoint
  @schedule_subject "gateway"

  setup context do
    directory = Path.join(System.tmp_dir!(), "zp-#{System.unique_integer([:positive])}")
    settings = ExtensionGateway.certificates!(directory)

    action_limits = %{ActionProtocol.offer(262_144) | max_unreceipted_bytes: 4_194_304}

    hello = %GatewayHello{
      selected_version: 1,
      capabilities:
        Map.get(
          context,
          :capabilities,
          ~w(health.v1 actions.v1 actions.providers.v1 validation.v1)
        ),
      max_envelope_bytes: 262_144,
      action_limits: action_limits
    }

    gateway =
      ExtensionGateway.start!(directory, hello: {:hello, hello}, notify: {:handover, self()})

    on_exit(fn ->
      ExtensionGateway.stop(gateway)
      File.rm_rf!(directory)
    end)

    runtime =
      start_supervised!({Extension, name: nil, settings: settings, poll_interval_ms: 60_000})

    set_runtime(runtime)
    assert_receive {:gateway_connected, ^gateway, handler}, 3_000
    assert_receive {:gateway_request, ^gateway, ^handler, %HealthRequest{}}, 3_000

    %{gateway: gateway, runtime: runtime, handler: handler, settings: settings, hello: hello}
  end

  test "the authenticated catalog is available without enrollment capability",
       %{gateway: gateway, runtime: runtime} do
    assert {:error, :unavailable} = Extension.provider_catalog(server: runtime)
    advertise(gateway, 7, [declaration()])
    assert %{key: "gateway.test.read"} = target(runtime)
    refute_received {:gateway_enrollment_request, ^gateway, _, _}
  end

  test "authorized catalog discovery distinguishes unavailable, empty and advertised Actions",
       ctx do
    admin = super_admin_fixture(%{must_change_password: false})
    actor = %{user_id: admin.id, bo_session_nonce: admin.bo_session_nonce}
    action = declaration()

    assert {:error, :unavailable} = ActionCatalog.browse(actor)

    advertise(ctx.gateway, 1, [action])
    entry = target(ctx.runtime)

    reference = ProviderCatalog.reference(entry.key, entry.version, entry.contract)

    assert {:ok, [descriptor]} = ActionCatalog.browse(actor)

    assert descriptor == %{
             reference: reference,
             key: entry.key,
             name: "Read",
             description: "Read test status",
             version: "1"
           }

    advertise(ctx.gateway, 2, [])
    assert :empty = await(fn -> if ActionCatalog.browse(actor) == {:ok, []}, do: :empty end)
    assert {:error, {:unknown_action, ^reference}} = ActionCatalog.resolve_reference(reference)

    renamed = %{action | metadata: %{action.metadata | name: "Read status"}}
    advertise(ctx.gateway, 3, [renamed])
    _ = target(ctx.runtime)
    assert {:ok, [%{reference: ^reference, name: "Read status"}]} = ActionCatalog.browse(actor)
  end

  test "catalog discovery preserves distinct references for Actions sharing a display name",
       ctx do
    admin = super_admin_fixture(%{must_change_password: false})
    actor = %{user_id: admin.id, bo_session_nonce: admin.bo_session_nonce}
    action = declaration()
    other = %{action | metadata: %{action.metadata | key: "gateway.test.other"}}

    advertise(ctx.gateway, 1, [action, other])
    _ = target(ctx.runtime)
    assert {:ok, [%{name: "Read"}, %{name: "Read"}] = actions} = ActionCatalog.browse(actor)
    assert actions |> Enum.map(& &1.reference) |> Enum.uniq() |> length() == 2

    advertise(ctx.gateway, 2, [])
    assert :empty = await(fn -> if ActionCatalog.browse(actor) == {:ok, []}, do: :empty end)
    advertise(ctx.gateway, 3, [other, action])
    _ = target(ctx.runtime)
    assert {:ok, reordered} = ActionCatalog.browse(actor)
    assert MapSet.new(reordered) == MapSet.new(actions)
  end

  test "workflow node validation looks up its exact external Action once", ctx do
    advertise(ctx.gateway, 1, [declaration()])
    %{key: key, version: version, contract: contract} = target(ctx.runtime)
    reference = ProviderCatalog.reference(key, version, contract)
    owner = self()

    observe_catalog = fn owner, event, _state ->
      if match?({:in, {:"$gen_call", _, :provider_catalog}}, event) do
        send(owner, :workflow_catalog_lookup)
      end

      owner
    end

    :ok = :sys.install(ctx.runtime, {make_ref(), observe_catalog, owner})

    assert :ok =
             Workflows.Step.Node.validate_node_map(%{
               "name" => "read",
               "type" => "action",
               "module" => reference
             })

    assert_received :workflow_catalog_lookup
    refute_received :workflow_catalog_lookup
  end

  test "catalog discovery rechecks the trusted BO identity and role", ctx do
    admin = super_admin_fixture(%{must_change_password: false})
    staff = user_fixture(%{must_change_password: false})
    actor = %{user_id: admin.id, bo_session_nonce: admin.bo_session_nonce}
    advertise(ctx.gateway, 1, [declaration()])
    _ = target(ctx.runtime)

    for unauthorized <- [
          nil,
          %{person_id: nil, skip_permissions: true},
          %{user_id: admin.id},
          %{actor | bo_session_nonce: Ecto.UUID.generate()},
          %{user_id: staff.id, bo_session_nonce: staff.bo_session_nonce, skip_permissions: true}
        ] do
      assert {:error, :action_not_authorized} = ActionCatalog.browse(unauthorized)
    end

    assert {:ok, [_descriptor]} = ActionCatalog.browse(actor)

    non_confidential = ExternalActionContract.event(:browse, %{}, actor)

    non_confidential = %{
      non_confidential
      | opts: Keyword.delete(non_confidential.opts, :confidential)
    }

    assert %{request: nil, response: {:error, :action_not_authorized}} =
             NodeRouter.dispatch(non_confidential)

    nonce = Ecto.UUID.generate()
    admin = Repo.update!(Ecto.Changeset.change(admin, bo_session_nonce: nonce))
    assert {:error, :action_not_authorized} = ActionCatalog.browse(actor)
    assert {:ok, [_descriptor]} = ActionCatalog.browse(%{actor | bo_session_nonce: nonce})

    Repo.update!(Ecto.Changeset.change(admin, role_id: staff.role_id))

    assert {:error, :action_not_authorized} =
             ActionCatalog.browse(%{actor | bo_session_nonce: nonce})
  end

  test "Agent and Skill saves require current authorization for external grants", ctx do
    admin = super_admin_fixture(%{must_change_password: false})
    actor = %{user_id: admin.id, bo_session_nonce: admin.bo_session_nonce}
    advertise(ctx.gateway, 1, [declaration()])
    _ = target(ctx.runtime)
    assert {:ok, [%{reference: reference}]} = ActionCatalog.browse(actor)

    agent_attrs = %{
      name: "Catalog Agent",
      job: "Read a status",
      model: "test",
      credential_id: ai_credential_fixture(%{}).id,
      enabled_tool_keys: [reference]
    }

    skill_attrs = %{
      name: "catalog-reader",
      body: "Read a status",
      description: "Test status reader",
      provided_tool_keys: [reference]
    }

    assert {:error, rejected_agent} = Zaq.Agent.create_agent(agent_attrs)
    assert errors_on(rejected_agent).enabled_tool_keys != []
    assert {:error, rejected_skill} = Skills.create_skill(skill_attrs)
    assert errors_on(rejected_skill).provided_tool_keys != []

    create_agent =
      Event.new(%{attrs: agent_attrs}, :agent,
        actor: actor,
        opts: [action: :configured_agent_created, confidential: true]
      )

    create_skill =
      Event.new(%{attrs: skill_attrs}, :agent,
        actor: actor,
        opts: [action: :agent_skill_created, confidential: true]
      )

    assert %{response: {:ok, agent}} = NodeRouter.dispatch(create_agent)
    assert %{response: {:ok, skill}} = NodeRouter.dispatch(create_skill)

    assert {:ok, native_agent} =
             Zaq.Agent.create_agent(%{agent_attrs | name: "Native only", enabled_tool_keys: []})

    attrs = %{enabled_skill_ids: [skill.id]}
    assert {:error, rejected_attachment} = Zaq.Agent.update_agent(native_agent, attrs)
    assert errors_on(rejected_attachment).enabled_skill_ids != []

    attach =
      Event.new(%{id: native_agent.id, attrs: attrs}, :agent,
        actor: actor,
        opts: [action: :configured_agent_updated, confidential: true]
      )

    assert %{response: {:ok, %{agent: attached}}} = NodeRouter.dispatch(attach)
    assert attached.enabled_tool_keys == []
    assert attached.enabled_skill_ids == [skill.id]

    advertise(ctx.gateway, 2, [])
    assert :empty = await(fn -> if ActionCatalog.browse(actor) == {:ok, []}, do: :empty end)

    assert {:ok, %{enabled_tool_keys: [^reference]}} =
             Zaq.Agent.update_agent(agent, %{job: "Read a different status"})

    assert {:ok, %{provided_tool_keys: [^reference]}} =
             Skills.update_skill(skill, %{description: "Read test status"})

    assert {:error, _} =
             Zaq.Agent.update_agent(attached, %{enabled_tool_keys: [reference]}, actor)

    assert {:error, _} = Skills.update_skill(skill, %{provided_tool_keys: []})

    assert {:ok, %{provided_tool_keys: []}} =
             Skills.update_skill(skill, %{provided_tool_keys: []}, actor)

    assert {:error, rejected_stale_save} =
             Skills.update_skill(skill, %{provided_tool_keys: [reference]})

    assert errors_on(rejected_stale_save).provided_tool_keys != []
  end

  test "both editors discover and save external Actions through their existing tool picker",
       ctx do
    admin = super_admin_fixture(%{must_change_password: false})
    actor = %{user_id: admin.id, bo_session_nonce: admin.bo_session_nonce}
    conn = init_test_session(build_conn(), actor)
    advertise(ctx.gateway, 1, [declaration()])
    _ = target(ctx.runtime)
    assert {:ok, [%{reference: reference}]} = ActionCatalog.browse(actor)
    credential = ai_credential_fixture(%{provider: "openai"})

    assert {:ok, agents, _} = live(conn, "/bo/agents")
    render_click(agents, "new_agent", %{})
    render_click(agents, "open_tools_picker", %{})
    assert has_element?(agents, "#agent-tools-picker-form", "Read")
    render_change(agents, "add_tool_from_picker", %{"tool_key" => "gateway.test.read"})
    refute has_element?(agents, "[data-selected-tool-key='gateway.test.read']")
    render_change(agents, "add_tool_from_picker", %{"tool_key" => reference})
    assert has_element?(agents, "[data-selected-tool-key='#{reference}']", "Read test status")

    agents
    |> form("#configured-agent-form",
      configured_agent: %{
        name: "Catalog editor agent",
        job: "Read a status",
        credential_id: credential.id,
        model: "gpt-4.1-mini"
      }
    )
    |> render_submit()

    assert {:ok, %{enabled_tool_keys: [^reference]}} =
             Zaq.Agent.get_agent_by_name("Catalog editor agent")

    assert {:ok, skills, _} = live(conn, "/bo/skills")
    render_click(skills, "new_skill", %{})
    render_click(skills, "open_tools_picker", %{})
    assert has_element?(skills, "#skill-tools-picker-form", "Read")
    render_change(skills, "add_tool_from_picker", %{"tool_key" => reference})
    assert has_element?(skills, "[data-selected-tool-key='#{reference}']", "Read test status")

    skills
    |> form("#skill-form",
      skill: %{name: "catalog-editor-skill", body: "Read a status", description: "Test status"}
    )
    |> render_submit()

    assert %{provided_tool_keys: [^reference]} =
             skill =
             Skills.get_active_skill_by_name("catalog-editor-skill")

    advertise(ctx.gateway, 2, [])
    assert :empty = await(fn -> if ActionCatalog.browse(actor) == {:ok, []}, do: :empty end)

    assert render_click(skills, "select_skill", %{"id" => "#{skill.id}"}) =~
             "Unavailable external Action"

    advertise(ctx.gateway, 3, [declaration()])
    _ = target(ctx.runtime)
    render_click(skills, "open_tools_picker", %{})
    assert has_element?(skills, "[data-selected-tool-key='#{reference}']", "Read test status")
    render_click(skills, "remove_tool", %{"key" => reference})
    refute has_element?(skills, "[data-selected-tool-key='#{reference}']")

    skills |> form("#skill-form") |> render_submit()
    assert %{provided_tool_keys: []} = Skills.get_active_skill_by_name(skill.name)
  end

  test "restart preserves exact references and rejects the previous stream as a schedule origin",
       %{gateway: gateway, runtime: runtime, settings: settings} do
    advertise(gateway, 7, [declaration()])
    original = target(runtime)

    generation = :sys.get_state(runtime).generation
    :ok = stop_supervised(Extension)
    next = start_supervised!({Extension, name: nil, settings: settings, poll_interval_ms: 60_000})

    assert_receive {:gateway_connected, ^gateway, handler}, 3_000
    assert_receive {:gateway_request, ^gateway, ^handler, %HealthRequest{}}, 3_000
    advertise(gateway, 7, [declaration()])

    assert ^original = target(next)
    assert {:error, :unavailable} = Extension.provider_origin(next, generation)
  end

  test "a replacement Gateway preserves the exact reference and cannot disclose an old reply",
       %{
         gateway: gateway,
         runtime: runtime,
         handler: handler,
         settings: [shared_root: root] = settings,
         hello: hello
       } do
    advertise(gateway, 7, [declaration()])
    original = target(runtime)
    reference = ProviderCatalog.reference(original.key, original.version, original.contract)
    agent = scheduling_agent_fixture([reference])
    generation = :sys.get_state(runtime).generation

    assert {:ok, job} =
             ActionSchedules.schedule_action(
               %{
                 schedule_id: "survives-gateway-replacement",
                 action_key: original.key,
                 params: %{},
                 scheduled_at: DateTime.add(DateTime.utc_now(), 3_600)
               },
               %{kind: :system, subject: @schedule_subject}
             )

    pending =
      Task.async(fn ->
        Extension.provider_execute(original, %{}, %ExternalActionContext{}, server: runtime)
      end)

    assert_receive {:gateway_provider_frame, ^gateway,
                    %{request_id: id, payload: {:provider_action_request, _}}},
                   3_000

    successor_dir = Path.join(root, "b")
    successor_settings = Certificates.generate!(successor_dir)

    successor =
      ExtensionGateway.start!(successor_dir, hello: {:hello, hello}, notify: {:handover, self()})

    Certificates.publish!(settings, successor_settings)
    {:ok, credentials} = Credentials.load(root)

    push(
      gateway,
      Ecto.UUID.generate(),
      {:tls_rotation, %TlsRotation{credential_generation: credentials.generation}}
    )

    assert_receive {:gateway_control, ^gateway, ^handler, _, :handover_ready, pair}, 3_000
    refute_received {:gateway_enrollment_request, ^successor, _, _}
    push(gateway, Ecto.UUID.generate(), {:handover_commit, pair})
    assert_receive {:gateway_control, ^successor, _, _, :handover_cutover_ack, ^pair}, 3_000
    assert {:error, :outcome_unknown} = Task.await(pending)
    assert {:error, :unavailable} = Extension.provider_catalog(server: runtime)

    push(
      gateway,
      id,
      {:provider_action_reply,
       %ActionReply{sequence: 1, outcome: {:result_json, ~s({"ok":true})}}}
    )

    assert_receive {:gateway_provider_frame, ^gateway,
                    %{
                      request_id: ^id,
                      payload: {:provider_action_receipt, %ActionReceipt{sequence: 1}}
                    }},
                   3_000

    advertise(successor, 7, [declaration()])
    assert ^original = target(runtime)
    assert {:error, :unavailable} = Extension.provider_origin(runtime, generation)
    assert [%{id: ^reference}] = Registry.resolve_entries(agent.enabled_tool_keys)
    assert {:ok, ^reference, _} = ActionContract.resolve(reference, :stored)

    refute_received {:gateway_provider_frame, ^successor,
                     %{payload: {:provider_action_request, _}}}

    job = due_job(Repo.get!(Oban.Job, job.id))
    callback = Task.async(fn -> Worker.perform(job) end)

    assert_receive {:gateway_provider_frame, ^successor,
                    %{request_id: callback_id, payload: {:provider_action_request, _}}},
                   3_000

    push(
      successor,
      callback_id,
      {:provider_action_reply,
       %ActionReply{sequence: 1, outcome: {:result_json, ~s({"ok":true})}}}
    )

    assert {:ok, %{"ok" => true}} = Task.await(callback)
  end

  @tag capabilities: ~w(health.v1 actions.v1)
  test "normal Engine startup offers validation once and allows forward-only selection", ctx do
    %{gateway: gateway, runtime: runtime} = ctx
    assert_received {:gateway_hello, ^gateway, %{capabilities: capabilities}}
    assert Enum.count(capabilities, &(&1 == "validation.v1")) == 1
    assert {:error, :unavailable} = Extension.provider_catalog(server: runtime)
  end

  @tag capabilities: ~w(health.v1 actions.v1 actions.providers.v1 validation.v1)
  test "a provider peer can select validation without UI bindings or startup flags", ctx do
    %{gateway: gateway, runtime: runtime} = ctx
    assert_received {:gateway_hello, ^gateway, %{capabilities: capabilities}}
    assert "validation.v1" in capabilities
    state = :sys.get_state(runtime)
    refute state.ui.bindings?
    advertise(gateway, 1, [declaration()])
    assert target(runtime).key == "gateway.test.read"
  end

  @tag capabilities: ~w(health.v1 actions.v1)
  test "a provider offer the peer did not select leaves legacy Actions enabled", ctx do
    %{gateway: gateway, runtime: runtime} = ctx

    assert_received {:gateway_hello, ^gateway, %{capabilities: capabilities}}
    assert "actions.providers.v1" in capabilities
    assert {:error, :unavailable} = Extension.provider_catalog(server: runtime)

    id = Ecto.UUID.generate()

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
    advertise(gateway, 7, [declaration()])

    assert_receive {:gateway_rejection, ^gateway, %{code: :UNSUPPORTED_OPERATION}}, 1_000
    assert {:error, :unavailable} = Extension.provider_catalog(server: runtime)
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

    assert {:ok, %{}} = Extension.provider_catalog(server: runtime)
  end

  test "calls waiting for the writer are bounded and rechecked before dispatch", ctx do
    advertise(ctx.gateway, 1, [declaration()])
    target = target(ctx.runtime)
    {:ok, entries} = Extension.provider_catalog(server: ctx.runtime)
    limits = %{ActionProtocol.offer(262_144) | max_concurrent: 1}
    catalog = %ProviderCatalog{revision: 1, entries: entries}
    exchange = %ProviderExchange{catalog: catalog, limits: limits}
    wire = %{generation: make_ref(), limit: 262_144, other_usage: {0, 0, 0}}
    now = System.monotonic_time(:millisecond)
    request = {target, %{}, %ExternalActionContext{}, :SYNC, now + 5_000}
    from = {self(), make_ref()}

    assert {:ok, queued} = ProviderExchange.enqueue(exchange, request, from)
    assert {:error, :busy} = ProviderExchange.enqueue(queued, request, from)
    refute ProviderExchange.settled?(queued)

    assert {nil, drained} =
             ProviderExchange.take_request(%{queued | catalog: %ProviderCatalog{}}, wire)

    assert_receive {_, {:error, :unavailable}}
    assert ProviderExchange.settled?(drained)

    assert {:ok, queued} = ProviderExchange.enqueue(exchange, put_elem(request, 4, now), from)
    assert {nil, drained} = ProviderExchange.take_request(queued, wire)
    assert_receive {_, {:error, :deadline_exceeded}}
    assert ProviderExchange.settled?(drained)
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

  test "a same-version permission change is checked before sending an Execute frame", ctx do
    %{gateway: gateway, runtime: runtime} = ctx
    action = declaration()
    advertise(gateway, 1, [action])
    target = target(runtime)
    key = "gateway.test.read"

    permission = %ExternalPermission{
      key: key,
      label: "Read",
      description: "Reads test data",
      category: "Testing",
      available: true
    }

    advertise(gateway, 2, [%{action | required_permissions: [key]}], [permission])

    assert :ok =
             await(fn ->
               case Extension.provider_catalog(server: runtime) do
                 {:ok, %{^key => %{required_permissions: [^key]}}} -> :ok
                 _ -> nil
               end
             end)

    assert {:error, :action_not_authorized} =
             Extension.provider_execute(target, %{}, %ExternalActionContext{}, server: runtime)

    refute_receive {:gateway_provider_frame, ^gateway, %{payload: {:provider_action_request, _}}}
  end

  test "a standby catalog retains assignments but authoritative omission retires them", ctx do
    %{gateway: gateway, runtime: runtime} = ctx
    key = "gateway.test.read"

    permission = %ExternalPermission{
      key: key,
      label: "Read",
      description: "Reads test data",
      category: "Testing",
      available: true
    }

    advertise(gateway, 1, [declaration()], [permission])
    _ = target(runtime)
    assert {:ok, grant} = PeoplePermissions.grant_external(:everyone, key)

    push(
      gateway,
      Ecto.UUID.generate(),
      {:gateway_action_catalog, %GatewayActionCatalog{revision: 2}}
    )

    await(fn -> Extension.provider_catalog(server: runtime) == {:ok, %{}} || nil end)
    assert PeoplePermissions.list_external_grants() == [grant]

    advertise(gateway, 3, [declaration()], [permission])
    _ = target(runtime)
    assert PeoplePermissions.list_external_grants() == [grant]

    advertise(gateway, 4, [])
    await(fn -> PeoplePermissions.list_external_definitions() == [] || nil end)
    assert PeoplePermissions.list_external_definitions() == []
    assert PeoplePermissions.list_external_grants() == []
  end

  test "a configured Agent must have its tool grant and all current Person grants", ctx do
    %{gateway: gateway, runtime: runtime} = ctx
    read = "gateway.test.read"
    register = "gateway.test.register"

    permissions =
      for key <- [read, register] do
        %ExternalPermission{
          key: key,
          label: key,
          description: "Test permission",
          category: "Testing",
          available: true
        }
      end

    advertise(
      gateway,
      1,
      [%{declaration() | required_permissions: [read, register]}],
      permissions
    )

    target = target(runtime)
    reference = ProviderCatalog.reference(target.key, target.version, target.contract)
    agent = scheduling_agent_fixture([reference])
    {:ok, team} = People.create_team(%{name: "Gateway testers"})
    {:ok, person} = People.create_person(%{full_name: "Gateway tester", team_ids: [team.id]})
    actor = %{person: %{id: person.id}, configured_agent_id: agent.id, skip_permissions: true}
    context = %{actor: actor, tool_entry_id: reference}

    assert {:error, _} = ExternalAction.run(%{}, context)

    assert {:error,
            %{type: :permission_denied, missing_permissions: [%{key: ^read}, %{key: ^register}]}} =
             ExternalAction.run(%{}, context)

    assert {:ok, _} = PeoplePermissions.grant_external(:everyone, read)

    assert {:error,
            %{
              type: :permission_denied,
              missing_permissions: [%{key: ^register}],
              retry: false
            }} =
             ExternalAction.run(%{}, context)

    refute_received {:gateway_provider_frame, ^gateway, %{payload: {:provider_action_request, _}}}

    assert {:ok, snapshot} = Extension.provider_permission_snapshot(server: runtime)
    auth_target = %{permission_actor: {actor, false}}

    assert {:error, {:provider_access, :authorization_unavailable, []}} =
             ProviderPermissions.check_grants(
               auth_target,
               [read, register],
               snapshot.permissions,
               snapshot.publication + 1
             )

    assert {:ok, _} = PeoplePermissions.grant_external({:team, team.id}, register)
    unapproved = scheduling_agent_fixture([])

    assert {:error, %{type: :action_not_authorized} = denial} =
             ExternalAction.run(%{}, %{
               context
               | actor: %{actor | configured_agent_id: unapproved.id}
             })

    refute Map.has_key?(denial, :missing_permissions)
    refute_received {:gateway_provider_frame, ^gateway, %{payload: {:provider_action_request, _}}}

    task = Task.async(fn -> ExternalAction.run(%{}, context) end)

    assert_receive {:gateway_provider_frame, ^gateway,
                    %{request_id: id, payload: {:provider_action_request, _}}},
                   2_000

    push(
      gateway,
      id,
      {:provider_action_reply,
       %ActionReply{sequence: 1, outcome: {:result_json, ~s({"ok":true})}}}
    )

    assert {:ok, %{"ok" => true}} = Task.await(task)

    task = Task.async(fn -> ExternalAction.run(%{}, context) end)

    assert_receive {:gateway_provider_frame, ^gateway,
                    %{request_id: id, payload: {:provider_action_request, _}}},
                   2_000

    assert {:ok, _} = People.update_person(person, %{status: "inactive"})

    push(
      gateway,
      id,
      {:provider_action_reply,
       %ActionReply{sequence: 2, outcome: {:result_json, ~s({"ok":true})}}}
    )

    assert {:error, %{type: :outcome_unknown}} = Task.await(task)
    assert {:ok, _} = People.update_person(person, %{status: "active", team_ids: []})
    assert {:error, _} = ExternalAction.run(%{}, context)
    refute_receive {:gateway_provider_frame, ^gateway, %{payload: {:provider_action_request, _}}}
  end

  test "schema registration identifies only the missing database permissions", ctx do
    %{runtime: runtime, gateway: gateway} = ctx
    schema_action = "gateway.database.schemas.register"
    read = %{key: "gateway.database.read", label: "Read database schemas"}
    register = %{key: "gateway.database.register", label: "Register database schemas"}
    base = declaration()

    action = %{
      base
      | metadata: %{base.metadata | key: schema_action, name: "Register external schema"},
        required_permissions: [read.key, register.key],
        input_schema_json:
          declare_schema(%{
            "schema_name" => %{type: "string"},
            "mode" => %{type: "string", enum: ["create", "adopt"]}
          })
    }

    permissions =
      for permission <- [read, register] do
        struct!(
          ExternalPermission,
          Map.merge(permission, %{
            category: "Database",
            description: permission.label,
            available: true
          })
        )
      end

    advertise(gateway, 1, [action], permissions)
    target = target(runtime, schema_action)
    reference = ProviderCatalog.reference(target.key, target.version, target.contract)
    agent = scheduling_agent_fixture([reference])
    {:ok, person} = People.create_person(%{full_name: "Database operator"})
    context = %{actor: %{person: %{id: person.id}, configured_agent_id: agent.id}}
    params = %{"schema_name" => "wechat", "mode" => "create"}
    [entry] = Registry.resolve_entries([reference])

    assert {:error, %ExecutionFailureError{details: details}} =
             ActionContract.execute(entry, params, context)

    assert %{type: :permission_denied, missing_permissions: [^read, ^register]} = details
    assert {:ok, _} = PeoplePermissions.grant_external(:everyone, read.key)

    assert {:error, %ExecutionFailureError{details: details}} =
             ActionContract.execute(entry, params, context)

    assert %{type: :permission_denied, missing_permissions: [^register]} = details
    refute_receive {:gateway_provider_frame, ^gateway, %{payload: {:provider_action_request, _}}}
  end

  test "a trusted workflow bypass skips grants but does not make an inactive declaration callable",
       ctx do
    %{runtime: runtime, gateway: gateway} = ctx
    key = "gateway.test.read"

    permission = %ExternalPermission{
      key: key,
      label: "Read database",
      description: "Reads data",
      category: "Testing",
      available: true
    }

    action = %{declaration() | required_permissions: [key]}
    advertise(gateway, 1, [action], [permission])
    target = target(runtime)
    reference = ProviderCatalog.reference(target.key, target.version, target.contract)
    [entry] = Registry.resolve_entries([reference])
    admin = super_admin_fixture(%{must_change_password: false})

    context = %{
      actor: %{kind: :bo_user, user_id: admin.id, subject: Integer.to_string(admin.id)},
      tool_entry_id: reference,
      action_entry: entry,
      workflow_id: "workflow",
      run_id: "run",
      workflow_step_id: "step",
      step_name: "protected",
      step_index: 0
    }

    assert {:error, _} = ExternalAction.run(%{}, context)
    with_bypass = Map.put(context, :skip_permissions, true)
    task = Task.async(fn -> ExternalAction.run(%{}, with_bypass) end)

    assert_receive {:gateway_provider_frame, ^gateway,
                    %{request_id: id, payload: {:provider_action_request, _}}},
                   2_000

    push(
      gateway,
      id,
      {:provider_action_reply,
       %ActionReply{sequence: 1, outcome: {:result_json, ~s({"ok":true})}}}
    )

    assert {:ok, %{"ok" => true}} = Task.await(task)

    advertise(gateway, 2, [action], [%{permission | available: false}])

    await(fn ->
      case Extension.provider_permission_snapshot(server: runtime) do
        {:ok, %{permissions: %{^key => %{available: false}}}} -> :inactive
        _ -> nil
      end
    end)

    assert {:error, %{type: :permission_unavailable} = error} =
             ExternalAction.run(%{}, with_bypass)

    refute Map.has_key?(error, :missing_permissions)
    refute_receive {:gateway_provider_frame, ^gateway, %{payload: {:provider_action_request, _}}}
  end

  test "an authenticated BO session manages a live Gateway row and revokes while offline", ctx do
    %{runtime: runtime, gateway: gateway} = ctx
    user = Zaq.AccountsFixtures.user_fixture(%{must_change_password: false})
    actor = %{user_id: user.id, bo_session_nonce: user.bo_session_nonce}

    permission = %ExternalPermission{
      key: "gateway.test.read",
      label: "Read database",
      description: "Reads data",
      category: "Database",
      available: true
    }

    advertise(gateway, 1, [declaration()], [permission])
    _ = target(runtime)
    assert {:ok, %{rows: rows}} = PeopleGateway.dispatch(:permissions_matrix, %{}, actor)

    assert [%{permission: handle, available: true}] =
             Enum.filter(rows, &(&1[:source] == :gateway))

    attrs = %{scope: :everyone, permission: handle}

    assert {:error, :action_not_authorized} =
             PeopleGateway.dispatch(:grant_permission, attrs, nil)

    assert {:ok, %{rows: native_only}} = PeopleGateway.dispatch(:permissions_matrix, %{}, nil)
    refute Enum.any?(native_only, &(&1[:source] == :gateway))
    assert {:ok, grant} = PeopleGateway.dispatch(:grant_permission, attrs, actor)
    assert {:ok, ^grant} = PeopleGateway.dispatch(:grant_permission, attrs, actor)

    push(
      gateway,
      Ecto.UUID.generate(),
      {:gateway_action_catalog, %GatewayActionCatalog{revision: 2}}
    )

    await(fn -> Extension.provider_catalog(server: runtime) == {:ok, %{}} || nil end)
    assert {:ok, %{rows: rows}} = PeopleGateway.dispatch(:permissions_matrix, %{}, actor)

    assert [%{permission: ^handle, available: false, grants: grants}] =
             Enum.filter(rows, &(&1[:source] == :gateway))

    assert grants == MapSet.new([:everyone])

    assert {:error, :permission_unavailable} =
             PeopleGateway.dispatch(:grant_permission, attrs, actor)

    assert {:ok, 1} = PeopleGateway.dispatch(:revoke_permission, attrs, actor)
  end

  test "withdrawal does not allow an incompatible contract to reuse the same version", ctx do
    %{gateway: gateway, runtime: runtime} = ctx
    action = declaration()
    advertise(gateway, 1, [action])
    _ = target(runtime)
    advertise(gateway, 2, [])

    assert :ok =
             await(fn ->
               if Extension.provider_catalog(server: runtime) == {:ok, %{}}, do: :ok
             end)

    changed = %{action | input_schema_json: declare_schema(%{"limit" => %{type: "integer"}})}
    advertise(gateway, 3, [changed])

    assert_receive {:gateway_rejection, ^gateway, %{code: :INVALID_ENVELOPE}}, 1_000
    assert {:error, :unavailable} = Extension.provider_catalog(server: runtime)
  end

  test "an authorized caller receives a private diagnostic and the original certainty", ctx do
    advertise(ctx.gateway, 1, [declaration()])
    target = Map.put(target(ctx.runtime), :authorize, fn -> :ok end)

    for {mode, effects?, sequence} <- [{:SYNC, false, 1}, {:ASYNC, false, 2}, {:SYNC, true, 3}] do
      task = start_failure_call(ctx, target, mode)
      message = String.duplicate("é", 128)
      assert {:error, detail} = finish_failure_call(ctx, task, sequence, effects?, message)

      assert %{
               code: :INVALID_ARGUMENT,
               safe_message: ^message,
               effects_may_have_occurred: ^effects?
             } = detail

      refute inspect(detail) =~ message
    end
  end

  test "revoked callers and code-only callers never receive diagnostic text", ctx do
    advertise(ctx.gateway, 1, [declaration()])
    target = target(ctx.runtime)
    {:ok, access} = Agent.start_link(fn -> :ok end)
    authorized = Map.put(target, :authorize, fn -> Agent.get(access, & &1) end)
    task = start_failure_call(ctx, authorized, :SYNC)
    Agent.update(access, fn _ -> {:error, :action_not_authorized} end)
    assert {:error, :outcome_unknown} = finish_failure_call(ctx, task, 1, true, "Private")

    task = start_failure_call(ctx, target, :SYNC)
    assert {:error, :INVALID_ARGUMENT} = finish_failure_call(ctx, task, 2, false, "Private")
    Agent.stop(access)
  end

  test "a changed catalog revision withholds an authorized diagnostic", ctx do
    advertise(ctx.gateway, 1, [declaration()])
    target = Map.put(target(ctx.runtime), :authorize, fn -> :ok end)
    task = start_failure_call(ctx, target, :SYNC)
    advertise(ctx.gateway, 2, [declaration()])
    assert {:error, :INVALID_ARGUMENT} = finish_failure_call(ctx, task, 1, false, "Private")
  end

  test "private diagnostic authorization does not block receipts or catalog updates", ctx do
    %{gateway: gateway, runtime: runtime} = ctx
    advertise(gateway, 1, [declaration()])
    target = Map.put(target(runtime), :authorize, disclosure_barrier())
    {task, id} = start_failure_call(ctx, target, :SYNC)
    caller = task.pid

    reply = %ActionReply{
      sequence: 1,
      outcome: {:failure, %ActionFailure{code: :INVALID_ARGUMENT, safe_message: "Private"}}
    }

    push(gateway, id, {:provider_action_reply, reply})
    assert_receive {:checking_disclosure, ^caller}, 2_000

    assert_receive {:gateway_provider_frame, ^gateway,
                    %{request_id: ^id, payload: {:provider_action_receipt, %{sequence: 1}}}},
                   2_000

    assert {:ok, %{entries: %{"gateway.test.read" => _}}} =
             Extension.provider_permission_snapshot(server: runtime)

    advertise(gateway, 2, [])

    await(fn ->
      case Extension.provider_permission_snapshot(server: runtime) do
        {:ok, %{entries: entries}} when map_size(entries) == 0 -> :withdrawn
        _ -> nil
      end
    end)

    send(caller, {:disclosure, :ok})
    assert {:error, :INVALID_ARGUMENT} = Task.await(task)
  end

  test "a source authorization lost during a People check suppresses missing grant details",
       ctx do
    %{gateway: gateway, runtime: runtime} = ctx
    key = "gateway.test.read"

    permission = %ExternalPermission{
      key: key,
      label: "Read",
      description: "Reads test data",
      category: "Testing",
      available: true
    }

    advertise(gateway, 1, [%{declaration() | required_permissions: [key]}], [permission])
    {:ok, person} = People.create_person(%{full_name: "Reader without the required grant"})
    assert {:missing, [^key]} = PeoplePermissions.external_access(person, [key])

    target =
      target(runtime)
      |> Map.put(:permission_actor, {%{person: %{id: person.id}}, false})
      |> Map.put(:authorize, disclosure_barrier())

    task =
      Task.async(fn ->
        Extension.provider_execute(target, %{}, %ExternalActionContext{}, server: runtime)
      end)

    caller = task.pid
    assert_receive {:checking_disclosure, ^caller}, 2_000
    send(caller, {:disclosure, {:error, :action_not_authorized}})
    assert {:error, :action_not_authorized} = Task.await(task)
    refute_received {:gateway_provider_frame, ^gateway, %{payload: {:provider_action_request, _}}}
  end

  for source <- [:agent, :schedule, :workflow], protected? <- [false, true] do
    test "#{source} revocation affects later invocations (People requirements: #{protected?})",
         %{gateway: gateway, runtime: runtime} do
      key = "gateway.test.read"

      permissions =
        if unquote(protected?) do
          [
            %ExternalPermission{
              key: key,
              label: "Read",
              description: "Reads test data",
              category: "Testing",
              available: true
            }
          ]
        else
          []
        end

      advertise(
        gateway,
        1,
        [%{declaration() | required_permissions: Enum.map(permissions, & &1.key)}],
        permissions
      )

      entry = target(runtime)
      reference = ProviderCatalog.reference(entry.key, entry.version, entry.contract)
      {:ok, person} = People.create_person(%{full_name: "Authorized at admission"})

      if unquote(protected?),
        do: assert({:ok, _} = PeoplePermissions.grant_external(:everyone, key))

      {context, revoke_source} = revocable_call(unquote(source), person, reference)
      writer = :sys.get_state(runtime).writer.pid

      # Hold a real stream write so the invocation queues after source admission.
      :erlang.suspend_process(writer)

      task =
        try do
          send(runtime, :probe)
          await(fn -> :sys.get_state(runtime).writing || nil end)
          invocation = Task.async(fn -> ExternalAction.run(%{}, context) end)
          await(fn -> not :queue.is_empty(:sys.get_state(runtime).provider.waiting) || nil end)
          revoke_source.()
          invocation
        after
          :erlang.resume_process(writer)
        end

      assert_receive {:gateway_provider_frame, ^gateway,
                      %{request_id: id, payload: {:provider_action_request, _}}},
                     2_000

      push(
        gateway,
        id,
        {:provider_action_reply,
         %ActionReply{sequence: 1, outcome: {:result_json, ~s({"ok":true})}}}
      )

      assert {:error, %{type: :outcome_unknown}} = Task.await(task)
      assert {:error, %{type: :action_not_authorized}} = ExternalAction.run(%{}, context)

      refute_received {:gateway_provider_frame, ^gateway,
                       %{payload: {:provider_action_request, _}}}
    end
  end

  test "agent, workflow and schedule callbacks keep private diagnostics out of errors", ctx do
    %{runtime: runtime, gateway: gateway} = ctx
    advertise(gateway, 1, [declaration()])
    target = target(runtime)
    reference = ProviderCatalog.reference(target.key, target.version, target.contract)
    agent = scheduling_agent_fixture([reference])
    [entry] = Registry.resolve_entries(agent.enabled_tool_keys)
    user = super_admin_fixture(%{must_change_password: false})
    operator = %{kind: :bo_user, subject: Integer.to_string(user.id), user_id: user.id}

    calls = [
      {:EXECUTION_SOURCE_AGENT, %{actor: scheduling_actor(agent)}},
      {:EXECUTION_SOURCE_WORKFLOW,
       %{
         actor: operator,
         action_entry: entry,
         workflow_id: "workflow",
         run_id: "run",
         workflow_step_id: "step",
         step_name: "check",
         step_index: 0
       }},
      {:EXECUTION_SOURCE_SCHEDULE,
       %{
         actor: %{kind: :system, subject: @schedule_subject},
         scheduled_action?: true,
         schedule_id: "check"
       }}
    ]

    for {{source, context}, sequence} <- Enum.with_index(calls, 1) do
      task =
        Task.async(fn -> ExternalAction.run(%{}, Map.put(context, :tool_entry_id, reference)) end)

      assert_receive {:gateway_provider_frame, ^gateway,
                      %{
                        request_id: id,
                        payload:
                          {:provider_action_request,
                           %{operation: {:execute, %{context: %{execution_source: ^source}}}}}
                      }},
                     2_000

      effects? = sequence != 1
      diagnostic = "Private validation detail"

      assert {:error, %{retryable?: false} = error} =
               finish_failure_call(ctx, {task, id}, sequence, effects?, diagnostic)

      assert error.type == if(effects?, do: :outcome_unknown, else: :external_action_failed)
      refute inspect(error) =~ diagnostic
    end

    refute_received {:gateway_provider_frame, ^gateway, %{payload: {:provider_action_request, _}}}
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
    assert job.meta["provider_owner"] == @schedule_subject
    assert job.max_attempts == 1
    assert "enc:" <> _ = job.args["encrypted_params"]
    refute Map.has_key?(job.args, "params")
    push(gateway, id, {:action_receipt, %ActionReceipt{sequence: 1}})

    job = due_job(job)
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

  test "a stored schedule cannot resolve an alias or follow a new catalog version", ctx do
    declaration = declaration()
    key = declaration.metadata.key
    advertise(ctx.gateway, 1, [declaration])
    target(ctx.runtime)

    actor = %{kind: :system, subject: @schedule_subject}

    attrs = %{
      schedule_id: "pinned",
      action_key: key,
      params: %{},
      scheduled_at: DateTime.add(DateTime.utc_now(), 3_600)
    }

    assert {:error, :action_not_authorized} =
             ActionSchedules.schedule_action(attrs, %{actor | subject: Ecto.UUID.generate()})

    assert {:ok, job} = ActionSchedules.schedule_action(attrs, actor)
    job = Repo.get!(Oban.Job, job.id)
    reference = job.args["action_key"]
    refute reference == key

    assert {:cancel, {:error, {:unknown_action, ^key}}} =
             Worker.perform(%{job | args: Map.put(job.args, "action_key", key)})

    advertise(ctx.gateway, 2, [%{declaration | metadata: %{declaration.metadata | version: "2"}}])

    await(fn ->
      case ActionContract.resolve(key, :registered) do
        {:ok, new_reference, _entry} when new_reference != reference -> :updated
        _ -> nil
      end
    end)

    assert {:cancel, {:error, {:unknown_action, ^reference}}} = Worker.perform(job)
    gateway = ctx.gateway
    refute_received {:gateway_provider_frame, ^gateway, %{payload: {:provider_action_request, _}}}
  end

  test "a user schedule checks People grants at submission and again when due", ctx do
    %{runtime: runtime, gateway: gateway} = ctx
    key = "gateway.test.read"

    permission = %ExternalPermission{
      key: key,
      label: "Read database",
      description: "Reads data",
      category: "Testing",
      available: true
    }

    advertise(gateway, 1, [%{declaration() | required_permissions: [key]}], [permission])
    target = target(runtime)
    reference = ProviderCatalog.reference(target.key, target.version, target.contract)
    agent = scheduling_agent_fixture([reference])
    user = Zaq.AccountsFixtures.user_fixture(%{must_change_password: false})
    {:ok, person} = People.create_person(%{full_name: "Scheduled Gateway caller"})
    actor = %{user_id: user.id, configured_agent_id: agent.id, person: %{id: person.id}}

    attrs = %{
      schedule_id: "protected-read",
      action_key: reference,
      params: %{},
      scheduled_at: DateTime.add(DateTime.utc_now(), 3_600)
    }

    assert {:error,
            %{
              type: :permission_denied,
              missing_permissions: [%{key: ^key, label: "Read database"}]
            }} =
             ActionSchedules.schedule_action(attrs, actor)

    tool_params = %{attrs | scheduled_at: DateTime.to_iso8601(attrs.scheduled_at)}

    assert {:error, %ExecutionFailureError{details: details} = error} =
             ActionContract.execute(ScheduleAction, tool_params, %{actor: actor})

    assert %{type: :permission_denied, missing_permissions: [%{key: ^key}]} = details
    refute Error.retryable?(error)

    assert {:ok, _} = PeoplePermissions.grant_external(:everyone, key)
    assert {:ok, job} = ActionSchedules.schedule_action(attrs, actor)
    assert {:ok, 1} = PeoplePermissions.revoke_external(:everyone, key)

    assert {:error, %{type: :permission_denied}} =
             ActionSchedules.schedule_action(
               %{attrs | scheduled_at: DateTime.add(attrs.scheduled_at, 60)},
               actor
             )

    assert Repo.get!(Oban.Job, job.id).scheduled_at == job.scheduled_at

    job = due_job(job)
    args = Map.put(job.args, "skip_permissions", true)
    assert {:cancel, {:error, :permission_denied}} = Worker.perform(%{job | args: args})
    refute_receive {:gateway_provider_frame, ^gateway, %{payload: {:provider_action_request, _}}}
  end

  defp due_job(job) do
    job
    |> Ecto.Changeset.change(
      scheduled_at: DateTime.add(DateTime.utc_now(), -1),
      state: "executing",
      attempt: 1
    )
    |> Repo.update!()
    |> Repo.reload!()
  end

  test "a configured agent executes the granted catalog entry and revocation prevents dispatch",
       ctx do
    %{runtime: runtime, gateway: gateway} = ctx
    advertise(gateway, 1, [declaration()])
    target = target(runtime)
    reference = ProviderCatalog.reference(target.key, target.version, target.contract)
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

  test "explicit request tools cannot gain another grant or substitute an untrusted entry",
       %{gateway: gateway, runtime: runtime} do
    advertise(gateway, 1, [declaration()])
    target(runtime)
    assert {:ok, ref, entry} = ActionContract.resolve("gateway.test.read", :registered)

    for selection <- [[], [Increment], [entry], %{entry.name => entry}] do
      assert {:ok, [tools: ^selection]} = Registry.request_tools(nil, [ref], tools: selection)
    end

    assert {:error, :action_not_authorized} = Registry.request_tools(nil, [], tools: [entry])

    assert {:error, :action_not_authorized} =
             Registry.request_tools(nil, [ref], tools: [%{entry | metadata: %{}}])

    assert {:error, {:tool_name_collision, _}} =
             Registry.request_tools(nil, [ref],
               tools: [Increment, %{entry | name: Increment.name()}]
             )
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
    assert {:ok, read_key, read_entry} = ActionContract.resolve("gateway.test.read", :registered)

    assert {:ok, write_key, write_entry} =
             ActionContract.resolve("gateway.test.write", :registered)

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

  test "a running Agent gets external tools from active Skills and loses the last grant", ctx do
    admin = super_admin_fixture(%{must_change_password: false})
    bo_actor = %{user_id: admin.id, bo_session_nonce: admin.bo_session_nonce}
    advertise(ctx.gateway, 1, [declaration()])
    _ = target(ctx.runtime)
    assert {:ok, reference, entry} = ActionContract.resolve("gateway.test.read", :registered)

    skills =
      for name <- ~w(reader verifier) do
        assert {:ok, skill} =
                 Skills.create_skill(
                   %{
                     name: name,
                     body: "Read a status",
                     description: "Test status reader",
                     provided_tool_keys: [reference]
                   },
                   bo_actor
                 )

        skill
      end

    model = "gpt-4.1-mini"
    test_pid = self()

    {_stub, endpoint} =
      OpenAIStub.start!(
        fn _conn, body ->
          names = body |> Jason.decode!() |> Map.fetch!("tools") |> Enum.map(& &1["name"])
          send(test_pid, {:advertised_tools, names})
          {200, MultiAgentOpenAIStub.text_sse("Done.", model)}
        end,
        self()
      )

    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: endpoint, api_key: "test-key"})

    agent =
      scheduling_agent_fixture(["basic.increment"], %{
        credential_id: credential.id,
        model: model,
        enabled_skill_ids: Enum.map(skills, & &1.id),
        model_max_context_tokens: 32_000
      })

    actor = scheduling_actor(agent)
    server_id = "skill-grants-#{agent.id}"
    on_exit(fn -> ServerManager.stop_server(agent, server_id) end)
    assert {:ok, server} = ServerManager.ensure_server(agent, server_id, nil, actor: actor)

    ask = fn ->
      assert {:ok, request} = Factory.ask_with_config(server, "Read", agent)
      assert {:ok, "Done."} = Factory.await(request, timeout: 10_000)
      assert_receive {:advertised_tools, names}, 2_000
      assert Increment.name() in names
      Enum.count(names, &(&1 == entry.name))
    end

    assert :ok = Zaq.Agent.authorize_registered_tool(agent.id, reference)
    assert ask.() == 1
    [first, second] = skills
    assert {:ok, _} = Skills.update_skill(first, %{active: false})
    assert ask.() == 1
    assert {:ok, _} = Skills.update_skill(second, %{active: false})
    assert ask.() == 0

    assert {:error, :action_not_authorized} =
             Zaq.Agent.authorize_registered_tool(agent.id, reference)

    assert {:error, :action_not_authorized} =
             Factory.ask_with_config(server, "Override", agent, tools: [entry])
  end

  for translator <- [Zaq.Agent.Tools.Workflow.Iterate, Zaq.Agent.Tools.Workflow.Batch] do
    @translator translator
    test "#{inspect(translator)} binds a declared business field without interning its name",
         ctx do
      field = "business_#{System.unique_integer([:positive])}"
      schema = declare_schema(%{field => %{"type" => "boolean"}})
      advertise(ctx.gateway, 1, [%{declaration() | input_schema_json: schema}])
      target(ctx.runtime)
      assert {:ok, ref, _} = ActionContract.resolve("gateway.test.read", :registered)
      user = super_admin_fixture(%{must_change_password: false})
      actor = %{kind: :bo_user, subject: Integer.to_string(user.id), user_id: user.id}
      stub(Zaq.NodeRouterMock, :dispatch, fn %Event{} = event -> event end)

      body = %{"type" => "action", "name" => "read", "module" => ref, "params" => %{}}

      loop = %{
        "type" => "action",
        "name" => "loop",
        "module" => inspect(@translator),
        "index" => 1,
        "params" => %{"delivery" => "item", "process" => [body]}
      }

      assert {:error, :catalog_action_requires_workflow_run} =
               Workflows.DagBuilder.build(%{"nodes" => [loop], "edges" => []})

      {:ok, workflow} =
        Workflows.create_workflow(%{
          name: "Mapped catalog action",
          status: "draft",
          nodes: [
            %{
              "type" => "action",
              "name" => "source",
              "module" => "Zaq.Engine.Workflows.Test.CaptureValue",
              "params" => %{"value" => [false]},
              "index" => 0
            },
            loop
          ],
          edges: [%{from: "source", to: "loop", mapping: %{"items" => "source.captured"}}]
        })

      {:ok, run} = Workflows.create_run(workflow, Event.new(%{}, :engine, actor: actor))
      task = Task.async(fn -> Workflows.start_run(run) end)
      gateway = ctx.gateway

      assert_receive {:gateway_provider_frame, ^gateway,
                      %{
                        request_id: id,
                        payload:
                          {:provider_action_request,
                           %ActionRequest{operation: {:execute, execute}}}
                      }},
                     3_000

      assert Jason.decode!(execute.arguments_json) == %{field => false}
      assert execute.context.workflow_step_name == "loop/read[0]"

      push(
        gateway,
        id,
        {:provider_action_reply,
         %ActionReply{sequence: 1, outcome: {:result_json, ~s({"ok":true})}}}
      )

      assert {:ok, %{status: "completed"}} = Task.await(task)
      assert Workflows.get_step_run_by_name(run.id, "loop/read[0]").input == %{}
      assert_raise ArgumentError, fn -> String.to_existing_atom(field) end
    end
  end

  test "a workflow binds its snapshotted target and sends persisted step provenance", ctx do
    %{runtime: runtime, gateway: gateway} = ctx
    advertise(gateway, 1, [declaration()])
    target = target(runtime)
    reference = ProviderCatalog.reference(target.key, target.version, target.contract)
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
             run_step(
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

  test "an ephemeral workflow returns output from a Gateway Action without persisting execution",
       %{gateway: gateway, runtime: runtime} do
    start_supervised!(ContextProbe)

    action = %{
      declaration()
      | input_schema_json: declare_schema(%{"approved" => %{type: "boolean"}})
    }

    advertise(gateway, 1, [action])
    %{key: key, version: version, contract: contract} = target(runtime)
    reference = ProviderCatalog.reference(key, version, contract)
    user = super_admin_fixture(%{must_change_password: false})
    actor_id = Integer.to_string(user.id)
    actor = %{kind: :bo_user, subject: actor_id, user_id: user.id}
    stub(Zaq.NodeRouterMock, :dispatch, fn %Event{} = event -> event end)

    assert {:ok, workflow} =
             Workflows.create_workflow(%{
               name: "Ephemeral Gateway output",
               status: "draft",
               nodes: [
                 %{
                   name: "prepare",
                   type: "action",
                   index: 0,
                   module: inspect(ContextCaptureAction)
                 },
                 %{name: "read", type: "action", index: 1, module: reference},
                 %{name: "finish", type: "action", index: 2, module: inspect(CaptureValue)}
               ],
               edges: [
                 %{from: "prepare", to: "read", mapping: %{"approved" => "captured"}},
                 %{from: "read", to: "finish", mapping: %{"value" => "ok"}}
               ]
             })

    event = Event.new(%{}, :engine, actor: actor)
    assert {:ok, run} = Workflows.create_run(workflow, event, %{}, mode: :ephemeral)
    run_id = run.id
    workflow_id = workflow.id
    task = Task.async(fn -> Workflows.start_run(run, return: :output) end)

    assert_receive {:gateway_provider_frame, ^gateway,
                    %{
                      request_id: request_id,
                      payload:
                        {:provider_action_request,
                         %ActionRequest{
                           provider_catalog_revision: 1,
                           operation: {:execute, execute}
                         }}
                    }},
                   3_000

    assert %ExecuteAction{
             key: ^key,
             arguments_json: arguments_json,
             context: %ExternalActionContext{
               actor_type: :ACTOR_TYPE_BO_USER,
               actor_id: ^actor_id,
               execution_source: :EXECUTION_SOURCE_WORKFLOW,
               workflow_id: ^workflow_id,
               workflow_run_id: ^run_id,
               workflow_step_id: step_id,
               workflow_step_name: "read",
               workflow_step_index: 1
             }
           } = execute

    assert Jason.decode!(arguments_json) == %{"approved" => true}
    assert %{workflow_execution: %{store: store}} = ContextProbe.get_context()

    assert %{id: ^step_id, status: "running", input: stored_input} =
             ExecutionStore.find_step(store, "read")

    assert stored_input == %{}

    push(
      gateway,
      request_id,
      {:provider_action_reply,
       %ActionReply{sequence: 1, outcome: {:result_json, ~s({"ok":false})}}}
    )

    assert {:ok, %{"captured" => false}} = Task.await(task)

    refute_receive {:gateway_provider_frame, ^gateway,
                    %{
                      payload:
                        {:provider_action_request, %ActionRequest{operation: {:execute, _}}}
                    }}

    assert Workflows.get_run(run_id) == nil
    assert Workflows.list_step_runs(run_id) == []
  end

  test "an ephemeral workflow does not redispatch an interrupted Gateway step", ctx do
    %{runtime: runtime, gateway: gateway} = ctx
    advertise(gateway, 1, [declaration()])
    target = target(runtime)
    reference = ProviderCatalog.reference(target.key, target.version, target.contract)
    user = super_admin_fixture(%{must_change_password: false})
    actor = %{kind: :bo_user, subject: Integer.to_string(user.id), user_id: user.id}
    stub(Zaq.NodeRouterMock, :dispatch, fn %Event{} = event -> event end)

    {:ok, workflow} =
      Workflows.create_workflow(%{
        name: "Interrupted Gateway Action",
        status: "draft",
        nodes: [%{name: "status", type: "action", index: 0, module: reference, params: %{}}],
        edges: []
      })

    event = Event.new(%{}, :engine, actor: actor)
    assert {:ok, run} = Workflows.create_run(workflow, event, %{}, mode: :ephemeral)
    assert :ok = Workflows.start_run_async(run)
    run_id = run.id

    assert_receive {:gateway_provider_frame, ^gateway,
                    %{
                      payload:
                        {:provider_action_request,
                         %{operation: {:execute, %{context: %{workflow_run_id: ^run_id}}}}}
                    }},
                   3_000

    assert {:ok, %{status: "paused"} = paused} = Workflows.pause_run(run)
    assert {:error, {:incomplete, %{id: ^run_id}}} = Workflows.resume_run(paused, return: :output)
    refute_receive {:gateway_provider_frame, ^gateway, %{payload: {:provider_action_request, _}}}
    assert Workflows.get_run(run_id) == nil
    assert Workflows.list_step_runs(run_id) == []
  end

  describe "external Action availability in an imported workflow" do
    setup ctx do
      action = %{declaration() | input_schema_json: declare_schema(%{"ok" => %{type: "boolean"}})}

      advertise(ctx.gateway, 1, [action])
      _ = target(ctx.runtime)
      assert {:ok, reference, _entry} = ActionContract.resolve("gateway.test.read", :registered)

      user = super_admin_fixture(%{must_change_password: false})
      actor = %{kind: :bo_user, subject: Integer.to_string(user.id), user_id: user.id}
      source_event = Event.new(%{}, :engine, actor: actor)
      {first_action, first_output} = Map.get(ctx, :first_step, {Noop, "noop"})
      test_pid = self()

      stub(Zaq.NodeRouterMock, :dispatch, fn %Event{} = event ->
        if event.name == :workflow, do: send(test_pid, {:workflow_event, event.request})
        event
      end)

      assert {:ok, workflow} =
               Workflows.import_workflow(%{
                 "name" => "External Action availability",
                 "nodes" => [
                   %{
                     "name" => "prepare",
                     "type" => "action",
                     "index" => 0,
                     "module" => inspect(first_action)
                   },
                   %{"name" => "fetch", "type" => "action", "index" => 1, "module" => reference},
                   %{
                     "name" => "process",
                     "type" => "action",
                     "index" => 2,
                     "module" => inspect(OkAction)
                   }
                 ],
                 "edges" => [
                   %{"from" => "prepare", "to" => "fetch", "mapping" => %{"ok" => first_output}},
                   %{"from" => "fetch", "to" => "process"}
                 ]
               })

      %{
        workflow: workflow,
        source_event: source_event,
        user: user,
        reference: reference,
        action: action
      }
    end

    test "completes all steps and dispatches the external Action once when available", ctx do
      assert_workflow_completes(ctx)
    end

    test "withdrawal before run creation fails preparation and explains it in the run view",
         ctx do
      withdraw_workflow_action(ctx)
      run = assert_workflow_preparation_fails(ctx)

      conn =
        init_test_session(build_conn(), %{
          user_id: ctx.user.id,
          bo_session_nonce: ctx.user.bo_session_nonce
        })

      assert {:ok, view, html} = live(conn, "/bo/workflows/#{ctx.workflow.id}/runs/#{run.id}")
      assert html =~ "Run failed before any step executed"
      assert has_element?(view, "pre", run.log_summary["error"])
    end

    test "an unavailable catalog fails preparation before any step executes", ctx do
      gateway = ctx.gateway
      advertise(gateway, 2, [ctx.action, ctx.action])
      assert_receive {:gateway_rejection, ^gateway, %{code: :INVALID_ENVELOPE}}, 1_000
      assert {:error, :unavailable} = Extension.provider_catalog(server: ctx.runtime)

      assert_workflow_preparation_fails(ctx)
    end

    test "withdrawal between run creation and startup fails at the affected step", ctx do
      assert {:ok, run} = Workflows.create_run(ctx.workflow, ctx.source_event)
      withdraw_workflow_action(ctx)

      assert {:ok, %{status: "failed"}} = Workflows.start_run(run)
      assert_workflow_fails_at_external_step(run.id, ctx.gateway)
    end

    @tag first_step: {NotifyThenBlock, "ok"}
    test "withdrawal after startup fails at the affected step without dispatch or downstream execution",
         ctx do
      start_supervised!(SignalListener)
      SignalListener.listen(self())

      assert {:ok, run} = Workflows.create_run(ctx.workflow, ctx.source_event)
      task = Task.async(fn -> Workflows.start_run(run) end)
      assert_receive {:fork_running, step_pid}, 3_000
      assert %{status: "running"} = Workflows.get_run!(run.id)

      withdraw_workflow_action(ctx)
      send(step_pid, :release)
      assert {:ok, %{status: "failed"}} = Task.await(task)

      assert_workflow_fails_at_external_step(run.id, ctx.gateway)
    end

    test "a fresh run of the same workflow completes after the exact contract is restored", ctx do
      withdraw_workflow_action(ctx)
      assert {:ok, failed_run} = Workflows.create_run(ctx.workflow, ctx.source_event)
      assert {:error, _reason} = Workflows.start_run(failed_run)

      advertise(ctx.gateway, 3, [ctx.action])
      reference = ctx.reference

      assert {:ok, ^reference, _entry} =
               await(fn ->
                 case ActionContract.resolve(reference, :stored) do
                   {:ok, _, _} = resolved -> resolved
                   {:error, _} -> nil
                 end
               end)

      assert_workflow_completes(ctx)
      assert %{status: "failed"} = Workflows.get_run!(failed_run.id)
    end
  end

  defp withdraw_workflow_action(%{gateway: gateway, runtime: runtime}) do
    advertise(gateway, 2, [])

    assert :withdrawn =
             await(fn ->
               if Extension.provider_catalog(server: runtime) == {:ok, %{}}, do: :withdrawn
             end)
  end

  defp assert_workflow_preparation_fails(%{
         gateway: gateway,
         workflow: workflow,
         source_event: source_event
       }) do
    assert {:ok, run} = Workflows.create_run(workflow, source_event)
    run_id = run.id
    assert {:error, _reason} = Workflows.start_run(run)

    failed_run = Workflows.get_run!(run_id)

    assert %{
             status: "failed",
             log_summary: %{"step_count" => 0, "failed_step_count" => 0, "error" => error}
           } = failed_run

    assert is_binary(error) and String.trim(error) != ""
    assert [] == Workflows.list_step_runs(run_id)
    assert_received {:workflow_event, %{action: "run.failed", run_id: ^run_id}}
    refute_received {:workflow_event, %{action: "run.started", run_id: ^run_id}}
    refute_received {:gateway_provider_frame, ^gateway, %{payload: {:provider_action_request, _}}}
    failed_run
  end

  defp assert_workflow_fails_at_external_step(run_id, gateway) do
    assert %{status: "completed"} = Workflows.get_step_run_by_name(run_id, "prepare")

    assert %{status: "failed", errors: %{"reason" => reason}} =
             Workflows.get_step_run_by_name(run_id, "fetch")

    assert is_binary(reason) and String.trim(reason) != ""
    assert is_nil(Workflows.get_step_run_by_name(run_id, "process"))
    refute_received {:gateway_provider_frame, ^gateway, %{payload: {:provider_action_request, _}}}
  end

  defp assert_workflow_completes(%{
         gateway: gateway,
         workflow: workflow,
         source_event: source_event
       }) do
    assert {:ok, run} = Workflows.create_run(workflow, source_event)
    run_id = run.id
    task = Task.async(fn -> Workflows.start_run(run) end)

    assert_receive {:gateway_provider_frame, ^gateway,
                    %{
                      request_id: request_id,
                      payload:
                        {:provider_action_request, %ActionRequest{operation: {:execute, execute}}}
                    }},
                   3_000

    assert %ExecuteAction{
             arguments_json: arguments_json,
             context: %ExternalActionContext{
               workflow_run_id: ^run_id,
               workflow_step_name: "fetch"
             }
           } = execute

    assert Jason.decode!(arguments_json) == %{"ok" => true}

    push(
      gateway,
      request_id,
      {:provider_action_reply,
       %ActionReply{sequence: 1, outcome: {:result_json, ~s({"ok":true})}}}
    )

    assert {:ok, %{status: "completed"}} = Task.await(task)
    assert %{status: "completed"} = Workflows.get_step_run_by_name(run_id, "prepare")

    assert %{status: "completed", results: %{"ok" => true}} =
             Workflows.get_step_run_by_name(run_id, "fetch")

    assert %{status: "completed"} = Workflows.get_step_run_by_name(run_id, "process")
    refute_received {:gateway_provider_frame, ^gateway, %{payload: {:provider_action_request, _}}}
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

  defp start_failure_call(%{runtime: runtime, gateway: gateway}, target, mode) do
    task =
      Task.async(fn ->
        Extension.provider_execute(target, %{}, %ExternalActionContext{},
          server: runtime,
          mode: mode
        )
      end)

    assert_receive {:gateway_provider_frame, ^gateway,
                    %{request_id: id, payload: {:provider_action_request, _}}},
                   2_000

    {task, id}
  end

  defp finish_failure_call(%{gateway: gateway}, {task, id}, sequence, effects?, message) do
    failure = %ActionFailure{
      code: :INVALID_ARGUMENT,
      safe_message: message,
      effects_may_have_occurred: effects?
    }

    reply = %ActionReply{sequence: sequence, outcome: {:failure, failure}}
    push(gateway, id, {:provider_action_reply, reply})

    assert_receive {:gateway_provider_frame, ^gateway,
                    %{
                      request_id: ^id,
                      payload: {:provider_action_receipt, %{sequence: ^sequence}}
                    }},
                   2_000

    Task.await(task)
  end

  defp disclosure_barrier do
    parent = self()

    fn ->
      send(parent, {:checking_disclosure, self()})

      receive do
        {:disclosure, decision} -> decision
      after
        3_000 -> {:error, :action_not_authorized}
      end
    end
  end

  defp revocable_call(:workflow, person, reference) do
    user = super_admin_fixture(%{must_change_password: false})
    role = role_fixture()
    [entry] = Registry.resolve_entries([reference])

    context = %{
      actor: %{user_id: user.id, person: %{id: person.id}},
      tool_entry_id: reference,
      action_entry: entry,
      workflow_id: "workflow",
      run_id: "run",
      workflow_step_id: "step",
      step_name: "check",
      step_index: 0
    }

    {context, fn -> Repo.update!(Ecto.Changeset.change(user, role_id: role.id)) end}
  end

  defp revocable_call(source, person, reference) do
    agent = scheduling_agent_fixture([reference])
    actor = %{configured_agent_id: agent.id, person: %{id: person.id}}
    context = %{actor: actor, tool_entry_id: reference}

    context =
      if source == :schedule,
        do: Map.merge(context, %{scheduled_action?: true, schedule_id: "check"}),
        else: context

    {context, fn -> Repo.update!(Ecto.Changeset.change(agent, enabled_tool_keys: [])) end}
  end

  defp target(runtime, key \\ "gateway.test.read") do
    await(fn ->
      case Extension.provider_catalog(server: runtime) do
        {:ok, %{^key => entry}} ->
          %{
            key: entry.key,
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

  defp advertise(gateway, revision, actions, permissions \\ []),
    do:
      push(
        gateway,
        Ecto.UUID.generate(),
        {:gateway_action_catalog,
         %GatewayActionCatalog{
           revision: revision,
           actions: actions,
           permissions: permissions,
           authoritative: true
         }}
      )

  defp push(gateway, request_id, payload),
    do:
      ExtensionGateway.push(gateway, %GatewayEnvelope{
        request_id: request_id,
        protocol_version: 1,
        payload: payload
      })
end
