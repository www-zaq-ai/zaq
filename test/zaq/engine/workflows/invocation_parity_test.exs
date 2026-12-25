defmodule Zaq.Engine.Workflows.InvocationParityTest do
  use Zaq.DataCase, async: true, group: :workflow_invocation_deadlines

  import Mox
  import Zaq.TestSupport.WorkflowExecutionFixtures, only: [replay_workflow: 1]

  alias Zaq.Engine.Workflows
  alias Zaq.Event

  setup do
    stub(Zaq.NodeRouterMock, :dispatch, fn event -> event end)
    %{event: Event.new(%{}, :engine)}
  end

  for mode <- [:persisted, :ephemeral] do
    @mode mode

    test "#{mode} output callers receive suspension and a fresh invocation replays completed work",
         %{event: event} do
      workflow = replay_workflow("pause")
      {:ok, run} = Workflows.create_run(workflow, event, %{}, mode: @mode)

      caller = Task.async(fn -> Workflows.start_run(run, return: :output, timeout_ms: 5_000) end)
      assert_receive {:tagged_step_started, "first", first}, 3_000
      send(first, :finish)
      assert_receive {:tagged_step_started, "last", _last}, 3_000

      assert {:ok, %{status: "paused"}} = Workflows.pause_run(run)
      assert {:suspended, %{status: "paused"}} = Task.await(caller)

      resumed =
        Task.async(fn -> Workflows.resume_run(run, return: :output, timeout_ms: 5_000) end)

      assert_receive {:tagged_step_started, "last", last}, 3_000
      send(last, :finish)

      assert Task.await(resumed) == {:ok, %{"done" => true}}
      refute_received {:tagged_step_started, "first", _replayed}
    end

    test "#{mode} steps consume one deadline instead of getting a fresh timeout", %{event: event} do
      workflow = replay_workflow("pause")
      {:ok, run} = Workflows.create_run(workflow, event, %{}, mode: @mode)

      caller = Task.async(fn -> Workflows.start_run(run, timeout_ms: 1_200) end)
      assert_receive {:tagged_step_started, "first", first}, 3_000
      Process.send_after(first, :finish, 550)
      assert_receive {:tagged_step_started, "last", last}, 3_000
      Process.send_after(last, :finish, 900)

      assert Task.await(caller, 5_000) == {:error, :timeout}
      refute Process.alive?(last)
    end
  end
end
