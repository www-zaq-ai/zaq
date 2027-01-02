defmodule Zaq.Engine.Workflows.PersistedInvocationTest do
  use Zaq.DataCase, async: true, group: :workflow_invocation_deadlines

  import Mox

  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.RunRegistry
  alias Zaq.Event
  alias Zaq.TestSupport.WorkflowExecutionFixtures.BlockingAction

  setup do
    stub(Zaq.NodeRouterMock, :dispatch, fn event -> event end)

    caller = self() |> :erlang.pid_to_list() |> List.to_string()

    {:ok, workflow} =
      Workflows.create_workflow(%{
        name: "Isolated durable invocation",
        nodes: [
          %{
            name: "terminal",
            type: "action",
            module: inspect(BlockingAction),
            index: 0,
            params: %{caller: caller}
          }
        ],
        edges: []
      })

    {:ok, run} = Workflows.create_run(workflow, Event.new(%{}, :engine))
    %{run: run}
  end

  test "an output caller is separate from the registered durable driver", %{run: run} do
    caller = Task.async(fn -> Workflows.start_run(run, return: :output) end)

    assert_receive {:step_started, worker}, 3_000
    refute worker == caller.pid
    assert [{^worker, _attempt}] = Registry.lookup(RunRegistry, run.id)
    send(worker, :finish)

    assert Task.await(caller) == {:ok, %{"done" => true}}
    assert Registry.lookup(RunRegistry, run.id) == []
  end

  test "cancelling the worker returns the authoritative run outcome without killing the caller",
       %{
         run: run
       } do
    caller = Task.async(fn -> Workflows.start_run(run, return: :output) end)

    assert_receive {:step_started, _worker}, 3_000
    assert {:ok, %{status: "cancelled"}} = Workflows.cancel_run(run)

    assert {:error, {:cancelled, %{id: id, status: "cancelled"}}} = Task.await(caller)
    assert id == run.id
  end

  test "a pause returns suspension to the original caller", %{run: run} do
    caller = Task.async(fn -> Workflows.start_run(run, return: :output) end)

    assert_receive {:step_started, _worker}, 3_000
    assert {:ok, %{status: "paused"}} = Workflows.pause_run(run)

    assert {:suspended, %{status: "paused"}} = Task.await(caller)
  end

  test "an immediate resume cannot change the prior caller's suspension outcome", %{run: run} do
    caller = Task.async(fn -> Workflows.start_run(run, return: :output) end)
    assert_receive {:step_started, _worker}, 3_000
    assert {:ok, paused} = Workflows.pause_run(run)

    resumed = Task.async(fn -> Workflows.resume_run(paused, return: :output) end)
    assert_receive {:step_started, worker}, 3_000
    assert {:suspended, %{status: "paused"}} = Task.await(caller)
    send(worker, :finish)
    assert Task.await(resumed) == {:ok, %{"done" => true}}
  end
end
