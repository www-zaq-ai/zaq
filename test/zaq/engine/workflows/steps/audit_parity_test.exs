defmodule Zaq.Engine.Workflows.Steps.AuditParityTest do
  use Zaq.DataCase, async: false

  import Zaq.TestSupport.WorkflowAuditParity
  import Zaq.TestSupport.WorkflowIterationFixtures

  alias Zaq.Engine.Workflows
  alias Zaq.TestSupport.WorkflowIterationFixtures.Record

  setup do
    stub(Zaq.NodeRouterMock, :dispatch, fn event -> event end)
    :ok
  end

  test "iteration emits the same ordered effects and isolated failures in both modes" do
    topic = "iterate-effects:#{Ecto.UUID.generate()}"
    Phoenix.PubSub.subscribe(Zaq.PubSub, topic)
    event = Zaq.Event.new(%{"observation_topic" => topic}, :engine)
    expected = [{"body", 2}, {"tail", 2}, {"body", "fail"}, {"body", 2}, {"tail", 2}]

    for opts <- audit_configurations() do
      run = execute_iteration([2, "fail", 2], "skip_and_continue", Record, event, opts)
      assert run.status == "completed"
      assert observations() == expected
      assert_audit_retention(run, opts)

      assert Enum.any?(
               run.log_summary.timeline,
               &match?(%{step_name: "loop/body[1]", status: "failed_fatal"}, &1)
             )
    end
  end

  test "retry and failure strategies produce the same fork outcomes across execution modes" do
    scenarios = [
      {"retry", "Zaq.Engine.Workflows.Test.FlakyTwice", "completed",
       [{"m", "completed"}, {"m/fail[1]", "completed"}]},
      {"skip_and_continue", "Zaq.Engine.Workflows.Test.FailEvenN", "completed",
       [{"m", "completed"}, {"m/fail[1]", "failed_fatal"}]},
      {"fail_workflow", "Zaq.Engine.Workflows.Test.FailEvenN", "failed",
       [{"m/fail[1]", "failed"}]}
    ]

    event = Zaq.Event.new(nil, :engine, assigns: %{"trigger_type" => "manual"})

    for {strategy, action, status, expected} <- scenarios do
      workflow = strategy_workflow(strategy, action)

      for opts <- audit_configurations() do
        assert {:ok, %{status: ^status, log_summary: %{timeline: timeline}} = finished} =
                 Workflows.create_and_start_run(workflow, event, %{}, opts)

        steps = Enum.map(timeline, &{&1.step_name, &1.status})
        assert Enum.all?(expected, &(&1 in steps))
        assert_audit_retention(finished, opts)
      end
    end
  end
end
