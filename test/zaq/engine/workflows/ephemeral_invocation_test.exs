defmodule Zaq.Engine.Workflows.EphemeralInvocationTest do
  use Zaq.DataCase, async: true, group: :workflow_invocation_deadlines

  import Mox
  import Zaq.TestSupport.WorkflowExecutionFixtures, only: [replay_workflow: 1]

  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.Test.OkAction
  alias Zaq.Event
  alias Zaq.TestSupport.WorkflowExecutionFixtures.BlockingAction

  setup do
    stub(Zaq.NodeRouterMock, :dispatch, fn event -> event end)
    %{event: Event.new(%{}, :engine)}
  end

  test "a combined ephemeral invocation returns its output without storing run rows", %{
    event: event
  } do
    workflow = workflow(OkAction, %{})

    assert Workflows.create_and_start_run(workflow, event, %{},
             mode: :ephemeral,
             return: :output,
             timeout_ms: 2_000
           ) == {:ok, %{"value" => "done"}}

    assert Workflows.list_runs(workflow.id) == []
  end

  test "successive Runic reactions use the same ephemeral worker", %{event: event} do
    workflow = replay_workflow("pause")
    {:ok, run} = Workflows.create_run(workflow, event, %{}, mode: :ephemeral)
    caller = Task.async(fn -> Workflows.start_run(run, return: :output) end)

    assert_receive {:tagged_step_started, "first", worker}, 3_000
    worker_ref = Process.monitor(worker)
    send(worker, :finish)

    assert_receive {:tagged_step_started, "last", ^worker}, 3_000
    send(worker, :finish)

    assert {:ok, %{"done" => true}} = Task.await(caller)
    assert_receive {:DOWN, ^worker_ref, :process, ^worker, :normal}
  end

  test "timeout stops an ephemeral Action and releases its owner before returning", %{
    event: event
  } do
    workflow = workflow(BlockingAction, %{caller: caller_id()})
    {:ok, run} = Workflows.create_run(workflow, event, %{}, mode: :ephemeral)
    owner_ref = monitor_owner(run)
    caller = Task.async(fn -> Workflows.start_run(run, return: :output, timeout_ms: 750) end)

    assert_receive {:step_started, step}, 3_000
    step_ref = Process.monitor(step)
    assert Task.await(caller, 5_000) == {:error, :timeout}
    assert_receive {:DOWN, ^step_ref, :process, ^step, _reason}
    assert_receive {:DOWN, ^owner_ref, :process, _owner, :normal}
    assert Workflows.list_runs(workflow.id) == []
  end

  test "pause disarms the old deadline and a new invocation can finish", %{event: event} do
    workflow = workflow(BlockingAction, %{caller: caller_id()})
    {:ok, run} = Workflows.create_run(workflow, event, %{}, mode: :ephemeral)
    caller = Task.async(fn -> Workflows.start_run(run, return: :output, timeout_ms: 750) end)

    assert_receive {:step_started, _step}, 3_000
    assert {:ok, _paused} = Workflows.pause_run(run)
    assert {:suspended, %{status: "paused"}} = Task.await(caller)

    resumed = Task.async(fn -> Workflows.resume_run(run, return: :output, timeout_ms: 2_000) end)
    assert_receive {:step_started, step}, 3_000
    send(step, :finish)
    assert Task.await(resumed) == {:ok, %{"done" => true}}
  end

  test "loss of the synchronous caller stops the Action and its ephemeral owner", %{event: event} do
    workflow = workflow(BlockingAction, %{caller: caller_id()})
    {:ok, run} = Workflows.create_run(workflow, event, %{}, mode: :ephemeral)
    owner_ref = monitor_owner(run)

    caller =
      Task.Supervisor.async_nolink(Zaq.TaskSupervisor, fn ->
        Workflows.start_run(run, return: :output)
      end)

    assert_receive {:step_started, step}, 3_000
    step_ref = Process.monitor(step)
    Task.shutdown(caller, :brutal_kill)
    assert_receive {:DOWN, ^step_ref, :process, ^step, _reason}, 3_000
    assert_receive {:DOWN, ^owner_ref, :process, _owner, :normal}
  end

  test "an async launch retains its deadline after acknowledgement", %{event: event} do
    workflow = workflow(BlockingAction, %{caller: caller_id()})
    {:ok, run} = Workflows.create_run(workflow, event, %{}, mode: :ephemeral)
    owner_ref = monitor_owner(run)

    assert :ok = Workflows.start_run_async(run, timeout_ms: 500)
    assert_receive {:step_started, step}, 3_000
    step_ref = Process.monitor(step)
    assert_receive {:DOWN, ^step_ref, :process, ^step, _reason}, 3_000
    assert_receive {:DOWN, ^owner_ref, :process, _owner, :normal}
  end

  defp workflow(module, params) do
    {:ok, workflow} =
      Workflows.create_workflow(%{
        name: "Ephemeral invocation",
        nodes: [
          %{name: "finish", type: "action", module: inspect(module), index: 0, params: params}
        ],
        edges: []
      })

    workflow
  end

  defp caller_id, do: self() |> :erlang.pid_to_list() |> List.to_string()

  defp monitor_owner(run) do
    run.execution_reference
    |> then(&{:via, Registry, {Zaq.Engine.Workflows.RunRegistry, {:ephemeral, &1}}})
    |> GenServer.whereis()
    |> Process.monitor()
  end
end
