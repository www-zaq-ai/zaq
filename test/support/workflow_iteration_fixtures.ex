defmodule Zaq.TestSupport.WorkflowIterationFixtures do
  @moduledoc false

  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.{Step, Workflow}
  alias Zaq.Repo

  defmodule Record do
    @moduledoc false
    use Zaq.Engine.Workflows.Action,
      name: "test_iterate_record",
      schema: Zoi.object(%{value: Zoi.any(), phase: Zoi.string() |> Zoi.optional()}),
      output_schema: Zoi.object(%{value: Zoi.any()})

    @impl true
    def run(params, context) do
      observation = {:iteration, Map.get(params, :phase, "body"), params.value}

      case context.source_request do
        %{"observation_topic" => topic} ->
          Phoenix.PubSub.broadcast(Zaq.PubSub, topic, observation)

        _ ->
          send(self(), observation)
      end

      if params.value == "fail", do: {:error, :test_failure}, else: {:ok, %{value: params.value}}
    end
  end

  # Map is an internal lowering target. Fixtures insert it directly to exercise
  # capabilities the authoring changeset does not expose.
  def insert_workflow(name, nodes, edges) do
    Repo.insert!(%Workflow{
      name: "#{name} #{System.unique_integer([:positive])}",
      status: "active",
      nodes: Enum.map(nodes, &struct(Step.Node, &1)),
      edges: Enum.map(edges, &struct(Step.Edge, &1))
    })
  end

  def insert_map_workflow(name, emit_module, map_params) do
    insert_workflow(
      name,
      [
        %{name: "emit", type: "action", module: emit_module, params: %{}, index: 0},
        %{name: "m", type: "map", params: map_params, index: 1}
      ],
      [%{from: "emit", to: "m"}]
    )
  end

  def strategy_workflow(strategy, body_module \\ "Zaq.Engine.Workflows.Test.FailEvenN") do
    insert_map_workflow("MapStrategy", "Zaq.Engine.Workflows.Test.EmitItems", %{
      "over" => "items",
      "strategy" => strategy,
      "body" => [
        %{"name" => "fail", "type" => "action", "module" => body_module, "params" => %{}}
      ]
    })
  end

  def execute_iteration(
        items,
        strategy \\ "skip_and_continue",
        record_module \\ Record,
        event \\ nil,
        opts \\ []
      ) do
    {:ok, workflow} =
      Workflows.create_workflow(%{
        name: "Iterate #{System.unique_integer([:positive])}",
        status: "active",
        nodes: [
          %{
            name: "source",
            type: "action",
            module: "Zaq.Engine.Workflows.Test.CaptureValue",
            params: %{"value" => items},
            index: 0
          },
          %{
            name: "loop",
            type: "action",
            module: "Zaq.Agent.Tools.Workflow.Iterate",
            index: 1,
            params: %{
              "strategy" => strategy,
              "process" => [Map.put(body("body", %{}), "module", inspect(record_module))],
              "post_process" => [body("tail", %{"value" => "body.value"})]
            }
          },
          %{
            name: "after",
            type: "action",
            module: "Zaq.Engine.Workflows.Test.CaptureValue",
            params: %{},
            index: 2
          }
        ],
        edges: [
          %{from: "source", to: "loop", mapping: %{"items" => "source.captured"}},
          %{from: "loop", to: "after", mapping: %{"value" => "source.captured"}}
        ]
      })

    event = event || %{"assigns" => %{}, "trace_id" => Ecto.UUID.generate()}
    {:ok, run} = Workflows.create_run(workflow, event, %{}, opts)
    {:ok, finished} = Workflows.start_run(run)
    finished
  end

  defp body(name, mapping) do
    %{
      "name" => name,
      "type" => "action",
      "module" => inspect(Record),
      "params" => %{"phase" => name},
      "mapping" => mapping
    }
  end

  def observations do
    receive do
      {:iteration, phase, value} -> [{phase, value} | observations()]
    after
      0 -> []
    end
  end
end
