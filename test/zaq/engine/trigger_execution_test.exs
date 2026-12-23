defmodule Zaq.Engine.TriggerExecutionTest do
  use Zaq.DataCase, async: false

  alias Zaq.Accounts.People
  alias Zaq.Engine.Api
  alias Zaq.Engine.{EventRegistry, TriggerNode, Workflows}
  alias Zaq.Engine.Workflows.Audit.History
  alias Zaq.Engine.Workflows.CronTriggerWorker
  alias Zaq.Engine.Workflows.ExecutionStore
  alias Zaq.Engine.Workflows.Step.Run, as: StepRun
  alias Zaq.Event
  alias Zaq.Identity.ExecutionActor
  alias Zaq.MapUtils
  alias Zaq.NodeRouter
  alias Zaq.Oban.DynamicCron
  alias Zaq.Permissions

  defmodule RunProbe do
    @moduledoc false
    use Jido.Action,
      name: "test_trigger_execution_probe",
      schema: [
        topic: [type: :string, required: true],
        report_payload: [type: :boolean, default: false]
      ],
      output_schema: [
        reported: [type: :boolean, required: true],
        payload: [type: {:map, :string, :any}]
      ]

    @behaviour Zaq.Engine.Workflows.Action

    @impl Zaq.Engine.Workflows.Action
    def on_success(result, _context), do: {:ok, result}

    @impl Zaq.Engine.Workflows.Action
    def on_failure(_error, _context), do: :ok

    @impl true
    def run(%{topic: topic} = params, %{workflow_execution: execution}) do
      run = ExecutionStore.get_run!(execution.store)
      Phoenix.PubSub.broadcast(Zaq.PubSub, topic, {:trigger_run, run})

      if params.report_payload do
        payload =
          run.source_event.assigns |> MapUtils.fetch_either(:input, "input") |> stringify()

        result = %{reported: true, payload: payload}
        Phoenix.PubSub.broadcast(Zaq.PubSub, topic, {:trigger_output, result})
        {:ok, result}
      else
        {:ok, %{reported: true}}
      end
    end

    defp stringify(payload), do: Map.new(payload, fn {key, value} -> {to_string(key), value} end)
  end

  setup tags do
    stub(Zaq.NodeRouterMock, :dispatch, fn event -> event end)
    topic = "trigger-probe:#{Ecto.UUID.generate()}"
    Phoenix.PubSub.subscribe(Zaq.PubSub, topic)

    {:ok, workflow} =
      Workflows.create_workflow(%{
        name: "Trigger execution probe",
        status: "active",
        nodes: [
          %{
            name: "probe",
            type: "action",
            module: inspect(RunProbe),
            params: %{topic: topic, report_payload: tags[:report_payload] == true},
            index: 0
          }
        ],
        edges: []
      })

    %{workflow: workflow, event_name: "engine:trigger.#{Ecto.UUID.generate()}"}
  end

  test "old triggers still produce persisted runs with database audit", ctx do
    attach(ctx)
    assert :ok = TriggerNode.fire(ctx.event_name, Event.new(%{}, :engine))
    assert_receive {:trigger_run, %{execution_reference: nil, audit_destination: "database"}}

    assert [%{status: "completed", audit_destination: "database"}] =
             Workflows.list_runs(ctx.workflow.id)
  end

  test "ephemeral event triggers execute without a database run", ctx do
    attach(ctx, %{execution_mode: :ephemeral})
    assert :ok = TriggerNode.fire(ctx.event_name, Event.new(%{}, :engine))
    assert_receive {:trigger_run, %{execution_reference: {_, _, _}, audit_destination: "none"}}
    assert Workflows.list_runs(ctx.workflow.id) == []
  end

  test "trusted overrides apply per field and can use the effective mode's default", ctx do
    attach(ctx, %{audit_destination: :none})
    event = Event.new(%{}, :engine, opts: [workflow_execution: [audit_destination: :database]])
    assert :ok = TriggerNode.fire(ctx.event_name, event)
    assert_receive {:trigger_run, %{execution_reference: nil, audit_destination: "database"}}

    event = Event.new(%{}, :engine, opts: [workflow_execution: [mode: :ephemeral]])
    assert :ok = TriggerNode.fire(ctx.event_name, event)
    assert_receive {:trigger_run, %{execution_reference: {_, _, _}, audit_destination: "none"}}
    assert length(Workflows.list_runs(ctx.workflow.id)) == 1
  end

  test "ignores payload, assigns and untrusted plain map options", ctx do
    attach(ctx)
    overrides = [workflow_execution: [mode: :ephemeral, audit_destination: :none]]
    request = %{"workflow_execution" => %{"mode" => "ephemeral"}, opts: overrides}

    event =
      Event.new(request, :engine,
        assigns: Map.new(overrides),
        opts: [mode: :ephemeral, audit_destination: :none]
      )

    assert :ok = TriggerNode.fire(ctx.event_name, event)
    assert_receive {:trigger_run, %{execution_reference: nil, audit_destination: "database"}}

    assert :ok =
             TriggerNode.fire(ctx.event_name, Map.put(Map.from_struct(event), :opts, overrides))

    assert_receive {:trigger_run, %{execution_reference: nil, audit_destination: "database"}}
  end

  test "a trusted mode-only override keeps the trigger's explicit database audit", ctx do
    attach(ctx, %{audit_destination: :database})
    event = Event.new(%{}, :engine, opts: [workflow_execution: [mode: :ephemeral]])

    assert :ok = TriggerNode.fire(ctx.event_name, event)

    assert_receive {:trigger_run,
                    %{id: run_id, execution_reference: {_, _, _}, audit_destination: "database"}}

    entries = History.list(run_id, ctx.workflow.id)
    assert %{changes: [%{"kind" => "run", "status" => "completed"}]} = List.last(entries)
    assert Workflows.list_runs(ctx.workflow.id) == []
  end

  test "invalid or malformed overrides do not start a run", ctx do
    attach(ctx, %{audit_destination: :database})

    for opts <- [[mode: "ephemeral"], %{mode: :ephemeral}, [config: :bad]] do
      event = Event.new(%{}, :engine, opts: [workflow_execution: opts])
      assert :ok = TriggerNode.fire(ctx.event_name, event)
    end

    assert Workflows.list_runs(ctx.workflow.id) == []
    refute_received {:trigger_run, _}
  end

  for type <- ["event", "cron"],
      {mode, inherited} <- [persisted: :database, ephemeral: :none],
      {destination, expected_audit} <- [{nil, inherited}, {:database, :database}, {:none, :none}] do
    @tag report_payload: true
    test "#{type} trigger runs once with #{mode} execution and #{inspect(destination)} audit",
         ctx do
      type = unquote(type)
      mode = unquote(mode)
      destination = unquote(destination)
      expected_audit = unquote(expected_audit)

      trigger =
        attach(ctx, %{
          trigger_type: type,
          cron_schedule: if(type == "cron", do: "* * * * *"),
          execution_mode: mode,
          audit_destination: destination
        })

      incoming = fire_trigger(trigger, ctx.event_name)
      assert_received {:trigger_run, run}
      refute_received {:trigger_run, _}
      assert run.source_event.trace_id == incoming.trace_id
      assert {:ok, identity} = ExecutionActor.identity(incoming.actor)
      assert {:ok, ^identity} = ExecutionActor.identity(run.source_event.actor)
      assigns = run.source_event.assigns
      assert Map.get(assigns, :skip_permissions, assigns["skip_permissions"]) == (type == "cron")
      assert run.audit_destination == to_string(expected_audit)
      assert_received {:trigger_output, %{reported: true, payload: payload}}
      assert payload == Map.new(incoming.request, fn {key, value} -> {to_string(key), value} end)
      refute_received {:trigger_output, _}

      assert_retention(mode, expected_audit, run, ctx.workflow, payload)
    end
  end

  test "cron uses each matching trigger's current settings and preserves source metadata", ctx do
    cron = attach(ctx, %{trigger_type: "cron", cron_schedule: "0 * * * *"})
    assert {:ok, _trigger} = Workflows.update_trigger(cron, %{execution_mode: :ephemeral})
    attach(ctx, %{audit_destination: :none})
    event_name = ctx.event_name

    stub(Zaq.NodeRouterMock, :dispatch, fn
      %Event{name: ^event_name} = event ->
        assert :ok = TriggerNode.fire(event_name, event)
        send(self(), {:cron_trace, event.trace_id})
        event

      event ->
        event
    end)

    assert :ok = CronTriggerWorker.perform(%Oban.Job{args: %{"trigger_id" => cron.id}})
    assert_receive {:cron_trace, trace_id}

    assert_receive {:trigger_run,
                    %{execution_reference: {_, _, _}, audit_destination: "none"} = run}

    assert run.source_event.trace_id == trace_id
    assert run.source_event.actor == %{kind: :system, subject: "cron_trigger:#{cron.id}"}
    assert run.source_event.assigns.skip_permissions
    assert_receive {:trigger_run, %{execution_reference: nil, audit_destination: "none"}}

    assert [%{status: "completed", audit_destination: "none"}] =
             Workflows.list_runs(ctx.workflow.id)
  end

  test "a due schedule runs through Oban and the event registry with each trigger's own settings",
       ctx do
    test_pid = self()

    registry =
      start_supervised!(
        {EventRegistry,
         trigger_event_names_fn: fn -> [] end,
         trigger_node_fn: fn key, event ->
           :ok = TriggerNode.fire(key, event)
           send(test_pid, {:scheduled_dispatch_finished, key, event})
         end}
      )

    allow(Zaq.NodeRouterMock, self(), registry)
    stub(Zaq.NodeRouterMock, :dispatch, &NodeRouter.dispatch/1)

    cron =
      attach(ctx, %{
        trigger_type: "cron",
        cron_schedule: "* * * * *",
        execution_mode: :ephemeral,
        audit_destination: :database
      })

    attach(ctx, %{audit_destination: :none})
    assert EventRegistry.list_events()[ctx.event_name]

    oban_name = :release_a_trigger_scheduler
    queue = :release_a_workflow_cron

    start_supervised!(
      {Oban,
       Keyword.merge(Application.fetch_env!(:zaq, Oban),
         name: oban_name,
         plugins: [],
         queues: [],
         testing: :disabled,
         peer: {Oban.Peers.Isolated, leader?: true}
       )}
    )

    scheduler =
      start_supervised!(
        {DynamicCron,
         conf: Oban.config(oban_name),
         crontab: [
           {cron.cron_schedule, CronTriggerWorker, args: %{trigger_id: cron.id}, queue: queue}
         ]},
        id: :release_a_trigger_cron
      )

    send(scheduler, :evaluate)
    _ = :sys.get_state(scheduler)

    assert %{success: 1, failure: 0} = Oban.drain_queue(oban_name, queue: queue)

    event_name = ctx.event_name
    assert_receive {:scheduled_dispatch_finished, ^event_name, event}, 5_000
    assert event.actor == %{kind: :system, subject: "cron_trigger:#{cron.id}"}

    assert_received {:trigger_run,
                     %{execution_reference: nil, audit_destination: "none"} = durable}

    assert_received {:trigger_run,
                     %{execution_reference: {_, _, _}, audit_destination: "database"} = volatile}

    refute_received {:trigger_run, _}
    assert durable.source_event.trace_id == event.trace_id
    assert volatile.source_event.trace_id == event.trace_id
    assert [%{id: id, status: "completed"}] = Workflows.list_runs(ctx.workflow.id)
    assert id == durable.id
    assert {:ok, workflow_id} = History.workflow_id(volatile.id)
    assert workflow_id == ctx.workflow.id
  end

  test "disabling or deleting one trigger keeps the shared event enabled", ctx do
    start_supervised!({EventRegistry, trigger_event_names_fn: fn -> [] end})
    first = attach(ctx)
    second = attach(ctx)

    assert {:ok, _trigger} = Workflows.update_trigger(first, %{enabled: false})
    assert EventRegistry.list_events()[ctx.event_name]
    assert [{trigger, workflow}] = Workflows.list_trigger_workflows(ctx.event_name)
    assert trigger.id == second.id
    assert workflow.id == ctx.workflow.id

    assert {:ok, _trigger} = Workflows.delete_trigger(second)
    assert EventRegistry.list_events()[ctx.event_name] == false
  end

  defp attach(ctx, attrs \\ %{}) do
    {:ok, trigger} = Workflows.create_trigger(Map.put(attrs, :event_name, ctx.event_name))
    assert {:ok, _link} = Workflows.assign_workflow_to_trigger(trigger, ctx.workflow)
    trigger
  end

  defp fire_trigger(%{trigger_type: "event"}, event_name) do
    event = Event.new(%{input_id: Ecto.UUID.generate()}, :engine, actor: %{person: %{id: 42}})
    assert :ok = TriggerNode.fire(event_name, event)
    event
  end

  defp fire_trigger(%{trigger_type: "cron"} = trigger, event_name) do
    stub(Zaq.NodeRouterMock, :dispatch, fn
      %Event{name: ^event_name} = event ->
        send(self(), {:cron_dispatch, event})
        assert :ok = TriggerNode.fire(event_name, event)
        event

      event ->
        event
    end)

    assert :ok = CronTriggerWorker.perform(%Oban.Job{args: %{"trigger_id" => trigger.id}})
    assert_received {:cron_dispatch, event}
    assert event.actor == %{kind: :system, subject: "cron_trigger:#{trigger.id}"}
    event
  end

  defp assert_retention(:persisted, destination, run, workflow, payload) do
    assert [%{status: "completed", id: id}] = Workflows.list_runs(workflow.id)
    assert run.id == id
    assert [%StepRun{status: "completed", logs: logs} = step] = Workflows.list_step_runs(id)
    assert %{"reported" => true, "payload" => ^payload} = StepRun.replay_results(step)
    assert Enum.empty?(logs) == (destination == :none)
    assert {:error, :audit_not_found} = History.workflow_id(id)
  end

  defp assert_retention(:ephemeral, destination, run, workflow, _payload) do
    assert {:error, :execution_expired} = Workflows.resume_run(run)
    assert Workflows.list_runs(workflow.id) == []
    assert Workflows.list_step_runs(run.id) == []

    case destination do
      :none ->
        assert {:error, :audit_not_found} = History.workflow_id(run.id)

      :database ->
        {:ok, reader} =
          People.create_person(%{full_name: "Trigger audit reader", email: "reader@example.com"})

        assert {:ok, _grant} =
                 Permissions.grant(workflow, %{person_id: reader.id, access_rights: ["run"]})

        event =
          Event.new(%{action: "run.audit", run_id: run.id}, :engine,
            actor: %{person: %{id: reader.id}},
            opts: [confidential: true]
          )

        assert %{response: {:ok, entries}} = Api.handle_event(event, :workflow, nil)
        assert %{changes: [%{"kind" => "run", "status" => "completed"}]} = List.last(entries)

        changes = Enum.flat_map(entries, & &1.changes)

        assert Enum.any?(
                 changes,
                 &match?(%{"kind" => "step", "status" => "completed", "logs" => [_ | _]}, &1)
               )
    end
  end
end
