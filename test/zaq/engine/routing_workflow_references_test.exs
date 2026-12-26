defmodule Zaq.Engine.RoutingWorkflowReferencesTest do
  use Zaq.DataCase, async: false

  alias Zaq.Engine.{
    IncomingMessageRoutingRule,
    RoutingConditionWorkflow,
    RoutingWorkflowReferences
  }

  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.Step.Node
  alias Zaq.Engine.Workflows.Workflow

  @condition "Zaq.Agent.Tools.Workflow.Condition"
  @params %{"conditions" => [%{"key" => "is_dm", "value" => true}]}

  test "an implicit default keeps a shared composed dependency locked until the last reference" do
    child = workflow([condition()])
    first = workflow([reference(child)])
    second = workflow([reference(child)])
    rule = rule(second)

    assert {:ok, _} = RoutingWorkflowReferences.attach(:default, first.id, fn _ -> true end)
    assert {:ok, _} = RoutingWorkflowReferences.attach(rule.id, second.id, fn _ -> true end)
    assert Repo.reload!(child).locked
    assert Repo.reload!(first).locked
    assert Repo.reload!(second).locked

    assert {:ok, _} = RoutingWorkflowReferences.detach(rule.id, fn -> Repo.delete(rule) end)
    assert Repo.reload!(child).locked
    refute Repo.reload!(second).locked

    assert {:ok, :cleared} = RoutingWorkflowReferences.detach(:default, fn -> {:ok, :cleared} end)
    refute Repo.reload!(child).locked
    refute Repo.reload!(first).locked
  end

  test "reassignment disposes only the detached routing-managed workflow" do
    {:ok, generated} = RoutingConditionWorkflow.create_managed("Generated", @params)
    external = workflow([condition()])
    rule = rule(generated)
    assert {:ok, _} = RoutingWorkflowReferences.attach(rule.id, generated.id, fn _ -> true end)

    assert {:ok, _} =
             RoutingWorkflowReferences.transact(fn ->
               with {:ok, updated_rule} <-
                      rule
                      |> Ecto.Changeset.change(condition_workflow_id: external.id)
                      |> Repo.update() do
                 RoutingWorkflowReferences.attach(updated_rule.id, external.id, fn _ -> true end)
               end
             end)

    refute Repo.get(Workflow, generated.id)
    assert Repo.reload!(external).locked
  end

  test "an unowned lock or a denied dependency cannot become a routing reference" do
    child = workflow([condition()])
    root = workflow([reference(child)])
    rule = rule(root)

    assert {:error, :condition_workflow_unauthorized} =
             RoutingWorkflowReferences.attach(rule.id, root.id, &(&1 == root.id))

    refute Repo.reload!(root).locked
    {:ok, _} = Workflows.lock_workflow(child)

    assert {:error, :condition_workflow_lock_unowned} =
             RoutingWorkflowReferences.attach(rule.id, root.id, fn _ -> true end)

    assert Repo.reload!(child).locked
    refute Repo.reload!(root).locked
  end

  test "a failed rule transaction rolls back ownership and its locks" do
    workflow = workflow([condition()])
    rule = rule(workflow)

    assert {:error, :conflict} =
             RoutingWorkflowReferences.transact(fn ->
               assert {:ok, _} =
                        RoutingWorkflowReferences.attach(rule.id, workflow.id, fn _ -> true end)

               {:error, :conflict}
             end)

    refute Repo.reload!(workflow).locked
    refute Repo.get_by(RoutingWorkflowReferences, rule_id: rule.id)
  end

  defp condition do
    %Node{
      name: "eligible",
      type: "action",
      index: 0,
      module: @condition,
      params: Map.put(@params, "on_fail", "continue")
    }
  end

  defp reference(workflow) do
    %Node{name: "nested", type: "workflow", index: 0, params: %{"workflow_ref" => workflow.id}}
  end

  defp workflow(nodes),
    do: Repo.insert!(%Workflow{name: "Eligibility", status: "active", nodes: nodes})

  defp rule(workflow) do
    Repo.insert!(%IncomingMessageRoutingRule{
      routing_mode: :none,
      condition_mode: :workflow,
      condition_workflow_id: workflow.id,
      position: 1
    })
  end
end

defmodule Zaq.Engine.RoutingWorkflowReferenceConcurrencyTest do
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Zaq.Engine.{IncomingMessageRoutingRule, RoutingWorkflowReferences}
  alias Zaq.Engine.Workflows.Step.Node
  alias Zaq.Engine.Workflows.Workflow
  alias Zaq.Repo

  test "a concurrent attach stays locked when the previous rule is detached" do
    {workflow, person, old_rule, new_rule} = Sandbox.unboxed_run(Repo, &prepare_rules/0)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        for id <- [old_rule.id, new_rule.id], rule = Repo.get(IncomingMessageRoutingRule, id) do
          assert {:ok, _} = RoutingWorkflowReferences.detach(id, fn -> Repo.delete(rule) end)
        end

        Repo.delete!(Repo.reload!(workflow))
        Repo.delete!(person)
      end)
    end)

    detach =
      Task.async(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          RoutingWorkflowReferences.detach(old_rule.id, fn -> Repo.delete(old_rule) end)
        end)
      end)

    attach =
      Task.async(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          RoutingWorkflowReferences.attach(new_rule.id, workflow.id, fn _ -> true end)
        end)
      end)

    assert {:ok, _} = Task.await(detach)
    assert {:ok, _} = Task.await(attach)
    assert Sandbox.unboxed_run(Repo, fn -> Repo.reload!(workflow).locked end)
  end

  defp prepare_rules do
    condition = %Node{
      name: "eligible",
      index: 0,
      type: "action",
      module: "Zaq.Agent.Tools.Workflow.Condition",
      params: %{"on_fail" => "continue", "conditions" => [%{"key" => "is_dm", "value" => true}]}
    }

    workflow =
      Repo.insert!(%Workflow{
        name: "Concurrent eligibility",
        status: "active",
        nodes: [condition]
      })

    person = Repo.insert!(%Zaq.Accounts.Person{full_name: "Routing race"})

    old_rule = insert_rule(workflow.id, person.id, 1)
    new_rule = insert_rule(workflow.id, person.id, 2)
    assert {:ok, _} = RoutingWorkflowReferences.attach(old_rule.id, workflow.id, fn _ -> true end)
    {workflow, person, old_rule, new_rule}
  end

  defp insert_rule(workflow_id, person_id, position) do
    Repo.insert!(%IncomingMessageRoutingRule{
      person_id: person_id,
      routing_mode: :none,
      condition_mode: :workflow,
      condition_workflow_id: workflow_id,
      position: position
    })
  end
end
