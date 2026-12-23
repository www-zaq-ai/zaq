defmodule Zaq.Engine.Workflows.TerminalOutputTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Contracts.Record
  alias Zaq.Engine.Workflows.Invocation
  alias Zaq.Engine.Workflows.ResultCheckpoint
  alias Zaq.Engine.Workflows.Step.Run, as: StepRun
  alias Zaq.Engine.Workflows.WorkflowRun
  alias Zaq.Engine.Workflows.WorkflowRunAgent

  @output %Invocation{return: :output}

  property "selects the last authored completed leaf regardless of step row order" do
    check all(index <- integer(2..50), reverse? <- boolean()) do
      run = completed_run([node("first", 0), node("last", index), node("middle", 1)])

      steps = [
        completed_step("last", %{"value" => "wanted"}),
        completed_step("middle", %{"value" => "other"}),
        completed_step("first", %{"value" => "first"}),
        completed_step("last[0]", %{"value" => "fork"})
      ]

      assert WorkflowRunAgent.reply({:ok, run}, @output, fn ->
               if reverse?, do: Enum.reverse(steps), else: steps
             end) == {:ok, %{"value" => "wanted"}}
    end
  end

  test "a pruned leaf does not displace a completed leaf, and an interior step is never returned" do
    run =
      completed_run(
        [node("root", 0), node("taken", 1), node("pruned", 2)],
        [%{"from" => "root", "to" => "taken"}, %{"from" => "root", "to" => "pruned"}]
      )

    root = completed_step("root", %{value: "upstream"})
    assert reply(run, [root, completed_step("taken", %{})]) == {:ok, %{}}
    assert reply(run, [root]) == {:error, :terminal_output_unavailable}
  end

  test "stored and in-memory results return the same output with native Records" do
    record = %Record{id: "leaf-audio", kind: :file, content: "authorized"}

    native = %{
      items: [%{record: record, __cascade__: "user data inside the output"}],
      __cascade__: %{"previous" => %{"sensitive" => "upstream"}},
      __map_index__: 0
    }

    run = completed_run([node("leaf", 0)])
    stored = native |> Jason.encode!() |> Jason.decode!()
    checkpoint = ResultCheckpoint.metadata(native)

    expected =
      {:ok, %{"items" => [%{"record" => record, "__cascade__" => "user data inside the output"}]}}

    assert reply(run, [completed_step("leaf", native)]) == expected

    assert reply(run, [%{completed_step("leaf", stored) | result_checkpoint: checkpoint}]) ==
             expected
  end

  test "normalization refuses colliding keys" do
    run = completed_run([node("leaf", 0)])
    step = completed_step("leaf", %{nested: %{"value" => "text", value: "atom"}})
    assert reply(run, [step]) == {:error, {:ambiguous_terminal_output_key, "value"}}

    stored = completed_step("leaf", %{"nested" => %{"value" => "text"}})
    checkpoint = ResultCheckpoint.metadata(step.results)

    assert reply(run, [%{stored | result_checkpoint: checkpoint}]) ==
             {:error, {:ambiguous_terminal_output_key, "value"}}
  end

  test "projects suspension and run failures without fetching steps" do
    no_steps = fn -> flunk("this outcome must not fetch steps") end

    for status <- ["paused", "waiting"] do
      run = %WorkflowRun{status: status}
      assert WorkflowRunAgent.reply({:ok, run}, @output, no_steps) == {:suspended, run}
    end

    for {status, reason} <- [
          {"failed", :failed},
          {"incomplete", :incomplete},
          {"cancelled", :cancelled}
        ] do
      run = %WorkflowRun{status: status}
      assert WorkflowRunAgent.reply({:ok, run}, @output, no_steps) == {:error, {reason, run}}
    end

    error = {:error, {:map_over_limit, "map", 10, 5}}
    assert WorkflowRunAgent.reply(error, @output, no_steps) == error

    default_result = {:ok, completed_run([node("leaf", 0)])}
    assert WorkflowRunAgent.reply(default_result, %Invocation{}, no_steps) == default_result
  end

  defp reply(run, steps), do: WorkflowRunAgent.reply({:ok, run}, @output, fn -> steps end)

  defp completed_run(nodes, edges \\ []) do
    %WorkflowRun{status: "completed", steps_snapshot: %{"nodes" => nodes, "edges" => edges}}
  end

  defp node(name, index), do: %{"name" => name, "index" => index}

  defp completed_step(name, results) do
    %StepRun{step_name: name, status: "completed", results: results}
  end
end
