defmodule Zaq.Engine.RoutingWorkflowReferencesTest do
  use Zaq.DataCase, async: false

  alias Zaq.Channels.RetrievalChannel

  alias Zaq.Engine.{
    Api,
    ChannelConfig,
    IncomingMessageRouting,
    IncomingMessageRoutingRule,
    RoutingConditionWorkflow,
    RoutingWorkflowReferences
  }

  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.Step.Node
  alias Zaq.Engine.Workflows.Workflow
  alias Zaq.Event

  @condition "Zaq.Agent.Tools.Workflow.Condition"
  @params %{"conditions" => [%{"key" => "is_dm", "value" => true}]}

  test "an implicit default keeps a shared composed dependency locked after a rule is deleted" do
    child = workflow([condition()])
    root = workflow([reference(child)])
    rule = rule(root)

    assert {:ok, child} = Workflows.lock_workflow(child)
    Repo.insert!(%RoutingWorkflowReferences{workflow_id: child.id})

    assert {:ok, _} = RoutingWorkflowReferences.attach(rule.id, root.id, fn _ -> true end)
    assert Repo.reload!(child).locked
    assert Repo.reload!(root).locked

    assert {:ok, _} = RoutingWorkflowReferences.detach(rule.id, fn -> Repo.delete(rule) end)
    assert Repo.reload!(child).locked
    refute Repo.reload!(root).locked
    assert Map.has_key?(RoutingWorkflowReferences.locked_workflows(:default), child.id)
  end

  test "deleting the last saved rule releases a shared composed dependency" do
    child = workflow([condition()])
    first = workflow([reference(child)])
    second = workflow([reference(child)])
    first_rule = rule(first)
    second_rule = rule(second, 2)

    assert {:ok, _} = RoutingWorkflowReferences.attach(first_rule.id, first.id, fn _ -> true end)

    assert {:ok, _} =
             RoutingWorkflowReferences.attach(second_rule.id, second.id, fn _ -> true end)

    assert Repo.reload!(child).locked

    assert {:ok, _} =
             RoutingWorkflowReferences.detach(second_rule.id, fn -> Repo.delete(second_rule) end)

    assert Repo.reload!(child).locked
    refute Repo.reload!(second).locked

    assert {:ok, _} =
             RoutingWorkflowReferences.detach(first_rule.id, fn -> Repo.delete(first_rule) end)

    refute Repo.reload!(child).locked
    refute Repo.reload!(first).locked
  end

  test "a prepared preview link must still have an available and authorized graph" do
    child = workflow([condition()])
    root = workflow([reference(child)])
    allowed? = fn _ -> true end

    assert {:ok, workflow, validated} = RoutingWorkflowReferences.prepare_link(root.id, allowed?)

    assert {:ok, ^workflow} =
             RoutingWorkflowReferences.current_preview_link(workflow, validated, allowed?)

    assert {:error, :condition_workflow_unavailable} =
             RoutingWorkflowReferences.current_preview_link(
               workflow,
               validated,
               &(&1 != child.id)
             )

    child |> Ecto.Changeset.change(status: "archived") |> Repo.update!()

    assert {:error, :condition_workflow_unavailable} =
             RoutingWorkflowReferences.current_preview_link(workflow, validated, allowed?)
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

  test "routing-owned workflows run ephemerally and leave no stored history on cleanup" do
    {:ok, workflow} = RoutingConditionWorkflow.create_managed("Generated", @params)
    rule = rule(workflow)
    assert {:ok, _} = RoutingWorkflowReferences.attach(rule.id, workflow.id, fn _ -> true end)
    event = Event.new(%{}, :engine)

    assert {:error, :workflow_ephemeral_only} = Workflows.create_run(workflow, event)
    assert {:error, :workflow_ephemeral_only} = Workflows.create_and_start_run(workflow, event)

    assert {:error, :workflow_ephemeral_only} =
             Workflows.create_run(workflow, event, %{},
               mode: :ephemeral,
               audit_destination: :database
             )

    assert {:ok, validated} =
             RoutingConditionWorkflow.validate(workflow, fn _ -> nil end, fn _ -> true end)

    deadline = System.monotonic_time(:millisecond) + 2_000

    assert {:ok, result} =
             RoutingConditionWorkflow.evaluate(workflow, validated, %{}, nil, deadline)

    assert is_boolean(result)
    assert Workflows.list_runs(workflow.id) == []

    assert {:ok, _} = IncomingMessageRouting.delete_saved_rule(rule)
    refute Repo.get(Workflow, workflow.id)
  end

  test "independently authored routing workflows still allow persisted runs" do
    Mox.stub(Zaq.NodeRouterMock, :dispatch, fn %Event{} = event -> event end)
    workflow = workflow([condition()])
    rule = rule(workflow)
    assert {:ok, _} = RoutingWorkflowReferences.attach(rule.id, workflow.id, fn _ -> true end)

    assert {:ok, run} = Workflows.create_run(Repo.reload!(workflow), Event.new(%{}, :engine))
    assert {:ok, _} = IncomingMessageRouting.delete_saved_rule(rule)
    refute Repo.reload!(workflow).locked
    assert Workflows.get_run!(run.id).workflow_id == workflow.id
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

  test "retrieval removal releases only rules belonging to the deleted channel" do
    config =
      Repo.insert!(%ChannelConfig{
        kind: "retrieval",
        provider: "mattermost",
        name: "Chat",
        url: "https://example.test",
        token: ""
      })

    channel =
      Repo.insert!(%RetrievalChannel{
        channel_config_id: config.id,
        channel_id: "room",
        channel_name: "Test room",
        team_id: "team",
        team_name: "Test team"
      })

    person = Repo.insert!(%Zaq.Accounts.Person{full_name: "Rule owner"})
    managed = create_managed_condition()
    shared = workflow([condition()])
    ordinary = retrieval_rule(config.id, channel.id, nil, managed)
    personal = retrieval_rule(config.id, channel.id, person.id, shared)
    retained = rule(shared)
    assert {:ok, _} = RoutingWorkflowReferences.attach(retained.id, shared.id, fn _ -> true end)

    user = Zaq.AccountsFixtures.admin_fixture(%{must_change_password: false})
    actor = %{provider: "bo", user_id: user.id}
    request = %{channel_config_id: config.id, retrieval_channel_id: channel.id}

    assert {:error, :unauthorized} = remove_retrieval(request, nil)

    wrong_config = %{request | channel_config_id: config.id + 1}
    assert {:error, :retrieval_channel_not_found} = remove_retrieval(wrong_config, actor)
    assert Repo.get(RetrievalChannel, channel.id)
    assert Repo.reload!(managed).locked

    assert {:error, :rollback} =
             Repo.transact(fn ->
               assert {:ok, _} = remove_retrieval(request, actor)
               {:error, :rollback}
             end)

    assert Repo.reload(managed).locked
    assert Repo.reload(ordinary)
    assert Repo.reload(personal)
    assert Repo.reload(channel)

    assert {:ok, %{channel_name: "Test room"}} = remove_retrieval(request, actor)
    refute Repo.get(RetrievalChannel, channel.id)
    refute Repo.reload(ordinary)
    refute Repo.reload(personal)
    refute Repo.reload(managed)
    assert Repo.reload!(shared).locked
    assert Repo.reload(retained)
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

  defp rule(workflow, position \\ 1) do
    Repo.insert!(%IncomingMessageRoutingRule{
      routing_mode: :none,
      condition_mode: :workflow,
      condition_workflow_id: workflow.id,
      position: position
    })
  end

  defp create_managed_condition do
    {:ok, workflow} = RoutingConditionWorkflow.create_managed("Retrieval rule", @params)
    workflow
  end

  defp retrieval_rule(config_id, channel_id, person_id, workflow) do
    coords = %{
      channel_config_id: config_id,
      retrieval_channel_id: channel_id,
      person_id: person_id
    }

    {:ok, rule} =
      IncomingMessageRouting.upsert_rule(
        %IncomingMessageRoutingRule{},
        Map.merge(coords, %{
          routing_mode: :none,
          condition_mode: :workflow,
          condition_workflow_id: workflow.id,
          position: 1
        })
      )

    assert {:ok, _} = RoutingWorkflowReferences.attach(rule.id, workflow.id, fn _ -> true end)
    rule
  end

  defp remove_retrieval(request, actor) do
    request
    |> Event.new(:engine, actor: actor, opts: [confidential: true])
    |> Api.handle_event(:remove_retrieval_channel, %{})
    |> Map.fetch!(:response)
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
