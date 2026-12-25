defmodule Zaq.Engine.Workflows.TransactionFailureTest do
  # PostgreSQL takes a table lock when a check constraint changes.
  use Zaq.DataCase, async: false
  use Oban.Testing, repo: Zaq.Repo

  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.RunRecoveryWorker
  alias Zaq.Engine.Workflows.Test.OkAction
  alias Zaq.Event

  setup do
    stub(Zaq.NodeRouterMock, :dispatch, fn event -> event end)

    assert {:ok, workflow} =
             Workflows.create_workflow(%{
               name: "Workflow transaction failure",
               nodes: [%{name: "finish", type: "action", module: inspect(OkAction), index: 0}],
               edges: []
             })

    assert {:ok, run} = Workflows.create_run(workflow, Event.new(nil, :engine))

    test_pid = self()

    stub(Zaq.NodeRouterMock, :dispatch, fn event ->
      send(test_pid, {:dispatched, event.request})
      event
    end)

    %{run: run}
  end

  test "a failed durable claim publishes nothing and leaves the run available to start", %{
    run: run
  } do
    reject_status(run.id, "running")

    error = assert_raise Ecto.ConstraintError, fn -> Workflows.start_run(run) end
    assert %{type: :check, constraint: "reject_workflow_test_status"} = error

    assert %{status: "pending", execution_attempt: nil} = Workflows.get_run!(run.id)
    assert Workflows.list_step_runs(run.id) == []
    refute_received {:dispatched, _}

    allow_status()
    assert {:ok, %{status: "completed"}} = Workflows.start_run(run)
  end

  test "a failed recovery publishes nothing and the next job attempt can interrupt the run", %{
    run: run
  } do
    assert {:ok, _running} = Workflows.update_run(run, %{status: "running"}, notify: false)
    reject_status(run.id, "interrupted")

    error =
      assert_raise Ecto.ConstraintError, fn ->
        perform_job(RunRecoveryWorker, %{run_id: run.id})
      end

    assert %{type: :check, constraint: "reject_workflow_test_status"} = error
    assert %{status: "running", execution_attempt: nil} = Workflows.get_run!(run.id)
    refute_received {:dispatched, _}

    allow_status()
    assert :ok = perform_job(RunRecoveryWorker, %{run_id: run.id})
    assert %{status: "interrupted"} = Workflows.get_run!(run.id)
  end

  defp reject_status(run_id, status) do
    Repo.query!("""
    ALTER TABLE workflow_runs
    ADD CONSTRAINT reject_workflow_test_status
    CHECK (id <> '#{run_id}' OR status <> '#{status}')
    """)
  end

  defp allow_status do
    Repo.query!("ALTER TABLE workflow_runs DROP CONSTRAINT reject_workflow_test_status")
  end
end
