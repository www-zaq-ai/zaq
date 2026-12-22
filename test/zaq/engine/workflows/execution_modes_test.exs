defmodule Zaq.Engine.Workflows.ExecutionModesTest do
  use Zaq.DataCase, async: true

  alias Runic.Workflow, as: Dag
  alias Zaq.Accounts.People
  alias Zaq.Agent.Tools.Workflow.Batch
  alias Zaq.Agent.Tools.Workflow.Increment
  alias Zaq.Agent.Tools.Workflow.Iterate
  alias Zaq.Engine.Api
  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.EphemeralRun
  alias Zaq.Engine.Workflows.Steps.HumanInTheLoop
  alias Zaq.Engine.Workflows.Test.OkAction
  alias Zaq.Event
  alias Zaq.Permissions

  defmodule BlockingAction do
    use Zaq.Engine.Workflows.Action,
      name: "workflow_execution_mode_blocking_action",
      schema: [caller: [type: :any, required: true]],
      output_schema: [done: [type: :boolean, required: true]]

    @impl true
    def run(%{caller: caller}, _context) do
      send(caller, {:step_started, self()})

      receive do
        :finish -> {:ok, %{done: true}}
      end
    end
  end

  setup do
    stub(Zaq.NodeRouterMock, :dispatch, fn event -> event end)

    {:ok, workflow} =
      Workflows.create_workflow(%{
        name: "Run the same definition",
        status: "draft",
        nodes: [%{name: "finish", type: "action", module: inspect(OkAction), index: 0}],
        edges: []
      })

    event = %Zaq.Event{
      request: nil,
      next_hop: nil,
      trace_id: Ecto.UUID.generate(),
      assigns: %{input: %{}}
    }

    %{workflow: workflow, event: event}
  end

  test "a split invocation retains its default persisted history across reload", %{
    workflow: workflow,
    event: event
  } do
    assert {:ok, pending} = Workflows.create_run(workflow, event)
    assert [%{id: run_id, status: "pending"}] = Workflows.list_runs(workflow.id)
    assert pending.id == run_id

    assert {:ok, %{id: ^run_id, status: "completed"}} =
             run_id |> Workflows.get_run!() |> Workflows.start_run()

    assert %{
             status: "completed",
             steps: [%{step_name: "finish", status: "completed", results: %{"value" => "done"}}]
           } = Workflows.get_run_trace(run_id)
  end

  test "a Runic cycle in a task records the same validated step outcome", %{
    workflow: workflow,
    event: event
  } do
    assert {:ok, regular} = Workflows.create_and_start_run(workflow, event)
    assert {:ok, manual} = Workflows.create_run(workflow, event)
    dag = manual.prepared_dag

    input = %{__cascade__: %{start: %{}}}
    reacted = Task.async(fn -> Dag.react(dag, input, []) end) |> Task.await()

    refute Dag.is_runnable?(reacted)
    assert [%{status: status, results: results}] = Workflows.list_step_runs(regular.id)
    assert [%{status: ^status, results: ^results}] = Workflows.list_step_runs(manual.id)
  end

  test "an ephemeral invocation completes without inserting a workflow run or step", %{
    workflow: workflow,
    event: event
  } do
    assert {:ok, run} = Workflows.create_run(workflow, event, %{}, mode: :ephemeral)
    assert run.status == "pending"
    assert Workflows.get_run(run.id) == nil

    assert {:ok, %{id: run_id, status: "completed", log_summary: %{step_count: 1}}} =
             Workflows.start_run(run)

    assert run.id == run_id
    assert Workflows.get_run(run_id) == nil
    assert Workflows.list_step_runs(run_id) == []
  end

  test "a persisted run can opt out of diagnostic logs without losing replay state", %{
    workflow: workflow,
    event: event
  } do
    assert {:ok, pending} = Workflows.create_run(workflow, event, %{}, audit_destination: :none)
    run = Workflows.get_run!(pending.id)
    assert run.audit_destination == "none"

    assert {:error, :audit_destination_conflict} =
             Workflows.start_run(run, audit_destination: :database)

    assert {:ok, %{status: "completed"}} = Workflows.start_run(run)
    assert [%{logs: [], results: %{"value" => "done"}}] = Workflows.list_step_runs(run.id)
  end

  test "an invalid mode or a late mode change cannot insert or convert a run", %{
    workflow: workflow,
    event: event
  } do
    assert {:error, {:invalid_execution_mode, :invalid}} =
             Workflows.create_run(workflow, event, %{}, mode: :invalid)

    assert Workflows.list_runs(workflow.id) == []
    assert {:ok, run} = Workflows.create_run(workflow, event, %{}, mode: :persisted)
    assert {:error, :execution_mode_conflict} = Workflows.start_run(run, mode: :ephemeral)
    assert Workflows.get_run!(run.id).status == "pending"
  end

  test "an ephemeral review retains its state after the first caller returns", %{event: event} do
    workflow = review_workflow()

    assert {:ok, %{status: "waiting"} = waiting} =
             Workflows.create_and_start_run(workflow, event, %{}, mode: :ephemeral)

    assert Workflows.get_run(waiting.id) == nil
    assert %{status: "pending"} = approval = Workflows.get_pending_approval(waiting)

    assert {:ok, %{status: "completed", log_summary: %{step_count: 2}}} =
             Workflows.approve_step(waiting, approval, %{}, "reviewer")

    assert {:error, :execution_expired} =
             EphemeralRun.call(waiting.execution_reference, :snapshot)

    assert Workflows.list_step_runs(waiting.id) == []
  end

  test "two decisions cannot both resume an ephemeral execution", %{event: event} do
    {:ok, waiting} =
      Workflows.create_and_start_run(review_workflow(), event, %{}, mode: :ephemeral)

    approval = Workflows.get_pending_approval(waiting)

    [first, second] =
      for actor <- ["first", "second"] do
        Task.async(fn -> Workflows.approve_step(waiting, approval, %{}, actor) end)
      end
      |> Task.await_many()

    assert Enum.count([first, second], &match?({:ok, %{status: "completed"}}, &1)) == 1
    assert Enum.count([first, second], &match?({:error, _}, &1)) == 1
  end

  test "ephemeral review uses the trusted actor, not a person ID in the request", %{event: event} do
    workflow = review_workflow()

    {:ok, person} =
      People.create_person(%{
        full_name: "Ephemeral reviewer",
        email: "ephemeral-reviewer@example.com"
      })

    {:ok, _grant} = Permissions.grant(workflow, %{person_id: person.id, access_rights: ["run"]})

    assert {:ok, run} =
             Workflows.create_and_start_run(workflow, event, %{}, mode: :ephemeral)

    request = %{
      action: "run.approve",
      execution_reference: run.execution_reference,
      person_id: person.id
    }

    assert %{response: {:error, :unauthorized}} =
             Api.handle_event(
               Event.new(request, :engine, opts: [confidential: true]),
               :workflow,
               nil
             )

    event =
      Event.new(request, :engine,
        actor: %{person: %{id: person.id}},
        target_node: node(),
        opts: [action: :workflow, confidential: true]
      )

    assert %{response: {:ok, %{status: "completed"}}} = Api.handle_event(event, :workflow, nil)
  end

  test "pause stops an ephemeral cycle while leaving its runner available to resume", %{
    event: event
  } do
    {:ok, workflow} =
      Workflows.create_workflow(%{
        name: "Wait during an action",
        status: "draft",
        nodes: [%{name: "block", type: "action", module: inspect(BlockingAction), index: 0}],
        edges: []
      })

    event = %{event | assigns: %{input: %{caller: self()}}}
    {:ok, run} = Workflows.create_run(workflow, event, %{}, mode: :ephemeral)
    assert :ok = Workflows.start_run_async(run)
    assert_receive {:step_started, first_worker}, 1_000
    worker_monitor = Process.monitor(first_worker)

    assert {:ok, %{status: "paused"} = paused} = Workflows.pause_run(run)
    assert_receive {:DOWN, ^worker_monitor, :process, ^first_worker, :killed}, 1_000

    resumed = Task.async(fn -> Workflows.resume_run(paused) end)
    assert_receive {:step_started, second_worker}, 1_000
    refute first_worker == second_worker
    send(second_worker, :finish)
    assert {:ok, %{status: "completed"}} = Task.await(resumed)
    assert Workflows.get_run(run.id) == nil
  end

  test "Batch and Iterate use the same fork lifecycle in both modes", %{event: event} do
    for action <- [Batch, Iterate] do
      {:ok, workflow} =
        Workflows.create_workflow(%{
          name: "Run each item",
          status: "draft",
          nodes: [
            %{
              name: "each",
              type: "action",
              module: inspect(action),
              index: 0,
              params: %{
                "delivery" => "item",
                "process" => [
                  %{
                    "name" => "item",
                    "type" => "action",
                    "module" => inspect(Increment),
                    "params" => %{}
                  }
                ]
              }
            }
          ],
          edges: []
        })

      input = %{event | assigns: %{input: %{"items" => [1, 2]}}}

      assert {:ok, %{status: "completed", log_summary: %{step_count: 3}}} =
               Workflows.create_and_start_run(workflow, input)

      assert {:ok, %{id: id, status: "completed", log_summary: %{step_count: 3}}} =
               Workflows.create_and_start_run(workflow, input, %{}, mode: :ephemeral)

      assert Workflows.list_step_runs(id) == []
    end
  end

  defp review_workflow do
    {:ok, workflow} =
      Workflows.create_workflow(%{
        name: "Review before finishing",
        status: "draft",
        nodes: [
          %{name: "review", type: "action", module: inspect(HumanInTheLoop), index: 0},
          %{name: "finish", type: "action", module: inspect(OkAction), index: 1}
        ],
        edges: [%{from: "review", to: "finish"}]
      })

    workflow
  end
end
