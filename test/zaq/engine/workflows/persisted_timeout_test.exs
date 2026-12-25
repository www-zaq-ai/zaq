defmodule Zaq.Engine.Workflows.PersistedTimeoutTest do
  use Zaq.DataCase, async: true

  import Mox

  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.DatabaseState
  alias Zaq.Engine.Workflows.Invocation
  alias Zaq.Engine.Workflows.RunWatcher
  alias Zaq.Engine.Workflows.Test.OkAction
  alias Zaq.Event

  setup do
    test = self()

    stub(Zaq.NodeRouterMock, :dispatch, fn event ->
      send(test, {:workflow_event, event.request})
      event
    end)

    {:ok, workflow} =
      Workflows.create_workflow(%{
        name: "Durable deadline settlement",
        nodes: [%{name: "finish", type: "action", module: inspect(OkAction), index: 0}],
        edges: []
      })

    {:ok, run} = Workflows.create_run(workflow, Event.new(%{}, :engine))
    %{run: run}
  end

  test "settles only the claimed attempt and leaves completed work intact", %{run: pending} do
    attempt = pending.prepared_dag_attempt
    assert {:ok, run} = DatabaseState.claim(pending, attempt)
    assert {:ok, done} = Workflows.create_step_run(run, step_attrs("done", 0))
    assert {:ok, _step} = Workflows.complete_step_run(done, %{"value" => "saved"})
    assert {:ok, _step} = Workflows.create_step_run(run, step_attrs("active", 1))

    assert Workflows.record_execution_timeout(run.id, Ecto.UUID.generate(), false) ==
             {:ok, :expired}

    assert Workflows.get_run!(run.id).status == "running"

    assert Workflows.record_execution_timeout(run.id, attempt, false) == {:ok, :expired}
    assert_receive {:workflow_event, %{action: "run.failed", run_id: id}}
    assert id == run.id

    assert %{
             status: "failed",
             finished_at: %DateTime{},
             log_summary: %{"reason" => "execution_timeout"}
           } =
             Workflows.get_run!(id)

    assert [
             %{status: "completed", results: %{"value" => "saved"}},
             %{
               status: "failed",
               errors: %{"reason" => "execution_timeout"},
               finished_at: %DateTime{}
             }
           ] = Workflows.list_step_runs(id)

    assert catch_throw(
             DatabaseState.guard(%DatabaseState{run_id: id, attempt: attempt}, fn -> :bad end)
           ) ==
             :stale_workflow_attempt

    assert Workflows.record_execution_timeout(run.id, attempt, false) == {:ok, :expired}
    refute_received {:workflow_event, %{action: "run.failed", run_id: ^id}}
  end

  test "before claim only a pending run created by this invocation can be failed", %{run: run} do
    assert Workflows.record_execution_timeout(run.id, nil, false) == {:ok, :expired}
    assert Workflows.get_run!(run.id).status == "pending"

    assert Workflows.record_execution_timeout(run.id, nil, true) == {:ok, :expired}
    assert Workflows.get_run!(run.id).status == "failed"
  end

  test "expiry respects a completion that already won", %{run: pending} do
    attempt = pending.prepared_dag_attempt
    assert {:ok, run} = DatabaseState.claim(pending, attempt)
    assert {:ok, _completed} = Workflows.update_run(run, %{status: "completed"})

    assert {:ok, %{status: "completed"}} =
             Workflows.record_execution_timeout(run.id, attempt, false)

    refute_received {:workflow_event, %{action: "run.failed"}}
  end

  test "a resume that expires before claim leaves the existing run paused", %{run: pending} do
    assert {:ok, claimed} = DatabaseState.claim(pending, pending.prepared_dag_attempt)
    assert {:ok, paused} = Workflows.record_pause(claimed)
    assert {:ok, invocation} = Invocation.new([timeout_ms: 500], :sync)
    attempt = Ecto.UUID.generate()

    assert RunWatcher.isolate(paused.id, invocation, :sync, false, fn watcher ->
             :ok = RunWatcher.watch_isolated(watcher, attempt, paused.status)

             receive do
               :claim -> DatabaseState.claim(paused, attempt)
             end
           end) == {:error, :timeout}

    assert %{status: "paused", execution_attempt: nil} = Workflows.get_run!(paused.id)
  end

  test "a review created before the waiting transition cannot be accepted after expiry", %{
    run: pending
  } do
    attempt = pending.prepared_dag_attempt
    assert {:ok, run} = DatabaseState.claim(pending, attempt)
    assert {:ok, step} = Workflows.create_step_run(run, step_attrs("review", 0))
    assert {:ok, _step} = Workflows.wait_step_run(step)

    assert {:ok, approval} =
             Workflows.create_approval(%{
               workflow_run_id: run.id,
               step_name: "review",
               approval_token: Ecto.UUID.generate()
             })

    assert Workflows.record_execution_timeout(run.id, attempt, false) == {:ok, :expired}
    assert [%{status: "failed"}] = Workflows.list_step_runs(run.id)

    assert {:error, :not_waiting} =
             Workflows.record_review_decision(run.id, approval.id, {:approve, %{}}, "reviewer")
  end

  defp step_attrs(name, index) do
    %{step_name: name, step_index: index, status: "running"}
  end
end
