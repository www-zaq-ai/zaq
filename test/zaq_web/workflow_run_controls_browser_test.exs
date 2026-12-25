defmodule ZaqWeb.WorkflowRunControlsBrowserTest do
  @moduledoc "Saved workflow run controls exercised through the real Back Office."
  use ZaqWeb.ConnCase, async: false

  import Mox
  import Zaq.AccountsFixtures

  alias Zaq.Accounts
  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.StepApproval
  alias Zaq.Engine.Workflows.Steps.HumanInTheLoop
  alias Zaq.Engine.Workflows.Test.{ErrorAction, NotifyThenBlock, OkAction, SignalListener}
  alias Zaq.Repo
  alias Zaq.TestSupport.HistoryBrowser

  @moduletag :real_browser
  @review_prompt "Confirm the supplier details before continuing."

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    stub(Zaq.NodeRouterMock, :find_node, fn _role -> node() end)
    stub(Zaq.NodeRouterMock, :dispatch, &Zaq.NodeRouter.dispatch/1)
    Zaq.DataCase.isolate_event_registry()
    start_supervised!(SignalListener)
    SignalListener.listen(self())

    users =
      for _ <- 1..2 do
        {:ok, admin} = Accounts.change_password(admin_fixture(), %{password: "StrongPass1!"})
        admin.username
      end

    review =
      create_workflow(
        "Review a supplier request",
        [
          step("review", HumanInTheLoop, 0, %{message: @review_prompt}),
          step("deliver", NotifyThenBlock, 1)
        ],
        [%{from: "review", to: "deliver"}]
      )

    pause = create_workflow("Pause a supplier workflow", [step("block", NotifyThenBlock, 0)])
    retry = create_workflow("Retry a supplier workflow", [step("check_supplier", ErrorAction, 0)])

    %{users: users, workflows: %{review: review, pause: pause, retry: retry}}
  end

  for engine <- ~w(chromium firefox webkit) do
    @tag browser_engine: engine
    @tag timeout: 180_000
    test "#{engine}: manual launch, persisted review, pause/resume and failed-run retry", %{
      users: users,
      workflows: workflows
    } do
      HistoryBrowser.run!(
        %{
          runner: "test/e2e/support/workflow-run-controls-browser.cjs",
          engine: unquote(engine),
          users: users,
          workflow_ids:
            Map.new(workflows, fn {scenario, workflow} -> {scenario, workflow.id} end),
          review_prompt: @review_prompt
        },
        fn stage, state -> checkpoint(stage, workflows, state) end
      )
    end
  end

  defp checkpoint("review-reloaded", %{review: workflow}, state) do
    [run] = Workflows.list_runs(workflow.id)
    assert run.status == "waiting"
    assert %{status: "pending"} = approval = Workflows.get_pending_approval(run)
    {%{}, Map.merge(state, %{review_run_id: run.id, approval_id: approval.id})}
  end

  defp checkpoint("approval-reached-downstream", _workflows, state) do
    assert_receive {:fork_running, worker}, 5_000
    assert %{status: "approved"} = Repo.get!(StepApproval, state.approval_id)
    assert %{status: "running"} = Workflows.get_run!(state.review_run_id)
    {%{}, Map.put(state, :review_worker, worker)}
  end

  defp checkpoint("conflicting-rejection", _workflows, state) do
    assert %{status: "approved"} = Repo.get!(StepApproval, state.approval_id)
    assert %{status: "running"} = Workflows.get_run!(state.review_run_id)
    refute_received {:fork_running, _worker}
    send(state.review_worker, :release)
    {%{}, state}
  end

  defp checkpoint("approval-finished", _workflows, state) do
    assert %{status: "completed"} = Workflows.get_run!(state.review_run_id)

    assert [
             %{step_name: "review", status: "completed"},
             %{step_name: "deliver", status: "completed"}
           ] =
             Workflows.list_step_runs(state.review_run_id)

    refute_received {:fork_running, _worker}
    {%{}, state}
  end

  defp checkpoint("rejection-finished", %{review: workflow}, state) do
    [run] = Enum.filter(Workflows.list_runs(workflow.id), &(&1.id != state.review_run_id))
    assert run.status == "failed"
    assert %{status: "rejected"} = Repo.get_by!(StepApproval, workflow_run_id: run.id)
    assert [%{step_name: "review", status: "failed"}] = Workflows.list_step_runs(run.id)
    refute_received {:fork_running, _worker}
    {%{}, state}
  end

  defp checkpoint("pause-running", %{pause: workflow}, state) do
    assert_receive {:fork_running, worker}, 5_000
    [%{status: "running", id: id}] = Workflows.list_runs(workflow.id)
    {%{}, Map.merge(state, %{pause_run_id: id, pause_worker: worker})}
  end

  defp checkpoint("pause-reloaded", _workflows, state) do
    assert %{status: "paused"} = Workflows.get_run!(state.pause_run_id)

    assert [%{step_name: "block", status: "paused"}] =
             Workflows.list_step_runs(state.pause_run_id)

    {%{}, state}
  end

  defp checkpoint("resume-running", _workflows, state) do
    assert_receive {:fork_running, worker}, 5_000
    refute worker == state.pause_worker
    assert %{status: "running"} = Workflows.get_run!(state.pause_run_id)
    send(worker, :release)
    {%{}, state}
  end

  defp checkpoint("resume-finished", %{pause: workflow}, state) do
    id = state.pause_run_id
    assert [%{id: ^id, status: "completed"}] = Workflows.list_runs(workflow.id)

    assert Enum.sort(Enum.map(Workflows.list_step_runs(id), & &1.status)) == [
             "completed",
             "paused"
           ]

    {%{}, state}
  end

  defp checkpoint("failed-before-retry", %{retry: workflow}, state) do
    [%{id: id, status: "failed"}] = Workflows.list_runs(workflow.id)

    assert {:ok, _workflow} =
             Workflows.update_workflow(workflow, %{nodes: [step("check_supplier", OkAction, 0)]})

    {%{}, Map.put(state, :failed_run_id, id)}
  end

  defp checkpoint("retry-finished", %{retry: workflow}, state) do
    failed_id = state.failed_run_id
    assert %{status: "failed"} = Workflows.get_run!(failed_id)
    assert [%{status: "failed"}] = Workflows.list_step_runs(failed_id)
    [retry] = Enum.filter(Workflows.list_runs(workflow.id), &(&1.id != failed_id))
    assert retry.status == "completed"

    assert [%{step_name: "check_supplier", results: %{"value" => "done"}}] =
             Workflows.list_step_runs(retry.id)

    {%{}, state}
  end

  defp create_workflow(name, nodes, edges \\ []) do
    {:ok, workflow} =
      Workflows.create_workflow(%{name: name, status: "active", nodes: nodes, edges: edges})

    workflow
  end

  defp step(name, module, index, params \\ %{}) do
    %{name: name, type: "action", module: inspect(module), index: index, params: params}
  end
end
