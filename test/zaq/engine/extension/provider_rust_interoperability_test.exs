defmodule Zaq.Engine.Extension.ProviderRustInteroperabilityTest do
  use ZaqWeb.ConnCase, async: false

  import Mox, only: [stub: 3]
  import Phoenix.LiveViewTest
  import Zaq.AccountsFixtures
  import Zaq.ActionScheduleFixtures
  import Zaq.SystemConfigFixtures, only: [ai_credential_fixture: 1]

  alias Jido.Tools.Basic.Increment
  alias Zaq.Accounts.{People, PeoplePermissions}
  alias Zaq.Agent.{Factory, ServerManager}
  alias Zaq.Agent.Skills
  alias Zaq.Agent.Tools.ActionContract
  alias Zaq.Agent.Tools.Workflow.RunAgent
  alias Zaq.Engine.ActionSchedules.Worker
  alias Zaq.Engine.Extension
  alias Zaq.Engine.Extension.ExternalAction
  alias Zaq.Engine.Extension.ProviderExchange

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    UiArgument,
    UiDiscover,
    UiFormValues,
    UiTarget,
    UiValue
  }

  alias Zaq.Engine.Workflows
  alias Zaq.Event
  alias Zaq.ExtensionGateway.Rust
  alias Zaq.NodeRouter
  alias Zaq.Repo
  alias Zaq.TestSupport.{MultiAgentOpenAIStub, OpenAIStub}
  alias ZaqWeb.Components.ExtensionUI.{Client, Renderer}

  @moduletag :managed_provider_fixture
  @read "gateway.test.read"
  @write "gateway.test.write"
  @schedule "gateway.test.schedule"

  setup ctx do
    stub(Zaq.NodeRouterMock, :dispatch, &NodeRouter.dispatch/1)
    root = Path.join(System.tmp_dir!(), "zg-#{System.unique_integer([:positive])}")
    env = [{~c"GATEWAY_PROVIDER_FIXTURE_ROOT", String.to_charlist(root)}]

    env =
      if ctx[:gateway_permissions],
        do: [{~c"GATEWAY_PROVIDER_FIXTURE_PERMISSIONS", ~c"1"} | env],
        else: env

    gateway =
      Rust.start!(root,
        binary: System.fetch_env!("GATEWAY_PROVIDER_FIXTURE_BINARY"),
        socket_path: "gateway.sock",
        args: ["--ignored", "--exact", "managed_provider_fixture", "--nocapture"],
        env: env,
        notify: if(ctx[:gateway_permissions], do: self())
      )

    on_exit(fn ->
      Rust.stop(gateway)
      File.rm_rf!(root)
    end)

    discover = %UiDiscover{renderer_offers: Renderer.offers()}

    opts = [
      name: nil,
      settings: [shared_root: root],
      ui_catalog: {discover, [sections: ["system"], icons: ["settings"]]}
    ]

    runtime = start_supervised!({Extension, opts})
    expected_actions = if ctx[:gateway_permissions], do: 7, else: 3

    previous_runtime = Application.get_env(:zaq, :extension_runtime)
    Application.put_env(:zaq, :extension_runtime, runtime)

    on_exit(fn ->
      if previous_runtime do
        Application.put_env(:zaq, :extension_runtime, previous_runtime)
      else
        Application.delete_env(:zaq, :extension_runtime)
      end
    end)

    assert {:ok, %{@read => _, @write => _, @schedule => _}} =
             await(fn ->
               case Extension.provider_catalog(server: runtime) do
                 {:ok, entries} = reply when map_size(entries) == expected_actions -> reply
                 _ -> nil
               end
             end)

    %{runtime: runtime, gateway: gateway, root: root}
  end

  test "a configured agent uses two granted declarations and an existing native tool" do
    {read_ref, read_entry} = entry(@read)
    {write_ref, write_entry} = entry(@write)
    assert read_entry.module == write_entry.module
    assert read_entry.module == ExternalAction
    refute read_entry.name == write_entry.name
    model = "gpt-4.1-mini"

    {_server, endpoint} =
      OpenAIStub.start!(
        fn _conn, body ->
          case MultiAgentOpenAIStub.tool_results(body) do
            [] ->
              names = body |> Jason.decode!() |> Map.fetch!("tools") |> Enum.map(& &1["name"])
              assert Increment.name() in names
              assert read_entry.name in names
              assert write_entry.name in names

              {200,
               MultiAgentOpenAIStub.tool_calls_sse(
                 [
                   {read_entry.name, %{}, "paired_read", "fc_read"},
                   {write_entry.name, %{"enabled" => false, "count" => 0}, "paired_write",
                    "fc_write"}
                 ],
                 model
               )}

            results ->
              results = inspect(results)
              assert results =~ "writes"
              assert results =~ "false"
              assert results =~ "count"
              {200, MultiAgentOpenAIStub.text_sse("Done.", model)}
          end
        end,
        self()
      )

    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: endpoint, api_key: "test-key"})

    agent =
      scheduling_agent_fixture(["basic.increment", read_ref, write_ref], %{
        credential_id: credential.id,
        model: model,
        model_max_context_tokens: 32_000
      })

    actor = scheduling_actor(agent)
    server_id = "paired-provider-#{agent.id}"
    on_exit(fn -> ServerManager.stop_server(agent, server_id) end)
    assert {:ok, server} = ServerManager.ensure_server(agent, server_id, nil, actor: actor)
    assert {:ok, request} = Factory.ask_with_config(server, "Run both granted Actions", agent)
    assert {:ok, "Done."} = Factory.await(request, timeout: 10_000)

    assert %{"writes" => 1, "source" => 2} = run_workflow(@read, %{})
  end

  test "a persisted workflow can read via a nested native request and create a real Oban callback" do
    assert %{"source" => 2, "workflow_step_index" => 0} =
             run_workflow(@read, %{"nested" => true})

    scheduled_at =
      DateTime.utc_now(:second) |> DateTime.add(10) |> DateTime.to_iso8601()

    assert %{"job_id" => job_id} =
             run_workflow(@schedule, %{
               "schedule_id" => "paired-status",
               "scheduled_at" => scheduled_at
             })

    job = Repo.get!(Oban.Job, job_id)
    assert job.meta["provider_owner"] == "gateway"
    assert job.max_attempts == 1
    assert "enc:" <> _ = job.args["encrypted_params"]
    refute Map.has_key?(job.args, "params")

    assert {:snooze, seconds} = Worker.perform(job)
    assert seconds > 0

    job = Ecto.Changeset.change(job, scheduled_at: DateTime.utc_now()) |> Repo.update!()
    assert {:ok, %{"source" => 3, "ok" => true}} = Worker.perform(job)
    assert {:cancel, {:error, :provider_schedule_already_claimed}} = Worker.perform(job)
  end

  test "an imported workflow preserves and displays an exact external Action reference", ctx do
    {reference, _entry} = entry(@read)
    user = super_admin_fixture(%{must_change_password: false})
    actor = %{kind: :bo_user, subject: Integer.to_string(user.id), user_id: user.id}
    node = %{"name" => "Provider read", "type" => "action", "index" => 0, "module" => reference}

    assert {:ok, workflow} =
             Workflows.import_workflow(%{
               "name" => "Imported provider read",
               "nodes" => [node],
               "edges" => []
             })

    exported = workflow |> Workflows.export_workflow() |> Jason.encode!() |> Jason.decode!()
    assert [%{"module" => ^reference}] = exported["nodes"]

    assert {:ok, reimported} =
             Workflows.import_workflow(%{exported | "name" => "Reimported provider read"})

    conn =
      init_test_session(ctx.conn, %{user_id: user.id, bo_session_nonce: user.bo_session_nonce})

    assert {:ok, _view, html} = live(conn, "/bo/workflows/#{reimported.id}")
    assert html =~ "Provider read"

    assert {:ok, run} = Workflows.create_run(reimported, Event.new(%{}, :engine, actor: actor))
    assert [%{"module" => ^reference}] = run.steps_snapshot["nodes"]
    assert {:ok, %{status: "completed"}} = Workflows.start_run(run)

    assert %{results: %{"source" => 2, "workflow_step_index" => 0}} =
             Workflows.get_step_run_by_name(run.id, "Provider read")

    assert :receipted = await(fn -> receipted(ctx.runtime, 1) end)
  end

  test "Agent and Skill editor grants reach an imported RunAgent step", ctx do
    {reference, entry} = entry(@read)
    {direct_reference, direct_entry} = entry(@write)
    user = super_admin_fixture(%{must_change_password: false})
    actor = %{kind: :bo_user, subject: Integer.to_string(user.id), user_id: user.id}

    conn =
      init_test_session(ctx.conn, %{user_id: user.id, bo_session_nonce: user.bo_session_nonce})

    model = "gpt-4.1-mini"
    test_pid = self()

    {_stub, endpoint} =
      OpenAIStub.start!(
        fn _conn, body ->
          case MultiAgentOpenAIStub.tool_results(body) do
            [] ->
              names = body |> Jason.decode!() |> Map.fetch!("tools") |> Enum.map(& &1["name"])
              send(test_pid, {:nested_tools, names})

              if entry.name in names do
                {200,
                 MultiAgentOpenAIStub.tool_calls_sse(
                   [{entry.name, %{}, "nested", "fc_nested"}],
                   model
                 )}
              else
                {200, MultiAgentOpenAIStub.text_sse("No grant.", model)}
              end

            results ->
              send(test_pid, {:nested_results, results})
              {200, MultiAgentOpenAIStub.text_sse("Done.", model)}
          end
        end,
        self()
      )

    assert {:ok, skill_editor, _} = live(conn, "/bo/skills")
    render_click(skill_editor, "new_skill", %{})
    render_click(skill_editor, "open_tools_picker", %{})
    render_change(skill_editor, "add_tool_from_picker", %{"tool_key" => reference})

    skill_editor
    |> form("#skill-form",
      skill: %{name: "provider-reader", description: "Read a status", body: "Read test status"}
    )
    |> render_submit()

    assert %{provided_tool_keys: [^reference]} =
             skill =
             Skills.get_active_skill_by_name("provider-reader")

    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: endpoint, api_key: "test-key"})

    agent =
      scheduling_agent_fixture([], %{
        credential_id: credential.id,
        model: model,
        model_max_context_tokens: 32_000
      })

    assert {:ok, agent_editor, _} = live(conn, "/bo/agents")
    render_click(agent_editor, "select_agent", %{"id" => "#{agent.id}"})
    render_click(agent_editor, "open_tools_picker", %{})
    render_change(agent_editor, "add_tool_from_picker", %{"tool_key" => direct_reference})
    render_click(agent_editor, "open_skills_picker", %{})
    render_change(agent_editor, "add_skill_from_picker", %{"skill_id" => "#{skill.id}"})
    agent_editor |> form("#configured-agent-form") |> render_submit()

    agent = Zaq.Agent.get_agent!(agent.id)
    assert agent.enabled_skill_ids == [skill.id]
    assert direct_reference in agent.enabled_tool_keys
    refute reference in agent.enabled_tool_keys

    assert {:ok, workflow} =
             Workflows.import_workflow(%{
               "name" => "Imported nested provider read",
               "nodes" => [
                 %{
                   "name" => "nested",
                   "type" => "action",
                   "index" => 0,
                   "module" => inspect(RunAgent),
                   "params" => %{"agent_id" => agent.id, "input" => "Read a status"}
                 }
               ],
               "edges" => []
             })

    run_workflow = fn ->
      assert {:ok, run} = Workflows.create_run(workflow, Event.new(%{}, :engine, actor: actor))

      on_exit(fn ->
        ServerManager.stop_server(agent, "#{agent.name}:workflow:run:#{run.id}:step:0")
      end)

      assert {:ok, %{status: "completed"}} = Workflows.start_run(run)
    end

    run_workflow.()
    assert_receive {:nested_tools, names}, 2_000
    assert entry.name in names
    assert direct_entry.name in names

    assert_receive {:nested_results, [%{output: %{"result" => %{"source" => 1, "writes" => 0}}}]},
                   2_000

    assert :receipted = await(fn -> receipted(ctx.runtime, 1) end)

    assert {:ok, _} = Skills.update_skill(skill, %{active: false})
    run_workflow.()
    assert_receive {:nested_tools, names}, 2_000
    refute entry.name in names
    assert direct_entry.name in names
    refute_receive {:nested_results, _}
    assert :receipted = receipted(ctx.runtime, 1)
  end

  test "withdrawal disables saved targets; re-advertisement and handover preserve their contracts",
       %{gateway: gateway, runtime: runtime} do
    {reference, _entry} = entry(@read)
    generation = :sys.get_state(runtime).generation

    assert Rust.toggle_providers(gateway)
    assert {:ok, %{}} = await(fn -> empty_catalog(runtime) end)
    assert {:error, _} = ActionContract.resolve(reference, :stored)

    assert Rust.toggle_providers(gateway)
    assert {:ok, ^reference, _} = await(fn -> stored_entry(reference) end)
    assert Rust.rotate_providers(gateway)

    assert {:ok, ^reference, _} =
             await(fn ->
               state = :sys.get_state(runtime)

               if state.generation != generation and is_nil(state.alternate),
                 do: stored_entry(reference)
             end)

    assert %{"ok" => true, "writes" => 0} = run_workflow(@read, %{})
  end

  @tag :gateway_permissions
  test "a configured agent receives a missing grant in the next model turn", %{runtime: runtime} do
    {reference, export} = entry("gateway.reports.run_export")
    assert {:ok, _} = PeoplePermissions.grant_external(:everyone, "gateway.reports.read")
    {:ok, person} = People.create_person(%{full_name: "Report reader"})
    model = "gpt-4.1-mini"
    parent = self()

    {_server, endpoint} =
      OpenAIStub.start!(
        fn _conn, body ->
          case MultiAgentOpenAIStub.tool_results(body) do
            [] ->
              {200,
               MultiAgentOpenAIStub.tool_calls_sse(
                 [{export.name, %{}, "denied_export", "fc_denied_export"}],
                 model
               )}

            results ->
              send(parent, {:model_tool_results, results})
              {200, MultiAgentOpenAIStub.text_sse("Done.", model)}
          end
        end,
        parent
      )

    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: endpoint, api_key: "test-key"})

    agent =
      scheduling_agent_fixture([reference], %{
        credential_id: credential.id,
        model: model,
        model_max_context_tokens: 32_000
      })

    actor = %{person: %{id: person.id}, configured_agent_id: agent.id}
    server_id = "paired-denial-#{agent.id}"
    on_exit(fn -> ServerManager.stop_server(agent, server_id) end)
    assert {:ok, server} = ServerManager.ensure_server(agent, server_id, nil, actor: actor)

    writer = :sys.get_state(runtime).writer.pid
    :erlang.trace(writer, true, [:receive])
    assert {:ok, request} = Factory.ask_with_config(server, "Export reports", agent)
    assert {:ok, "Done."} = Factory.await(request, timeout: 10_000)

    assert_received {:model_tool_results,
                     [
                       %{
                         call_id: "denied_export",
                         output: %{
                           "ok" => false,
                           "error" => %{
                             "type" => "execution_error",
                             "retryable?" => false,
                             "message" => message,
                             "details" => %{
                               "type" => "permission_denied",
                               "missing_permissions" => [
                                 %{"key" => "gateway.reports.export", "label" => "Export reports"}
                               ]
                             }
                           }
                         }
                       }
                     ]}

    assert message =~ "administrator"

    refute_received {:trace, ^writer, :receive,
                     {:write, %{payload: {:provider_action_request, _}}}}

    assert {:ok, _} = PeoplePermissions.grant_external(:everyone, "gateway.reports.export")
    assert {:ok, %{"export" => 1}} = ActionContract.execute(export, %{}, %{actor: actor})
  end

  @tag :gateway_permissions
  test "ZAQ grants govern protected Execute across real Gateway catalog changes", ctx do
    %{runtime: runtime, gateway: gateway} = ctx
    read = "gateway.reports.read"
    export = "gateway.reports.export"
    list = "gateway.reports.list"
    {read_ref, read_action} = entry(list)
    {export_ref, export_action} = entry("gateway.reports.run_export")
    {control_ref, control} = entry("gateway.reports.control")
    agent = scheduling_agent_fixture([read_ref, export_ref, control_ref])
    {:ok, team} = People.create_team(%{name: "Report export"})
    {:ok, person} = People.create_person(%{full_name: "Report reader", team_ids: [team.id]})
    context = %{actor: %{person: %{id: person.id}, configured_agent_id: agent.id}}
    run = fn action -> ActionContract.execute(action, %{}, context) end
    writer = :sys.get_state(runtime).writer.pid
    :erlang.trace(writer, true, [:receive])

    assert {:error, _} = run.(read_action)

    refute_received {:trace, ^writer, :receive,
                     {:write, %{payload: {:provider_action_request, _}}}}

    assert {:ok, _} = PeoplePermissions.grant_external(:everyone, read)
    assert {:ok, %{"list" => 1}} = run.(read_action)
    assert {:error, _} = run.(export_action)
    assert {:ok, %{"export" => 0}} = run.(control)
    assert {:ok, grant} = PeoplePermissions.grant_external({:team, team.id}, export)
    assert {:ok, %{"export" => 1}} = run.(export_action)

    generation = :sys.get_state(runtime).generation
    assert Rust.rotate_providers(gateway)

    await_permission_snapshot(runtime, fn _ ->
      state = :sys.get_state(runtime)
      state.generation != generation and is_nil(state.alternate)
    end)

    assert grant in PeoplePermissions.list_external_grants()
    assert {:ok, %{"export" => 2}} = run.(export_action)

    assert Rust.advance_provider_permissions(gateway)

    await_permission_snapshot(runtime, fn snapshot ->
      snapshot.permissions[read].label == "Read reports (updated)"
    end)

    assert grant in PeoplePermissions.list_external_grants()

    assert Rust.advance_provider_permissions(gateway)
    await_permission_snapshot(runtime, &(length(&1.entries[list].required_permissions) == 2))
    assert {:ok, 1} = PeoplePermissions.revoke_external({:team, team.id}, export)
    assert {:error, _} = run.(read_action)
    assert {:ok, %{"list" => 1}} = run.(control)

    assert Rust.advance_provider_permissions(gateway)
    await_permission_snapshot(runtime, &(&1.entries[list].required_permissions == []))
    assert {:ok, 1} = PeoplePermissions.revoke_external(:everyone, read)
    assert {:ok, %{"list" => 2}} = run.(read_action)

    assert {:ok, old_grant} = PeoplePermissions.grant_external({:team, team.id}, export)
    assert Rust.advance_provider_permissions(gateway)
    await_permission_snapshot(runtime, &(not &1.permissions[export].available))
    assert old_grant in PeoplePermissions.list_external_grants()
    assert Rust.advance_provider_permissions(gateway)
    await_permission_snapshot(runtime, &(not Map.has_key?(&1.permissions, export)))
    refute old_grant in PeoplePermissions.list_external_grants()
    assert Rust.advance_provider_permissions(gateway)
    await_rust_stage(gateway, "Invalid")
    assert Rust.advance_provider_permissions(gateway)
    await_permission_snapshot(runtime, &Map.has_key?(&1.permissions, export))
    assert {:error, _} = run.(export_action)
    assert {:ok, %{"export" => 2}} = run.(control)
  end

  defp await_rust_stage(gateway, stage) do
    receive do
      {:gateway_binary_output, ^gateway, bytes} ->
        unless bytes =~ "Permission fixture stage: #{stage}", do: await_rust_stage(gateway, stage)
    after
      2_000 -> flunk("Gateway fixture did not report #{stage}")
    end
  end

  defp await_permission_snapshot(runtime, expected?) do
    await(fn ->
      with {:ok, snapshot} <- Extension.provider_permission_snapshot(server: runtime),
           true <- expected?.(snapshot) do
        snapshot
      else
        _ -> nil
      end
    end)
  end

  test "a replacement Gateway schedule fences the previously picked-up job" do
    arguments = %{
      "scheduled_at" => DateTime.utc_now(:second) |> DateTime.add(30) |> DateTime.to_iso8601(),
      "schedule_id" => "paired-replacement"
    }

    assert %{"job_id" => first_id} = run_workflow(@schedule, arguments)

    previous =
      Repo.get!(Oban.Job, first_id)
      |> Ecto.Changeset.change(state: "available", scheduled_at: DateTime.utc_now())
      |> Repo.update!()

    assert %{"job_id" => next_id} = run_workflow(@schedule, arguments)
    refute next_id == first_id
    assert {:cancel, {:error, :provider_schedule_superseded}} = Worker.perform(previous)
  end

  test "a handler failure leaves the exchange available for an independent authorized read" do
    {reference, action} = entry(@read)
    agent = scheduling_agent_fixture([reference])
    context = %{actor: scheduling_actor(agent)}

    assert {:error, _} = ActionContract.execute(action, %{"fail" => true}, context)

    assert {:ok, %{"ok" => true, "writes" => 0, "source" => 1}} =
             ActionContract.execute(action, %{}, context)
  end

  test "a BO view authorizes a single write and a separate table read", ctx do
    {actor, scope, trigger, table} = open_bound_view(ctx)

    assert {:ok, %{binding_effect: :table, rows: [[0]], has_next?: false}} =
             table_read(ctx, actor, scope, table)

    other_scope = %{actor | ui_session: Ecto.UUID.generate()}
    assert {:error, :stale} = submit(ctx, other_scope, scope, trigger)

    assert {:ok, %{binding_effect: :applied, refresh: [^table]}} =
             submit(ctx, actor, scope, trigger)

    assert {:error, :stale} = submit(ctx, actor, scope, trigger)

    assert {:ok, %{binding_effect: :table, rows: [[1]], has_next?: false}} =
             table_read(ctx, actor, scope, table)

    assert :receipted = await(fn -> receipted(ctx.runtime, 3) end)
  end

  test "invalid provider output cannot replace a bound table", ctx do
    {actor, scope, _trigger, table} = open_bound_view(ctx)
    File.write!(Path.join(ctx.root, "invalid-read-output"), "")
    assert {:error, _} = table_read(ctx, actor, scope, table)
    refute File.exists?(Path.join(ctx.root, "invalid-read-output"))

    assert {:ok, %{binding_effect: :table, rows: [[0]]}} =
             table_read(ctx, actor, scope, table)
  end

  test "a lost terminal write is not replayed and a fresh authorized read reconciles it", ctx do
    {actor, scope, trigger, _table} = open_bound_view(ctx)
    marker = Path.join(ctx.root, "write-committed")
    File.write!(Path.join(ctx.root, "hold-next-write"), "")

    pending = Task.async(fn -> submit(ctx, actor, scope, trigger) end)
    assert :committed = await(fn -> if File.exists?(marker), do: :committed end)

    state = :sys.get_state(ctx.runtime)
    Process.exit(state.reader.pid, :kill)
    assert {:error, :outcome_unknown} = Task.await(pending, 5_000)
    File.rm!(marker)

    assert :reconnected =
             await(fn ->
               next = :sys.get_state(ctx.runtime)

               if next.generation != state.generation and next.phase == :ready and
                    ready_ui_catalog(ctx.runtime),
                  do: :reconnected
             end)

    assert {:error, :stale} = submit(ctx, actor, scope, trigger)
    {actor, scope, _trigger, table} = open_bound_view(ctx)

    assert {:ok, %{binding_effect: :table, rows: [[1]]}} =
             table_read(ctx, actor, scope, table)
  end

  test "a queued BO write is reauthorized before the writer can send it", ctx do
    {reader, read_scope, _trigger, table} = open_bound_view(ctx)
    {writer, write_scope, trigger, _table} = open_bound_view(ctx)
    writer_pid = :sys.get_state(ctx.runtime).writer.pid
    true = :erlang.suspend_process(writer_pid)

    {read_task, write_task} =
      try do
        read_task = Task.async(fn -> table_read(ctx, reader, read_scope, table) end)
        assert :writing = await(fn -> if :sys.get_state(ctx.runtime).writing, do: :writing end)

        write_task = Task.async(fn -> submit(ctx, writer, write_scope, trigger) end)

        assert :queued =
                 await(fn ->
                   next = :sys.get_state(ctx.runtime)
                   if :queue.len(next.provider.waiting) == 1, do: :queued
                 end)

        revoke_bo(writer)
        {read_task, write_task}
      after
        :erlang.resume_process(writer_pid)
      end

    assert {:ok, %{rows: [[0]]}} = Task.await(read_task)
    assert {:error, :unauthorized} = Task.await(write_task)
    assert {:ok, %{rows: [[0]]}} = table_read(ctx, reader, read_scope, table)
  end

  test "revoked BO identity receives no result after an admitted write", ctx do
    {actor, scope, trigger, _table} = open_bound_view(ctx)
    File.write!(Path.join(ctx.root, "hold-next-write"), "")
    marker = Path.join(ctx.root, "write-committed")
    pending = Task.async(fn -> submit(ctx, actor, scope, trigger) end)
    assert :committed = await(fn -> if File.exists?(marker), do: :committed end)

    revoke_bo(actor)
    File.rm!(marker)
    assert {:error, :unauthorized} = Task.await(pending)

    {reader, read_scope, _trigger, table} = open_bound_view(ctx)
    assert {:ok, %{rows: [[1]]}} = table_read(ctx, reader, read_scope, table)
  end

  test "the native BO host keeps a confirmed receipt when its table refresh fails", ctx do
    assert {:ok, _, _} = await(fn -> ready_ui_catalog(ctx.runtime) end)
    user = super_admin_fixture(%{must_change_password: false})

    conn =
      init_test_session(ctx.conn, %{user_id: user.id, bo_session_nonce: user.bo_session_nonce})

    assert {:ok, view, _html} =
             live(conn, "/bo/extensions/gateway.provider_fixture/provider-fixture")

    assert :rendered =
             await(fn ->
               if has_element?(view, "#extension-page-content tbody td", "0"), do: :rendered
             end)

    File.write!(Path.join(ctx.root, "invalid-read-output"), "")

    view
    |> form("#extension-page-content form", %{
      "provider_action_fields" => %{"1" => "false", "2" => "0"}
    })
    |> put_submitter("#extension-page-content button[name=control]")
    |> render_submit()

    assert :failed_refresh =
             await(fn ->
               if has_element?(view, "#extension-page-content", "Could not load rows."),
                 do: :failed_refresh
             end)

    assert has_element?(view, "#extension-page-content", "Changes applied.")
    assert has_element?(view, "#extension-page-content button[name=control][disabled]")
    view |> element("#extension-page-content button", "Retry read") |> render_click()

    assert :rendered =
             await(fn ->
               if has_element?(view, "#extension-page-content tbody td", "1"), do: :rendered
             end)

    assert has_element?(view, "#extension-page-content", "Changes applied.")
    assert :receipted = await(fn -> receipted(ctx.runtime, 4) end)
  end

  describe "validation.v1" do
    @describetag :validation_pair
    @large_count "Enter a fixture count of zero or more. This message is deliberately long enough to exercise the negotiated feedback envelope. Correct the Count input and submit the form again. The rejected request did not dispatch the Action or change the write count."
    @large_enabled "Turn off Enabled while correcting a negative fixture count. This deliberately long message tests that the host displays both supplied messages beside their own inputs without shortening them or guessing which control should receive the error."

    test "only the submitting session can correct once on the fresh bound scope", ctx do
      {actor, scope, trigger, table} = open_bound_view(ctx)

      assert {:ok, %{effect: {:replacement, %{instance: fresh}}, fields: fields}} =
               submit(ctx, actor, scope, trigger, -1)

      assert fresh != scope
      assert Enum.sort(Enum.map(fields, & &1.binding_id)) == ~w(fixture_count fixture_enabled)
      assert {:error, :stale} = submit(ctx, actor, scope, trigger)
      other = %{actor | ui_session: Ecto.UUID.generate()}
      assert {:error, :stale} = submit(ctx, other, fresh, trigger)
      assert {:ok, %{rows: [[0]]}} = table_read(ctx, actor, fresh, table)
      assert {:ok, %{binding_effect: :applied}} = submit(ctx, actor, fresh, trigger)
      assert {:error, :stale} = submit(ctx, actor, fresh, trigger)
      assert {:ok, %{rows: [[1]]}} = table_read(ctx, actor, fresh, table)
      assert :receipted = await(fn -> receipted(ctx.runtime, 4) end)
    end

    test "native fields and renamed Action arguments recover on one managed connection", ctx do
      assert {:ok, _, _} = await(fn -> ready_ui_catalog(ctx.runtime) end)
      state = :sys.get_state(ctx.runtime)
      assert state.ui.bindings?
      commits = Path.join(ctx.root, "native-commits")
      refute File.exists?(commits)
      user = super_admin_fixture(%{must_change_password: false})

      conn =
        init_test_session(ctx.conn, %{user_id: user.id, bo_session_nonce: user.bo_session_nonce})

      assert {:ok, native, _} =
               live(conn, "/bo/extensions/gateway.provider_fixture/provider-fixture-native")

      assert :ready =
               await(fn ->
                 if has_element?(native, "#extension-page-content input[type=password]"),
                   do: :ready
               end)

      submit_fixture(native, %{
        "fields" => %{"1" => "  ", "2" => "-2"},
        "protected_secret" => %{"3" => "native-marker"}
      })

      assert :rejected =
               await(fn ->
                 if has_element?(native, "#extension-page-content .zaq-field-error"),
                   do: :rejected
               end)

      assert has_element?(
               native,
               "#extension-page-content input[type=text] + .zaq-field-error",
               "Enter a label for the native fixture."
             )

      assert has_element?(
               native,
               "#extension-page-content input[type=number][value='-2'] + .zaq-field-error",
               "Enter a native fixture amount of one or more."
             )

      refute render(native) =~ "native-marker"
      assert_correction_ready(native)
      refute File.exists?(commits)

      submit_fixture(native, %{
        "fields" => %{"1" => "Corrected", "2" => "1"},
        "protected_secret" => %{"3" => "changed"}
      })

      assert :applied =
               await(fn ->
                 if has_element?(native, "#extension-page-content", "Changes applied."),
                   do: :applied
               end)

      assert has_element?(native, "#extension-page-content button[name=control][disabled]")
      refute has_element?(native, "#extension-page-content .zaq-field-error")
      assert File.read!(commits) == "1"

      assert {:ok, bound, _} =
               live(conn, "/bo/extensions/gateway.provider_fixture/provider-fixture")

      assert :ready =
               await(fn ->
                 if has_element?(bound, "#extension-page-content tbody td", "0"), do: :ready
               end)

      assert :receipted = await(fn -> receipted(ctx.runtime, 1) end)
      observe_failures(ctx.runtime)
      assert byte_size(@large_count) == 252
      assert byte_size(@large_enabled) == 242

      for {value, sequence, count_error, enabled_error} <- [
            {"-1", 2, "Enter a fixture count of zero or more.",
             "Turn off Enabled while correcting a negative fixture count."},
            {"-512", 3, @large_count, @large_enabled}
          ] do
        submit_fixture(bound, %{"provider_action_fields" => %{"1" => "true", "2" => value}})
        render_async(bound, 2_000)
        assert_receive {:rejection, ^sequence, :INVALID_ARGUMENT, false, 2, bytes}, 2_000
        assert bytes <= min(16_384, state.provider.limits.max_reply_envelope_bytes)
        assert bytes > 512 == (value == "-512")

        IO.puts(
          "Validation fixture: sequence=#{sequence} GatewayEnvelope=#{bytes} bytes, issues=2, effects=false"
        )

        assert has_element?(
                 bound,
                 "#extension-page-content input[type=number][value='#{value}'] + .zaq-field-error",
                 count_error
               )

        assert has_element?(
                 bound,
                 "#extension-page-content label + .zaq-field-error",
                 enabled_error
               )

        assert has_element?(bound, "#extension-page-content input[type=checkbox][checked]")
        assert has_element?(bound, "#extension-page-content tbody td", "0")
        assert_correction_ready(bound)
        assert :receipted = receipted(ctx.runtime, sequence)
      end

      submit_fixture(bound, %{"provider_action_fields" => %{"1" => "false", "2" => "0"}})
      assert :receipted = await(fn -> receipted(ctx.runtime, 5) end)
      render_async(bound, 2_000)
      assert has_element?(bound, "#extension-page-content tbody td", "1")
      assert has_element?(bound, "#extension-page-content", "Changes applied.")
      assert has_element?(bound, "#extension-page-content button[name=control][disabled]")
      refute has_element?(bound, "#extension-page-content .zaq-field-error")
      assert :sys.get_state(ctx.runtime).generation == state.generation
      assert File.read!(commits) == "1"
      assert ProviderExchange.usage(:sys.get_state(ctx.runtime).provider) == {0, 0, 0}

      IO.puts(
        "Validation fixture: native commits=0/1, bound writes=0/1, settled replies=5, outstanding credits=0"
      )
    end
  end

  defp observe_failures(runtime) do
    hook = fn owner, event, _state ->
      case event do
        {:in,
         {:"$gen_call", _,
          {:provider_frame, _,
           %{
             payload:
               {:provider_action_reply, %{sequence: sequence, outcome: {:failure, failure}}}
           }, _, bytes}}} ->
          send(
            owner,
            {:rejection, sequence, failure.code, failure.effects_may_have_occurred,
             length(failure.argument_issues), bytes}
          )

        _ ->
          :ok
      end

      owner
    end

    :ok = :sys.install(runtime, {make_ref(), hook, self()})
  end

  defp submit_fixture(view, params) do
    view
    |> form("#extension-page-content form", params)
    |> put_submitter("#extension-page-content button[name=control]")
    |> render_submit()
  end

  defp assert_correction_ready(view) do
    refute has_element?(view, "#extension-page-content button[name=control][disabled]")
    refute has_element?(view, "#extension-page-content", "The change was not submitted.")

    refute has_element?(
             view,
             "#extension-page-content",
             "Gateway content is temporarily unavailable."
           )
  end

  defp receipted(runtime, count) do
    state = :sys.get_state(runtime)

    if state.provider.sequence == count and not state.writing and
         ProviderExchange.settled?(state.provider),
       do: :receipted
  end

  defp revoke_bo(actor) do
    Zaq.Accounts.User
    |> Repo.get!(actor.user_id)
    |> Ecto.Changeset.change(must_change_password: true)
    |> Repo.update!()
  end

  defp open_bound_view(ctx) do
    assert {:ok, _, _} = await(fn -> ready_ui_catalog(ctx.runtime) end)

    user = super_admin_fixture(%{must_change_password: false})
    actor = Client.actor(user, Ecto.UUID.generate())

    target = %UiTarget{
      provider_id: "gateway.provider_fixture",
      destination: {:page_id, "provider-fixture"}
    }

    assert {:ok, %{instance: scope, view: view}} =
             Client.request(
               %{operation: :render, surface: :page, target: target},
               actor,
               ctx.runtime
             )

    assert %{triggers: triggers, tables: [table]} = view.action_bindings
    assert [{trigger, true}] = Map.to_list(triggers)
    assert is_nil(view.wire.action_bindings)
    {actor, scope, trigger, table}
  end

  defp ready_ui_catalog(runtime) do
    case Extension.ui_catalog(server: runtime) do
      {:ok, _, _} = result -> result
      _ -> nil
    end
  end

  defp table_read(ctx, actor, scope, table),
    do:
      Client.request(
        %{operation: :table, instance: scope, table: table, page: :first},
        actor,
        ctx.runtime
      )

  defp submit(ctx, actor, scope, trigger, count \\ 0) do
    values = %UiFormValues{
      fields: [
        %UiArgument{id: "fixture_enabled", value: %UiValue{value: {:boolean_value, count < 0}}},
        %UiArgument{id: "fixture_count", value: %UiValue{value: {:integer_value, count}}}
      ]
    }

    Client.request(
      %{
        operation: :interact,
        instance: scope,
        gesture: {:node, trigger},
        submission: {:values, values}
      },
      actor,
      ctx.runtime
    )
  end

  defp run_workflow(key, params) do
    {reference, _entry} = entry(key)
    user = super_admin_fixture(%{must_change_password: false})
    actor = %{kind: :bo_user, subject: Integer.to_string(user.id), user_id: user.id}

    assert {:ok, workflow} =
             Workflows.create_workflow(%{
               name: "Paired provider #{user.id}",
               status: "draft",
               nodes: [
                 %{
                   "name" => "provider",
                   "type" => "action",
                   "index" => 0,
                   "module" => reference,
                   "params" => params
                 }
               ],
               edges: []
             })

    assert {:ok, run} = Workflows.create_run(workflow, Event.new(%{}, :engine, actor: actor))
    assert {:ok, %{status: "completed"}} = Workflows.start_run(run)

    assert %{status: "completed", results: results} =
             Workflows.get_step_run_by_name(run.id, "provider")

    results
  end

  defp entry(key) do
    {:ok, reference, entry} = ActionContract.resolve(key, :registered)
    {reference, entry}
  end

  defp stored_entry(reference) do
    case ActionContract.resolve(reference, :stored) do
      {:ok, _, _} = result -> result
      _ -> nil
    end
  end

  defp empty_catalog(runtime) do
    case Extension.provider_catalog(server: runtime) do
      {:ok, entries} = result when map_size(entries) == 0 -> result
      _ -> nil
    end
  end

  defp await(fun, attempts \\ 300)
  defp await(_fun, 0), do: flunk("paired Gateway state did not settle")

  defp await(fun, attempts) do
    case fun.() do
      nil ->
        Process.sleep(25)
        await(fun, attempts - 1)

      result ->
        result
    end
  end
end
