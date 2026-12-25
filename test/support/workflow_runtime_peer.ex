defmodule Zaq.TestSupport.WorkflowRuntimePeer do
  @moduledoc false

  import ExUnit.Assertions

  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.Execution
  alias Zaq.Engine.Workflows.ExecutionStore
  alias Zaq.Engine.Workflows.RunRecoveryWorker
  alias Zaq.Engine.Workflows.Steps.HumanInTheLoop
  alias Zaq.Engine.Workflows.Test.{NotifyThenBlock, OkAction, SignalListener}
  alias Zaq.Event
  alias Zaq.Repo
  alias Zaq.TestSupport.WorkflowReview

  def migrate(config) do
    {:ok, _apps} = Application.ensure_all_started(:ecto_sql)
    {:ok, _apps} = Application.ensure_all_started(:postgrex)
    {:ok, repo} = Repo.start_link(config)

    try do
      Repo.query!("CREATE EXTENSION vector WITH SCHEMA public")

      Ecto.Migrator.run(Repo, Application.app_dir(:zaq, "priv/repo/migrations"), :up,
        all: true,
        log: false
      )

      :ok
    after
      Supervisor.stop(repo)
    end
  end

  def create_workflow do
    Workflows.create_workflow(%{
      name: "Runtime workflow #{Ecto.UUID.generate()}",
      nodes: [node_for("finish", OkAction, 0)],
      status: "active"
    })
  end

  def create_counted_workflow do
    Workflows.create_workflow(%{
      name: "Audited retry #{Ecto.UUID.generate()}",
      nodes: [node_for("finish", Zaq.TestSupport.WorkflowRuntimePeer.CountedAction, 0)]
    })
  end

  def deadline(mode) do
    run = blocked_run(mode)
    caller = Task.async(fn -> Workflows.start_run(run, timeout_ms: 2_000, return: :output) end)
    worker = await_step()
    monitor = Process.monitor(worker)

    assert {:error, :timeout} = Task.await(caller, 8_000)
    assert_receive {:DOWN, ^monitor, :process, ^worker, _reason}, 5_000
    refute Process.alive?(worker)

    case mode do
      :persisted ->
        assert %{status: "failed", log_summary: %{"reason" => "execution_timeout"}} =
                 Workflows.get_run!(run.id)

        assert [%{status: "failed", errors: %{"reason" => "execution_timeout"}}] =
                 Workflows.list_step_runs(run.id)

      :ephemeral ->
        assert {:error, :execution_expired} = Execution.resolve(run.execution_reference)
        assert Workflows.get_run(run.id) == nil
    end
  end

  def concurrent_controls(mode) do
    run = blocked_run(mode)
    assert :ok = Workflows.start_run_async(run)
    worker = await_step()
    monitor = Process.monitor(worker)

    results = race([fn -> Workflows.cancel_run(run) end, fn -> Workflows.cancel_run(run) end])

    assert Enum.count(results, &match?({:ok, %{status: "cancelled"}}, &1)) == 1, inspect(results)
    assert Enum.count(results, &match?({:error, _}, &1)) == 1, inspect(results)
    assert_receive {:DOWN, ^monitor, :process, ^worker, _reason}, 5_000
  end

  def concurrent_approvals(mode) do
    waiting = waiting_run(mode, NotifyThenBlock)
    approval = Workflows.get_pending_approval(waiting)
    SignalListener.listen(self())

    racers =
      for reviewer <- ["first reviewer", "second reviewer"] do
        fn -> WorkflowReview.decide(waiting, approval, {:approve, %{}}, reviewer) end
      end

    tasks = start_race(racers)
    worker = await_step()
    send(worker, :release)
    results = Task.await_many(tasks, 10_000)

    assert Enum.count(results, &match?({:ok, %{status: "completed"}}, &1)) == 1, inspect(results)
    assert Enum.count(results, &match?({:error, _}, &1)) == 1, inspect(results)
    refute_received {:fork_running, _}
  end

  def stale_claim do
    run = blocked_run(:persisted)
    assert :ok = Workflows.start_run_async(run)
    first_worker = await_step()
    first_monitor = Process.monitor(first_worker)
    assert {:ok, first_execution} = Execution.resolve(run.id)

    assert {:ok, %{status: "paused"}} = Workflows.pause_run(run)
    assert_receive {:DOWN, ^first_monitor, :process, ^first_worker, _reason}, 5_000
    assert :ok = Workflows.resume_run_async(run)
    second_worker = await_step()

    assert {:ok, current} = Execution.resolve(run.id)
    refute first_execution.run.execution_attempt == current.run.execution_attempt

    assert catch_throw(
             ExecutionStore.start_step(first_execution.store, %{
               step_name: "stale write",
               step_index: 99,
               status: "running"
             })
           ) == :stale_workflow_attempt

    assert {:ok, %{status: "cancelled"}} = Workflows.cancel_run(run)
    refute Process.alive?(second_worker)
    refute Enum.any?(Workflows.list_step_runs(run.id), &(&1.step_name == "stale write"))
  end

  def restart do
    durable = waiting_run(:persisted, OkAction)
    ephemeral = waiting_run(:ephemeral, OkAction)
    engine = Zaq.Engine.Supervisor
    previous = Process.whereis(engine)

    assert :ok = Supervisor.terminate_child(Zaq.Supervisor, engine)
    assert {:ok, replacement} = Supervisor.restart_child(Zaq.Supervisor, engine)
    refute replacement == previous

    assert {:error, :execution_expired} = Workflows.resume_run(ephemeral)
    assert %{status: "waiting"} = Workflows.get_run!(durable.id)
    assert %{status: "pending"} = approval = Workflows.get_pending_approval(durable)

    assert {:ok, %{status: "completed"}} =
             WorkflowReview.decide(durable, approval, {:approve, %{}}, "reviewer")
  end

  def recover_abandoned_runs do
    run = blocked_run(:persisted)
    run |> Ecto.Changeset.change(status: "running") |> Repo.update!()
    assert :ok = RunRecoveryWorker.perform(%Oban.Job{args: %{"run_id" => run.id}})
    assert %{status: "interrupted"} = Workflows.get_run!(run.id)

    claimed = blocked_run(:persisted)
    attempt = Ecto.UUID.generate()

    claimed
    |> Ecto.Changeset.change(status: "running", execution_attempt: attempt)
    |> Repo.update!()

    assert :ok = RunRecoveryWorker.perform(%Oban.Job{args: %{"run_id" => claimed.id}})
    assert %{status: "running", execution_attempt: ^attempt} = Workflows.get_run!(claimed.id)
  end

  def completion_notification(workflow) do
    previous = Application.get_env(:zaq, :node_router, Zaq.NodeRouter)
    Application.put_env(:zaq, :node_router, __MODULE__)
    SignalListener.listen(self())

    try do
      assert {:ok, %{status: "completed", id: run_id}} =
               Workflows.create_and_start_run(workflow, Event.new(%{}, :engine))

      assert_receive {:committed_completion, ^run_id, "completed", ["completed"]}, 5_000
    after
      Application.put_env(:zaq, :node_router, previous)
    end
  end

  def dispatch(%Event{request: %{action: "run.completed", run_id: id}} = event) do
    Task.async(fn ->
      run = Workflows.get_run!(id)
      statuses = Enum.map(Workflows.list_step_runs(id), & &1.status)
      SignalListener.notify({:committed_completion, id, run.status, statuses})
    end)
    |> Task.await()

    Zaq.NodeRouter.dispatch(event)
  end

  def dispatch(event), do: Zaq.NodeRouter.dispatch(event)

  defp blocked_run(mode) do
    {:ok, workflow} =
      Workflows.create_workflow(%{
        name: "Blocked runtime workflow #{Ecto.UUID.generate()}",
        nodes: [node_for("block", NotifyThenBlock, 0)]
      })

    {:ok, run} =
      Workflows.create_run(workflow, Event.new(%{}, :engine), %{},
        mode: mode,
        audit_destination: :none
      )

    SignalListener.listen(self())
    run
  end

  defp waiting_run(mode, next_action) do
    {:ok, workflow} =
      Workflows.create_workflow(%{
        name: "Runtime review #{Ecto.UUID.generate()}",
        nodes: [node_for("review", HumanInTheLoop, 0), node_for("next", next_action, 1)],
        edges: [%{from: "review", to: "next"}]
      })

    assert {:ok, %{status: "waiting"} = waiting} =
             Workflows.create_and_start_run(workflow, Event.new(%{}, :engine), %{},
               mode: mode,
               audit_destination: :none
             )

    waiting
  end

  defp node_for(name, action, index),
    do: %{name: name, type: "action", module: inspect(action), index: index}

  defp await_step do
    assert_receive {:fork_running, worker}, 5_000
    worker
  end

  defp race(operations), do: operations |> start_race() |> Task.await_many(10_000)

  defp start_race(operations) do
    parent = self()

    tasks =
      for operation <- operations do
        Task.async(fn ->
          send(parent, {:ready, self()})

          receive do
            :start -> operation.()
          end
        end)
      end

    for %{pid: pid} <- tasks, do: assert_receive({:ready, ^pid}, 5_000)
    for %{pid: pid} <- tasks, do: send(pid, :start)
    tasks
  end
end

defmodule Zaq.TestSupport.WorkflowRuntimePeer.CountedAction do
  @moduledoc false

  use Zaq.Engine.Workflows.Action,
    name: "runtime_audit_counted_action",
    schema: [input: [type: :any]],
    output_schema: [value: [type: :string, required: true]]

  @impl true
  def run(_params, _context) do
    Zaq.Repo.query!("INSERT INTO runtime_action_calls DEFAULT VALUES")
    {:ok, %{value: "done"}}
  end
end
