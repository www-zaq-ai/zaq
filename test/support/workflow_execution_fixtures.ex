defmodule Zaq.TestSupport.WorkflowExecutionFixtures do
  @moduledoc false

  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.{Execution, StepRunner}
  alias Zaq.Engine.Workflows.Steps.HumanInTheLoop

  defmodule BlockingAction do
    @moduledoc false

    use Zaq.Engine.Workflows.Action,
      name: "workflow_execution_mode_blocking_action",
      schema: [caller: [type: :any, required: true], tag: [type: :string], observed: [type: :any]],
      output_schema: [done: [type: :boolean, required: true]]

    @impl true
    def run(%{caller: caller} = params, _context) do
      caller =
        if is_binary(caller),
          do: caller |> String.to_charlist() |> :erlang.list_to_pid(),
          else: caller

      case params do
        %{tag: tag, observed: observed} -> send(caller, {:step_observed, tag, observed, self()})
        %{tag: tag} -> send(caller, {:tagged_step_started, tag, self()})
        _ -> send(caller, {:step_started, self()})
      end

      receive do
        :finish -> {:ok, %{done: true}}
      end
    end
  end

  def execution_context(run_id, context \\ %{}) do
    {:ok, execution} = Execution.resolve(run_id)
    Map.put(context, :workflow_execution, %{execution | run: nil})
  end

  def run_step(%{run_id: run_id} = params, context \\ %{}) do
    StepRunner.run(params, execution_context(run_id, context))
  end

  def replay_workflow(scenario) do
    caller = self() |> :erlang.pid_to_list() |> List.to_string()

    first = %{
      name: "first",
      type: "action",
      module: inspect(BlockingAction),
      index: 0,
      params: %{caller: caller, tag: "first"}
    }

    last = %{first | name: "last", index: 2, params: %{caller: caller, tag: "last"}}
    review = %{name: "review", type: "action", module: inspect(HumanInTheLoop), index: 1}

    {nodes, edges} =
      case scenario do
        "review" ->
          {[first, review, last], [%{from: "first", to: "review"}, %{from: "review", to: "last"}]}

        "pause" ->
          {[first, last], [%{from: "first", to: "last"}]}
      end

    {:ok, workflow} =
      Workflows.create_workflow(%{name: "Replay after #{scenario}", nodes: nodes, edges: edges})

    workflow
  end
end
