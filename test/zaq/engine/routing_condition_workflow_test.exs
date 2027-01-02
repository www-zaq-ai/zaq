defmodule Zaq.Engine.RoutingConditionWorkflowTest do
  use Zaq.DataCase, async: true

  alias Zaq.Engine.RoutingConditionWorkflow
  alias Zaq.Engine.RoutingWorkflowReferences
  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.Step.{Edge, Node}
  alias Zaq.Engine.Workflows.{Trigger, Workflow}

  @condition "Zaq.Agent.Tools.Workflow.Condition"

  test "validates the expanded graph and returns the direct and nested definition IDs" do
    leaf = save_workflow([condition("match")])
    middle = save_workflow([reference("nested", leaf)])
    root = save_workflow([reference("gate", middle)])

    assert {:ok, validated} = validate(root)
    assert Enum.sort(validated.workflow_ids) == Enum.sort([root.id, middle.id, leaf.id])

    assert %{"nodes" => [%{"name" => "gate/nested/match", "module" => @condition}]} =
             validated.snapshot
  end

  test "requires authorization for every definition" do
    leaf = save_workflow([condition("match")])
    root = save_workflow([reference("hidden", leaf)])

    assert {:error, :condition_workflow_unauthorized} = validate(root, &(&1 == root.id))
    assert {:error, :condition_workflow_unauthorized} = validate(root, fn _ -> nil end)
  end

  test "rejects inactive dependencies and unsafe steps after expansion" do
    inactive = save_workflow([condition("archived")], status: "archived")
    root = save_workflow([reference("inactive", inactive)])
    assert {:error, :condition_workflow_inactive} = validate(root)

    unsafe = %Node{
      name: "send",
      index: 0,
      type: "action",
      module: "Zaq.Agent.Tools.Workflow.DispatchEvent"
    }

    root = save_workflow([reference("unsafe", save_workflow([unsafe]))])
    assert {:error, {:condition_step_not_allowed, "unsafe/send"}} = validate(root)
  end

  test "rejects missing and cyclic references before executing anything" do
    missing = %Workflow{id: Ecto.UUID.generate()}
    root = save_workflow([reference("missing", missing)])
    assert {:error, :condition_workflow_not_found} = validate(root)

    root = %{root | nodes: [reference("cycle", root)]}
    assert {:error, :condition_workflow_cycle} = validate(root)
  end

  test "rejects unknown fields, wrong fact types and a terminal step that halts on false" do
    for {params, reason} <- [
          {%{"conditions" => [%{"key" => "channel_password", "value" => "value"}]},
           :unknown_routing_fact},
          {%{"conditions" => [%{"key" => "is_dm", "value" => "true"}]}, :invalid_routing_operand},
          {%{"on_fail" => "halt"}, :condition_terminal_output}
        ] do
      root = save_workflow([condition("match", params)])
      assert {:error, {^reason, _}} = validate(root)
    end
  end

  test "rejects edges that could override validated condition parameters" do
    nodes = [condition("first"), condition("last")]
    edge = %Edge{from: "first", to: "last", mapping: %{"on_fail" => "passed"}}
    workflow = save_workflow(nodes, edges: [edge])

    assert {:error, :condition_workflow_mapping_unsupported} = validate(workflow)
  end

  test "rejects a conditional edge inside a referenced workflow" do
    edge = %Edge{
      from: "first",
      to: "last",
      condition: %{"field" => "passed", "op" => "eq", "value" => true}
    }

    child = save_workflow([condition("first"), condition("last")], edges: [edge])
    root = save_workflow([reference("nested", child)])

    assert {:error, :condition_workflow_conditional_edge} = validate(root)
  end

  test "rejects a nonterminal condition that can halt before the decision" do
    edge = %Edge{from: "first", to: "last"}

    for mode <- [nil, "halt"] do
      workflow =
        save_workflow([condition("first", %{"on_fail" => mode}), condition("last")],
          edges: [edge]
        )

      assert {:error, {:condition_workflow_halting_step, "first"}} = validate(workflow)
    end
  end

  test "rejects overlarge graphs before expanding references" do
    workflow = save_workflow(Enum.map(1..65, &condition("condition_#{&1}")))
    assert {:error, :condition_workflow_too_large} = validate(workflow)
  end

  test "evaluates normalized facts in an ephemeral workflow without persisting runs" do
    workflow = save_workflow([condition("match")])
    assert {:ok, validated} = validate(workflow)

    for passed <- [true, false] do
      assert {:ok, ^passed} =
               RoutingConditionWorkflow.evaluate(
                 workflow,
                 validated,
                 %{"is_dm" => passed},
                 nil,
                 deadline()
               )
    end

    assert Workflows.list_runs(workflow.id) == []
  end

  test "rejects an exhausted budget and a changed snapshot before starting the workflow" do
    leaf = save_workflow([condition("match")])
    workflow = save_workflow([reference("gate", leaf)])
    assert {:ok, validated} = validate(workflow)

    assert {:error, :timeout} =
             RoutingConditionWorkflow.evaluate(
               workflow,
               validated,
               %{"is_dm" => true},
               nil,
               System.monotonic_time(:millisecond) - 1
             )

    Ecto.Changeset.change(leaf)
    |> Ecto.Changeset.put_embed(:nodes, [condition("changed")])
    |> Repo.update!()

    assert {:error, :condition_workflow_changed} =
             RoutingConditionWorkflow.evaluate(
               workflow,
               validated,
               %{"is_dm" => true},
               nil,
               deadline()
             )

    assert Workflows.list_runs(workflow.id) == []
  end

  test "builder creates independent condition definitions without exposing ownership on export" do
    params = %{
      "match" => "any",
      "conditions" => [%{"key" => "is_dm", "value" => true}]
    }

    assert {:ok, first} = RoutingConditionWorkflow.create_managed("First rule", params)
    assert {:ok, second} = RoutingConditionWorkflow.create_managed("Second rule", params)
    assert first.id != second.id
    assert first.managed_by == :incoming_routing
    assert first.status == "active"
    assert [%Node{params: %{"on_fail" => "continue"}}] = first.nodes
    assert Workflows.list_triggers_for_workflow(first.id) == []
    refute Map.has_key?(Workflows.export_workflow(first), "managed_by")
    assert {:error, :managed_workflow} = Workflows.assign_workflow_to_trigger(%Trigger{}, first)

    parent = save_workflow([reference("private", first)])
    assert {:error, :condition_workflow_not_found} = validate(parent)
  end

  test "draft and saved builder share start input, nested conditions and missing evidence" do
    conditions = [
      %{
        "match" => "all",
        "conditions" => [
          %{"key" => "has_text", "value" => true},
          %{"key" => "start.is_dm", "op" => "empty"}
        ]
      }
    ]

    for params <- [
          %{"conditions" => conditions},
          %{"conditions" => conditions, "input" => "start"}
        ] do
      assert {:ok, workflow} = RoutingConditionWorkflow.create_managed("Parity", params)
      assert {:ok, validated} = validate(workflow)
      assert {:ok, draft, draft_validation} = RoutingConditionWorkflow.prepare_builder(params)
      definition_count = Repo.aggregate(Workflow, :count)

      for {facts, expected} <- [
            {%{"has_text" => true}, true},
            {%{"has_text" => true, "is_dm" => false}, false},
            {%{}, false}
          ] do
        assert {:ok, ^expected} =
                 RoutingConditionWorkflow.evaluate(
                   draft,
                   draft_validation,
                   facts,
                   nil,
                   deadline()
                 )

        assert {:ok, ^expected} =
                 RoutingConditionWorkflow.evaluate(workflow, validated, facts, nil, deadline())
      end

      assert Repo.aggregate(Workflow, :count) == definition_count
      assert Workflows.list_runs(workflow.id) == []
    end
  end

  test "a downstream Condition can explicitly read the original start facts" do
    workflow =
      save_workflow(
        [
          condition("first", %{"conditions" => [%{"key" => "has_text", "value" => true}]}),
          %{condition("last", %{"input" => "start"}) | index: 1}
        ],
        edges: [%Edge{from: "first", to: "last"}]
      )

    assert {:ok, validated} = validate(workflow)

    assert {:ok, true} =
             RoutingConditionWorkflow.evaluate(
               workflow,
               validated,
               %{"is_dm" => true, "has_text" => false},
               nil,
               deadline()
             )
  end

  test "invalid and rolled-back builder writes leave no managed definition" do
    assert {:error, {:unknown_routing_fact, "secret"}} =
             RoutingConditionWorkflow.create_managed("Invalid", %{
               "conditions" => [%{"key" => "secret", "value" => true}]
             })

    assert {:error, id} =
             Repo.transact(fn ->
               {:ok, workflow} =
                 RoutingConditionWorkflow.create_managed("Rollback", %{
                   "conditions" => [%{"key" => "is_dm", "value" => true}]
                 })

               {:error, workflow.id}
             end)

    refute Repo.get(Workflow, id)
    refute Repo.get_by(Workflow, name: "Invalid")

    refute Ecto.Changeset.get_change(
             Workflow.changeset(%Workflow{}, %{
               name: "Ordinary",
               managed_by: :incoming_routing
             }),
             :managed_by
           )
  end

  test "the seeded compatibility policy is locked and evaluates through the real executor" do
    assert [%Workflow{locked: true} = workflow] =
             :default
             |> RoutingWorkflowReferences.locked_workflows()
             |> Map.values()
             |> Enum.filter(&(&1.managed_by == :incoming_routing_default))

    assert {:ok, validated} = validate(workflow)

    assert {:ok, true} =
             RoutingConditionWorkflow.evaluate(
               workflow,
               validated,
               %{"is_dm" => true},
               nil,
               deadline()
             )

    assert {:ok, false} =
             RoutingConditionWorkflow.evaluate(
               workflow,
               validated,
               %{"is_dm" => false},
               nil,
               deadline()
             )
  end

  test "persisted invocations cannot leave run history on the rollback seed" do
    workflow = Repo.get_by!(Workflow, managed_by: :incoming_routing_default)
    event = Zaq.Event.new(%{}, :engine)

    assert {:error, :workflow_ephemeral_only} = Workflows.create_run(workflow, event)
    assert {:error, :workflow_ephemeral_only} = Workflows.create_and_start_run(workflow, event)

    assert {:error, :workflow_ephemeral_only} =
             Workflows.create_run(workflow, event, %{},
               mode: :ephemeral,
               audit_destination: :database
             )

    assert Workflows.list_runs(workflow.id) == []
  end

  test "each offered routing operator accepts a correctly typed operand" do
    for {field, %{type: type, operators: operators}} <- RoutingConditionWorkflow.fact_catalog(),
        op <- operators do
      fact =
        case type do
          :boolean -> false
          :string_list -> ["audio"]
          {:enum, [first | _]} -> first
        end

      comparison =
        case op do
          op when op in ["empty", "not_empty"] -> %{"key" => field, "op" => op}
          "contains" -> %{"key" => field, "op" => op, "value" => hd(fact)}
          "in" -> %{"key" => field, "op" => op, "value" => [fact]}
          _ -> %{"key" => field, "op" => op, "value" => fact}
        end

      workflow = save_workflow([condition("match", %{"conditions" => [comparison]})])
      assert {:ok, _} = validate(workflow)
    end
  end

  defp deadline, do: System.monotonic_time(:millisecond) + 2_000

  defp validate(workflow, authorized? \\ fn _ -> true end) do
    RoutingConditionWorkflow.validate(workflow, &Repo.get(Workflow, &1), authorized?)
  end

  defp save_workflow(nodes, attrs \\ []) do
    Repo.insert!(
      struct!(Workflow, [name: "Routing eligibility", nodes: nodes, status: "active"] ++ attrs)
    )
  end

  defp condition(name, params \\ %{}) do
    defaults = %{"on_fail" => "continue", "conditions" => [%{"key" => "is_dm", "value" => true}]}

    %Node{
      name: name,
      index: 0,
      type: "action",
      module: @condition,
      params: Map.merge(defaults, params)
    }
  end

  defp reference(name, workflow) do
    %Node{name: name, index: 0, type: "workflow", params: %{"workflow_ref" => workflow.id}}
  end
end
