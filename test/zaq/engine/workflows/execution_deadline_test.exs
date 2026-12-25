defmodule Zaq.Engine.Workflows.ExecutionDeadlineTest do
  use Zaq.DataCase, async: true

  import Mox

  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.DatabaseState
  alias Zaq.Engine.Workflows.Execution
  alias Zaq.Engine.Workflows.Invocation
  alias Zaq.Engine.Workflows.StepRunner
  alias Zaq.Event
  alias Zaq.TestSupport.WorkflowExecutionFixtures.BlockingAction

  setup do
    stub(Zaq.NodeRouterMock, :dispatch, fn event -> event end)

    {:ok, workflow} =
      Workflows.create_workflow(%{
        name: "Deadline-aware workflow preparation",
        nodes: [%{name: "finish", type: "action", module: inspect(BlockingAction), index: 0}],
        edges: []
      })

    {:ok, run} = Workflows.create_run(workflow, Event.new(%{}, :engine))
    %{run: run}
  end

  test "a prebuilt graph is reused only with its original budget", %{run: run} do
    assert {:ok, ^run} = Workflows.ensure_prepared_dag(run, nil)

    deadline_ms = System.monotonic_time(:millisecond) + 10_000
    invocation = %Invocation{deadline_ms: deadline_ms}
    assert {:ok, prepared} = Workflows.ensure_prepared_dag(run, nil, invocation)
    assert prepared.prepared_dag_attempt != run.prepared_dag_attempt
    assert {:ok, ^prepared} = Workflows.ensure_prepared_dag(prepared, nil, invocation)
    assert {:ok, fresh} = Workflows.ensure_prepared_dag(prepared, nil)
    assert fresh.prepared_dag_attempt != prepared.prepared_dag_attempt
  end

  test "the deadline prevents starting a step after its budget has elapsed", %{run: pending} do
    attempt = pending.prepared_dag_attempt
    assert {:ok, run} = DatabaseState.claim(pending, attempt)
    invocation = %Invocation{deadline_ms: System.monotonic_time(:millisecond)}
    execution = Execution.persisted(run.id, run.audit_destination, attempt, invocation)

    assert catch_throw(StepRunner.run(params(run), %{workflow_execution: execution})) ==
             :execution_deadline_exceeded

    refute_received {:step_started, _worker}
    assert Workflows.list_step_runs(run.id) == []
  end

  test "a shorter step timeout still fails only the step", %{run: pending} do
    attempt = pending.prepared_dag_attempt
    assert {:ok, run} = DatabaseState.claim(pending, attempt)
    invocation = %Invocation{deadline_ms: System.monotonic_time(:millisecond) + 10_000}
    execution = Execution.persisted(run.id, run.audit_destination, attempt, invocation)

    assert StepRunner.run(Map.put(params(run), :timeout_ms, 50), %{workflow_execution: execution}) ==
             {:error, :timeout}

    assert [%{errors: %{"reason" => "timeout"}}] = Workflows.list_step_runs(run.id)
  end

  defp params(run) do
    %{
      wrapped_module: BlockingAction,
      run_id: run.id,
      step_name: "finish",
      step_index: 0,
      caller: self() |> :erlang.pid_to_list() |> List.to_string()
    }
  end
end
