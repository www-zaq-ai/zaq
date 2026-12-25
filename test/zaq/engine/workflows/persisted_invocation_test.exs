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

  test "an unexpected driver termination interrupts the run and leaves the caller alive", %{
    run: run
  } do
    caller = Task.async(fn -> Workflows.start_run(run, return: :output) end)

    assert_receive {:step_started, worker}, 3_000
    Process.exit(worker, :kill)

    assert {:error, {:interrupted, %{status: "interrupted"}}} = Task.await(caller)
    assert Workflows.get_run!(run.id).status == "interrupted"
  end

  test "losing the synchronous caller stops and interrupts an active attempt", %{run: run} do
    caller =
      Task.Supervisor.async_nolink(Zaq.TaskSupervisor, fn ->
        Workflows.start_run(run, return: :output)
      end)

    assert_receive {:step_started, worker}, 3_000
    worker_ref = Process.monitor(worker)
    assert nil == Task.shutdown(caller, :brutal_kill)
    assert_receive {:DOWN, ^worker_ref, :process, ^worker, :killed}, 3_000

    assert_eventually(fn -> Workflows.get_run!(run.id).status == "interrupted" end, 100)
  end

  test "a deadline stops a blocked step and returns only after durable settlement", %{run: run} do
    caller =
      Task.async(fn ->
        Workflows.start_run(run, timeout_ms: 750, return: :output)
      end)

    assert_receive {:step_started, step}, 3_000
    step_ref = Process.monitor(step)
    assert Task.await(caller, 5_000) == {:error, :timeout}
    assert_receive {:DOWN, ^step_ref, :process, ^step, _reason}

    assert %{status: "failed", log_summary: %{"reason" => "execution_timeout"}} =
             Workflows.get_run!(run.id)

    assert [%{status: "failed", errors: %{"reason" => "execution_timeout"}}] =
             Workflows.list_step_runs(run.id)

    assert Registry.lookup(RunRegistry, run.id) == []
  end

  test "async execution keeps its budget after the caller gets an acknowledgement", %{run: run} do
    assert :ok = Workflows.start_run_async(run, timeout_ms: 500)
    assert_receive {:step_started, step}, 3_000
    step_ref = Process.monitor(step)
    assert_receive {:DOWN, ^step_ref, :process, ^step, _reason}, 3_000
    assert_eventually(fn -> Workflows.get_run!(run.id).status == "failed" end, 100)
  end

  test "a combined call uses the deadline for the run it creates", %{run: pending} do
    workflow = Workflows.get_workflow!(pending.workflow_id)

    caller =
      Task.async(fn ->
        Workflows.create_and_start_run(workflow, Event.new(%{}, :engine), %{}, timeout_ms: 500)
      end)

    assert_receive {:step_started, _step}, 3_000
    assert Task.await(caller, 5_000) == {:error, :timeout}

    assert [%{status: "failed", log_summary: %{"reason" => "execution_timeout"}}] =
             Enum.reject(Workflows.list_runs(workflow.id), &(&1.id == pending.id))

    assert Workflows.get_run!(pending.id).status == "pending"
  end

  test "an expired combined invocation settles the inserted run before any step starts", %{
    run: pending
  } do
    test = self()

    stub(Zaq.NodeRouterMock, :dispatch, fn
      %Event{request: {:broadcast, _topic, {:run_created, run}}} = event ->
        send(test, {:new_run, run.id, self()})

        receive do
          :continue_creation -> event
        end

      event ->
        event
    end)

    workflow = Workflows.get_workflow!(pending.workflow_id)

    caller =
      Task.async(fn ->
        Workflows.create_and_start_run(workflow, Event.new(%{}, :engine), %{}, timeout_ms: 750)
      end)

    assert_receive {:new_run, run_id, worker}, 3_000
    assert Workflows.get_run!(run_id).status == "pending"
    worker_ref = Process.monitor(worker)
    assert Task.await(caller, 5_000) == {:error, :timeout}
    assert_receive {:DOWN, ^worker_ref, :process, ^worker, :killed}
    assert %{status: "failed", execution_attempt: nil} = Workflows.get_run!(run_id)
    assert Workflows.list_step_runs(run_id) == []
  end

  defp assert_eventually(predicate, 0), do: assert(predicate.())

  defp assert_eventually(predicate, retries) do
    unless predicate.() do
      Process.sleep(20)
      assert_eventually(predicate, retries - 1)
    end
  end
end
