defmodule Zaq.Engine.Workflows.IndependentAuditTest do
  use Zaq.DataCase, async: false

  import Zaq.TestSupport.WorkflowAuditParity
  import Zaq.TestSupport.WorkflowExecutionFixtures, only: [replay_workflow: 1]

  alias Zaq.Accounts.People
  alias Zaq.Engine.Api
  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.Audit.History
  alias Zaq.Engine.Workflows.EphemeralRun
  alias Zaq.Engine.Workflows.RunRecoveryWorker
  alias Zaq.Engine.Workflows.Steps.HumanInTheLoop
  alias Zaq.Event
  alias Zaq.Permissions
  alias Zaq.TestSupport.NestedActionProbe
  alias Zaq.TestSupport.WorkflowExecutionFixtures.BlockingAction

  test "an empty draft fails preparation in both modes before any steps start" do
    {:ok, workflow} =
      Workflows.create_workflow(%{name: "Empty draft", status: "draft", nodes: [], edges: []})

    event = Event.new(%{}, :engine)
    {:ok, persisted} = Workflows.create_run(workflow, event)

    {:ok, ephemeral} =
      Workflows.create_run(workflow, event, %{}, mode: :ephemeral, audit_destination: :database)

    assert {:error, :empty_dag} = Workflows.start_run(persisted)
    assert {:error, :empty_dag} = Workflows.start_run(ephemeral, return: :output)

    assert %{
             status: "failed",
             started_at: nil,
             log_summary: %{"error" => "Workflow has no nodes configured.", "step_count" => 0}
           } = Workflows.get_run!(persisted.id)

    assert [%{"kind" => "run", "status" => "pending"}, %{"kind" => "run", "status" => "failed"}] =
             History.list(ephemeral.id, workflow.id) |> Enum.flat_map(& &1.changes)
  end

  test "both modes finish cancelled steps and preserve completed steps" do
    workflow = replay_workflow("pause")
    event = Event.new(%{}, :engine)

    for mode <- [:persisted, :ephemeral] do
      opts = [mode: mode, audit_destination: :database]
      {:ok, run} = Workflows.create_run(workflow, event, %{}, opts)

      assert :ok = Workflows.start_run_async(run)
      assert_receive {:tagged_step_started, "first", first}, 3_000
      send(first, :finish)
      assert_receive {:tagged_step_started, "last", _last}, 3_000

      assert {:ok, %{status: "cancelled", finished_at: finished_at}} = Workflows.cancel_run(run)
      assert_cancellation(mode, run, finished_at)
    end
  end

  defp assert_cancellation(:persisted, run, finished_at) do
    assert [
             %{step_name: "first", status: "completed"},
             %{step_name: "last", status: "cancelled", finished_at: ^finished_at}
           ] = Workflows.list_step_runs(run.id)
  end

  defp assert_cancellation(:ephemeral, run, finished_at) do
    steps =
      run.id
      |> History.list(run.workflow_id)
      |> Enum.flat_map(& &1.changes)
      |> Enum.filter(&(&1["kind"] == "step"))
      |> Map.new(&{&1["step_name"], &1})

    finished_at = DateTime.to_iso8601(finished_at)
    assert %{"status" => "completed"} = steps["first"]
    assert %{"status" => "cancelled", "finished_at" => ^finished_at} = steps["last"]
  end

  defmodule EvidenceAction do
    @moduledoc false
    use Zaq.Engine.Workflows.Action,
      name: "test_independent_workflow_audit",
      schema: [topic: [type: :string, required: true]],
      output_schema: [value: [type: :string, required: true]]

    alias Jido.AI.Runtime.Event
    alias Zaq.Contracts.ActionInvocation

    @impl true
    def run(%{topic: topic}, context) do
      Phoenix.PubSub.broadcast(Zaq.PubSub, topic, :action_invoked)
      root = context.tool_call_id
      path = [root, Ecto.UUID.generate()]

      event =
        Event.new(%{
          seq: 0,
          iteration: 0,
          request_id: context.request_id,
          run_id: context.run_id,
          kind: :tool_completed,
          tool_call_id: ActionInvocation.id(path),
          tool_name: "test_child",
          data: %{
            origin: "zaq_action",
            invocation_path: path,
            parent_id: root,
            result: %{password: "private-child-value"}
          }
        })

      context.on_tool_event.(event)
      context.on_tool_event.(event)

      {:ok, %{value: "checkpoint-only-result"}}
    end
  end

  setup do
    stub(Zaq.NodeRouterMock, :dispatch, fn event -> event end)
    topic = "audit-test:#{Ecto.UUID.generate()}"
    Phoenix.PubSub.subscribe(Zaq.PubSub, topic)

    {:ok, workflow} =
      Workflows.create_workflow(%{
        name: "Independently audited workflow",
        status: "draft",
        nodes: [
          %{
            name: "evidence",
            type: "action",
            module: inspect(EvidenceAction),
            index: 0,
            params: %{"topic" => topic}
          }
        ],
        edges: []
      })

    %{workflow: workflow, event: Event.new(nil, :engine)}
  end

  test "retains only authorized inspection evidence after an ephemeral run expires", %{
    workflow: workflow,
    event: event
  } do
    assert {:ok, %{status: "completed", id: run_id} = run} =
             Workflows.create_and_start_run(workflow, event, %{},
               mode: :ephemeral,
               audit_destination: :database
             )

    assert_received :action_invoked
    refute_received :action_invoked
    assert Workflows.get_run(run_id) == nil
    assert Workflows.list_step_runs(run_id) == []
    assert {:error, :execution_expired} = Workflows.resume_run(run)

    {:ok, person} =
      People.create_person(%{full_name: "Audit reader", email: "audit-reader@example.com"})

    request = %{action: "run.audit", run_id: run_id, person_id: person.id}
    assert read_audit(request, nil, confidential: true) == {:error, :unauthorized}

    actor = %{person: %{id: person.id}}
    assert read_audit(request, actor, confidential: true) == {:error, :unauthorized}
    {:ok, _grant} = Permissions.grant(workflow, %{person_id: person.id, access_rights: ["run"]})
    assert read_audit(request, actor, []) == {:error, :unauthorized}

    assert {:ok, entries} = read_audit(request, actor, confidential: true)
    assert Enum.map(entries, & &1.sequence) == Enum.to_list(1..6)

    changes = Enum.flat_map(entries, & &1.changes)
    assert ["pending", "running", "completed"] == statuses(changes, "run")
    assert ["running", "completed"] == statuses(changes, "step")

    assert [%{"evidence" => %{"tool_name" => "test_child"}}] =
             Enum.filter(changes, &(&1["kind"] == "step_event"))

    encoded = Jason.encode!(entries)
    refute encoded =~ "private-child-value"
    refute encoded =~ "checkpoint-only-result"
    refute encoded =~ "execution_reference"

    assert :ok = History.append(run, 1, [run])
    assert {:ok, ^entries} = read_audit(request, actor, confidential: true)
  end

  test "inherited ephemeral audit creates no audit entries", %{workflow: workflow, event: event} do
    assert {:ok, %{status: "completed", id: run_id}} =
             Workflows.create_and_start_run(workflow, event, %{}, mode: :ephemeral)

    assert History.workflow_id(run_id) == {:error, :audit_not_found}
  end

  test "an ephemeral deadline records the active step and run failure before returning", %{
    event: event
  } do
    run = create_audited_blocking_run(event)
    caller = Task.async(fn -> Workflows.start_run(run, timeout_ms: 750, return: :output) end)

    assert_receive {:step_started, _step}, 3_000
    assert Task.await(caller, 5_000) == {:error, :timeout}

    entries = History.list(run.id, run.workflow_id)
    changes = Enum.flat_map(entries, & &1.changes)
    assert statuses(changes, "run") == ["pending", "running", "failed"]
    assert statuses(changes, "step") == ["running", "failed"]
    assert Workflows.get_run(run.id) == nil
  end

  test "a failure to deliver required timeout evidence surfaces the audit error", %{event: event} do
    Repo.query!("""
    ALTER TABLE workflow_audit_entries
    ADD CONSTRAINT reject_timeout_audit CHECK (changes[1]->>'status' <> 'failed')
    """)

    run = create_audited_blocking_run(event)
    caller = Task.async(fn -> Workflows.start_run(run, timeout_ms: 750) end)

    assert_receive {:step_started, _step}, 3_000
    assert Task.await(caller, 5_000) == {:error, :audit_delivery_failed}
    assert {:error, :execution_expired} = Workflows.resume_run(run)
  end

  test "permanent workflow deletion removes independent audit for that workflow only", %{
    workflow: workflow,
    event: event
  } do
    opts = [mode: :ephemeral, audit_destination: :database]

    assert {:ok, %{id: deleted_run_id}} =
             Workflows.create_and_start_run(workflow, event, %{}, opts)

    assert {:ok, another_workflow} =
             Workflows.import_workflow(Workflows.export_workflow(workflow))

    assert {:ok, %{id: retained_run_id}} =
             Workflows.create_and_start_run(another_workflow, event, %{}, opts)

    assert [_entry | _] = History.list(deleted_run_id, workflow.id)
    assert [_entry | _] = retained_entries = History.list(retained_run_id, another_workflow.id)

    assert {:ok, _deleted} = Workflows.delete_workflow(workflow)
    assert [] == History.list(deleted_run_id, workflow.id)
    assert ^retained_entries = History.list(retained_run_id, another_workflow.id)
  end

  test "composed workflows preserve nested Action outcomes and retain only configured evidence",
       %{workflow: child, event: event} do
    {:ok, child} =
      Workflows.update_workflow(child, %{
        nodes: [
          %{
            name: "nested",
            type: "action",
            module: inspect(NestedActionProbe),
            params: %{"depth" => 2},
            index: 0
          }
          | Enum.map(child.nodes, &%{Map.from_struct(&1) | index: 1})
        ],
        edges: [%{from: "nested", to: "evidence"}]
      })

    {:ok, workflow} =
      Workflows.create_workflow(%{
        name: "Inspect nested Actions across audit configurations",
        nodes: [
          %{name: "child", type: "workflow", params: %{"workflow_ref" => child.id}, index: 0}
        ],
        edges: []
      })

    for opts <- audit_configurations() do
      assert {:ok, %{status: "completed", log_summary: %{timeline: timeline}} = run} =
               Workflows.create_and_start_run(workflow, event, %{}, opts)

      names = for %{step_name: name, status: "completed"} <- timeline, do: name
      assert "child/nested" in names
      assert "child/evidence" in names
      assert_received :action_invoked
      refute_received :action_invoked
      assert_audit_retention(run, opts)

      nested_events = nested_audit_events(run)
      encoded = Jason.encode!(nested_events)
      refute encoded =~ "private-child-value"
      refute encoded =~ "checkpoint-only-result"
      refute encoded =~ "execution_reference"

      if run.audit_destination == "database" do
        probe_events = Enum.filter(nested_events, &(&1["tool_name"] == "nested_action_probe"))

        assert Enum.frequencies_by(probe_events, & &1["kind"]) ==
                 %{"tool_started" => 2, "tool_completed" => 2}

        assert [%{"tool_name" => "test_child"}] =
                 Enum.filter(nested_events, &(&1["tool_name"] == "test_child"))
      else
        assert nested_events == []
      end
    end
  end

  defp nested_audit_events(%{execution_reference: nil, id: run_id}) do
    run_id |> Workflows.list_step_runs() |> Enum.flat_map(& &1.trace_events)
  end

  defp nested_audit_events(run) do
    for %{changes: changes} <- History.list(run.id, run.workflow_id),
        %{"kind" => "step_event", "evidence" => evidence} <- changes,
        do: evidence
  end

  test "failed required delivery stops execution without re-running the Action", %{
    workflow: workflow,
    event: event
  } do
    Repo.query!("""
    ALTER TABLE workflow_audit_entries
    ADD CONSTRAINT reject_completed_audit CHECK (changes[1]->>'status' IS DISTINCT FROM 'completed')
    """)

    assert {:ok, run} =
             Workflows.create_run(workflow, event, %{},
               mode: :ephemeral,
               audit_destination: :database
             )

    assert {:error, :audit_delivery_failed} = Workflows.start_run(run)
    assert_received :action_invoked
    assert {:error, :execution_expired} = Workflows.resume_run(run)
    refute_received :action_invoked
    assert Workflows.get_run(run.id) == nil

    changes = run.id |> History.list(workflow.id) |> Enum.flat_map(& &1.changes)
    assert ["pending", "running"] == statuses(changes, "run")
    assert ["running"] == statuses(changes, "step")
  end

  test "failed diagnostic delivery does not replace the Action outcome", %{
    workflow: workflow,
    event: event
  } do
    Repo.query!("""
    ALTER TABLE workflow_audit_entries
    ADD CONSTRAINT reject_diagnostic_audit CHECK (changes[1]->>'kind' <> 'step_event')
    """)

    assert {:ok, %{status: "completed", id: run_id}} =
             Workflows.create_and_start_run(workflow, event, %{},
               mode: :ephemeral,
               audit_destination: :database
             )

    changes = run_id |> History.list(workflow.id) |> Enum.flat_map(& &1.changes)
    assert ["running", "completed"] == statuses(changes, "step")
    refute Enum.any?(changes, &(&1["kind"] == "step_event"))
    assert_received :action_invoked
    refute_received :action_invoked
  end

  test "restarting Engine's ephemeral supervisor expires waiting runs but keeps inspection evidence",
       %{event: event} do
    {:ok, workflow} =
      Workflows.create_workflow(%{
        name: "Wait across supervisor restart",
        nodes: [%{name: "review", type: "action", module: inspect(HumanInTheLoop), index: 0}],
        edges: []
      })

    assert {:ok, %{status: "waiting"} = durable} = Workflows.create_and_start_run(workflow, event)

    assert {:ok, %{status: "waiting"} = volatile} =
             Workflows.create_and_start_run(workflow, event, %{},
               mode: :ephemeral,
               audit_destination: :database
             )

    assert %{status: "pending"} = Workflows.get_pending_approval(volatile)
    entries = History.list(volatile.id, workflow.id)
    assert %{changes: [%{"kind" => "run", "status" => "waiting"}]} = List.last(entries)

    supervisor_name = EphemeralRun.Supervisor
    supervisor = Process.whereis(supervisor_name)
    monitor = Process.monitor(supervisor)

    assert :ok = Supervisor.terminate_child(Zaq.Engine.Supervisor, supervisor_name)

    try do
      assert_receive {:DOWN, ^monitor, :process, ^supervisor, :shutdown}, 2_000
    after
      assert {:ok, replacement} = Supervisor.restart_child(Zaq.Engine.Supervisor, supervisor_name)
      refute replacement == supervisor
    end

    assert {:error, :execution_expired} = Workflows.resume_run(volatile)
    assert %{status: "waiting"} = Workflows.get_run!(durable.id)
    assert %{status: "pending"} = Workflows.get_pending_approval(durable)
    assert :ok = RunRecoveryWorker.perform(%Oban.Job{args: %{"run_id" => volatile.id}})
    assert Workflows.get_run(volatile.id) == nil
    assert Workflows.list_step_runs(volatile.id) == []
    assert History.list(volatile.id, workflow.id) == entries
  end

  defp statuses(changes, kind) do
    for %{"kind" => ^kind, "status" => status} <- changes, do: status
  end

  defp create_audited_blocking_run(event) do
    caller = self() |> :erlang.pid_to_list() |> List.to_string()

    {:ok, workflow} =
      Workflows.create_workflow(%{
        name: "Audited workflow deadline",
        nodes: [
          %{
            name: "blocking",
            type: "action",
            module: inspect(BlockingAction),
            index: 0,
            params: %{caller: caller}
          }
        ],
        edges: []
      })

    {:ok, run} =
      Workflows.create_run(workflow, event, %{}, mode: :ephemeral, audit_destination: :database)

    run
  end

  defp read_audit(request, actor, opts) do
    request
    |> Event.new(:engine, actor: actor, opts: opts)
    |> Api.handle_event(:workflow, nil)
    |> Map.fetch!(:response)
  end
end
