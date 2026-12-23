defmodule Zaq.Engine.Workflows.InvocationOptionsTest do
  use Zaq.DataCase, async: true
  use ExUnitProperties

  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.Invocation
  alias Zaq.Engine.Workflows.Test.OkAction

  property "both return modes share the same deadline arithmetic" do
    check all(
            timeout_ms <- positive_integer(),
            started_ms <- integer(),
            return <- member_of([:run, :output])
          ) do
      assert {:ok, invocation} =
               Invocation.new([return: return, timeout_ms: timeout_ms], :sync, started_ms)

      assert invocation.return == return
      assert Invocation.remaining_ms(invocation, started_ms) == timeout_ms
      assert Invocation.remaining_ms(invocation, started_ms + timeout_ms - 1) == 1
      assert Invocation.remaining_ms(invocation, started_ms + timeout_ms + 1) == 0
    end
  end

  test "omitting a deadline leaves the budget unlimited" do
    assert {:ok, invocation} = Invocation.new([], :sync, -100)
    assert invocation.return == :run
    assert Invocation.remaining_ms(invocation, 100) == :infinity
  end

  test "large deadlines retain their full budget" do
    timeout_ms = Integer.pow(2, 64)
    assert {:ok, invocation} = Invocation.new([timeout_ms: timeout_ms], :async, -10)
    assert Invocation.remaining_ms(invocation, 0) == timeout_ms - 10
  end

  test "invalid invocation options are rejected before creating a run" do
    Mox.stub(Zaq.NodeRouterMock, :dispatch, fn event -> event end)

    {:ok, workflow} =
      Workflows.create_workflow(%{
        name: "Invocation option validation",
        nodes: [%{name: "finish", type: "action", module: inspect(OkAction), index: 0}],
        edges: []
      })

    for mode <- [:persisted, :ephemeral],
        {opts, reason} <- [
          {[timeout_ms: 0], {:invalid_timeout_ms, 0}},
          {[timeout_ms: :infinity], {:invalid_timeout_ms, :infinity}},
          {[return: :anything], {:invalid_return, :anything}},
          {[timeout_ms: 1, timeout_ms: 2], {:duplicate_invocation_option, :timeout_ms}},
          {[return: :run, return: :output], {:duplicate_invocation_option, :return}}
        ] do
      assert {:error, ^reason} =
               Workflows.create_and_start_run(workflow, %{}, %{}, [mode: mode] ++ opts)
    end

    assert Workflows.list_runs(workflow.id) == []
  end

  test "split start and resume validate options before resolving the run" do
    assert Workflows.start_run_async("missing", return: :output) ==
             {:error, :async_output_not_supported}

    assert Workflows.resume_run_async("missing", return: :output) ==
             {:error, :async_output_not_supported}

    assert Workflows.start_run("missing", timeout_ms: -1) == {:error, {:invalid_timeout_ms, -1}}
    assert Workflows.resume_run("missing", return: nil) == {:error, {:invalid_return, nil}}
  end
end
