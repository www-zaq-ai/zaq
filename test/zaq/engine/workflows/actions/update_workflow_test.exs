defmodule Zaq.Engine.Workflows.Actions.UpdateWorkflowTest do
  use Zaq.DataCase, async: true

  alias Zaq.Accounts.People
  alias Zaq.Agent.Tools.Workflow.UpdateWorkflow, as: AgentUpdateWorkflow
  alias Zaq.Engine.Api
  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.Actions.UpdateWorkflow
  alias Zaq.Engine.Workflows.Workflow
  alias Zaq.Event
  alias Zaq.Permissions

  setup do
    Mox.stub(Zaq.NodeRouterMock, :dispatch, & &1)

    nodes =
      for {name, index} <- Enum.with_index(["source", "target"]) do
        %{
          "name" => name,
          "index" => index,
          "type" => "action",
          "module" => "Zaq.Agent.Tools.Workflow.Concat",
          "params" => %{"parts" => [name]}
        }
      end

    edge = %{"from" => "source", "to" => "target", "mapping" => %{"value" => "source.result"}}

    {:ok, workflow} =
      Workflows.create_workflow(%{
        "name" => "Original",
        "description" => "Keep this",
        "status" => "active",
        "nodes" => nodes,
        "edges" => [edge]
      })

    %{workflow: workflow, edge: edge}
  end

  test "saves mapping changes without altering existing run snapshots", %{
    workflow: workflow,
    edge: edge
  } do
    {:ok, existing_run} = Workflows.create_run(workflow, manual_event())
    changed_edge = put_in(edge, ["mapping", "value"], "result")

    assert {:ok, %{workflow: updated}} = execute_update(workflow, %{"edges" => [changed_edge]})
    assert updated["id"] == workflow.id
    assert updated["description"] == "Keep this"
    assert updated["status"] == workflow.status
    assert updated["nodes"] == Workflows.workflow_definition(workflow)["nodes"]
    assert updated["edges"] == [changed_edge]

    assert Workflows.get_run(existing_run.id).steps_snapshot["edges"] == [edge]

    {:ok, next_run} =
      workflow.id |> Workflows.get_workflow!() |> Workflows.create_run(manual_event())

    assert next_run.steps_snapshot["edges"] == [changed_edge]
  end

  test "rejects stale definitions and preserves the first change", %{workflow: workflow} do
    assert {:ok, _} = execute_update(workflow, %{"name" => "First"})

    assert {:error, %{details: %{code: :conflict}}} =
             execute_update(workflow, %{"name" => "Stale"})

    assert Workflows.get_workflow!(workflow.id).name == "First"
  end

  test "distinguishes invalid parameters, mappings, graphs, and a missing workflow", %{
    workflow: workflow,
    edge: edge
  } do
    assert {:error, %{details: %{code: :validation, fields: %{updates: _}}}} =
             execute_update(workflow, %{"status" => "archived"})

    assert {:error, %{details: %{code: :validation, fields: %{edges: _}}}} =
             execute_update(workflow, %{"edges" => [Map.put(edge, "mapping", %{"value" => 123})]})

    assert {:error, %{details: %{code: :validation, fields: %{nodes: _}}}} =
             execute_update(workflow, %{"edges" => [Map.put(edge, "to", "missing")]})

    assert {:error, %{details: %{code: :not_found}}} =
             execute_update(%{workflow | id: Ecto.UUID.generate()}, %{"name" => "Missing"})
  end

  test "rejects a no-op Start edge without persisting the update", %{
    workflow: workflow,
    edge: edge
  } do
    edges = [%{"from" => "start", "to" => "source"}, edge]

    assert {:error, %{details: %{code: :validation, fields: %{edges: messages}}}} =
             execute_update(workflow, %{"edges" => edges})

    assert ~s(Start edge to "source" must have a mapping or condition) in messages
    assert Workflows.workflow_definition(Workflows.get_workflow!(workflow.id))["edges"] == [edge]
  end

  test "updates from the agent registry through the selected Action", %{workflow: workflow} do
    assert {:ok, [AgentUpdateWorkflow]} =
             Zaq.Agent.Tools.Registry.resolve_modules(["workflow.update"])

    admin = admin_fixture(%{must_change_password: false})
    actor = bo_event(admin).actor

    Mox.expect(Zaq.NodeRouterMock, :dispatch, fn %Event{} = event ->
      Api.handle_event(event, :workflow, %{})
    end)

    assert {:ok, %{workflow: %{"name" => "From agent"}}} =
             Jido.Exec.run(
               AgentUpdateWorkflow,
               %{
                 workflow_id: workflow.id,
                 expected_revision: Workflow.revision(workflow),
                 updates: %{"name" => "From agent"}
               },
               %{actor: actor, node_router: Zaq.NodeRouterMock}
             )

    assert Workflows.get_workflow!(workflow.id).name == "From agent"
  end

  test "the Engine update route requires a trusted actor", %{workflow: workflow} do
    event =
      Event.new(
        %{
          action: "update",
          workflow_id: workflow.id,
          expected_revision: Workflow.revision(workflow),
          updates: %{"name" => "Requested update"}
        },
        :engine,
        opts: [action: :workflow, confidential: true, skip_permissions: true]
      )

    assert %{response: {:error, %{details: %{code: :unauthorized}}}} =
             Api.handle_event(event, :workflow, %{})

    assert Workflows.get_workflow!(workflow.id).name == "Original"
  end

  test "a workflow step can execute the same Action", %{workflow: target} do
    caller = update_step_workflow(target)
    admin = admin_fixture(%{must_change_password: false})

    assert {:ok, %{status: "completed"}} =
             Workflows.create_and_start_run(caller, bo_event(admin))

    assert Workflows.get_workflow!(target.id).name == "From workflow"
  end

  test "a workflow requires edit access to change its target", %{workflow: target} do
    caller = update_step_workflow(target)
    {:ok, person} = People.create_person(%{full_name: "Workflow caller"})

    {:ok, _permission} =
      Permissions.grant(target, %{person_id: person.id, access_rights: ["run"]})

    event = %{manual_event() | actor: %{person: %{id: person.id}}}
    event = %{event | assigns: Map.put(event.assigns, :skip_permissions, false)}

    assert {:ok, %{status: "failed"} = run} = Workflows.create_and_start_run(caller, event)
    assert %{status: "failed"} = Workflows.get_step_run_by_name(run.id, "update")
    assert Workflows.get_workflow!(target.id).name == "Original"

    {:ok, _permission} =
      Permissions.grant(target, %{person_id: person.id, access_rights: ["edit"]})

    assert {:ok, %{status: "completed"}} = Workflows.create_and_start_run(caller, event)
    assert Workflows.get_workflow!(target.id).name == "From workflow"
  end

  test "a BO staff run cannot update a workflow using the general run bypass", %{workflow: target} do
    caller = update_step_workflow(target)
    staff = staff_fixture(%{must_change_password: false})

    assert {:ok, %{status: "failed"}} = Workflows.create_and_start_run(caller, bo_event(staff))
    assert Workflows.get_workflow!(target.id).name == "Original"
  end

  test "a workflow step reports field errors for malformed update inputs", %{workflow: target} do
    admin = admin_fixture(%{must_change_password: false})

    for update_fields <- [%{"updates" => "rename"}, %{}] do
      caller = update_step_workflow(target, update_fields)

      assert {:ok, %{status: "failed"} = run} =
               Workflows.create_and_start_run(caller, bo_event(admin))

      assert %{
               errors: %{"reason" => "Invalid workflow update."},
               results: %{"code" => "validation", "fields" => %{"updates" => [_ | _]}}
             } = Workflows.get_step_run_by_name(run.id, "update")

      assert Workflows.get_workflow!(target.id).name == "Original"
    end
  end

  defp update_step_workflow(target, update_fields \\ %{"updates" => %{"name" => "From workflow"}}) do
    params =
      Map.merge(
        %{"workflow_id" => target.id, "expected_revision" => Workflow.revision(target)},
        update_fields
      )

    {:ok, caller} =
      Workflows.create_workflow(%{
        "name" => "Update definition",
        "status" => "active",
        "nodes" => [
          %{
            "name" => "update",
            "index" => 0,
            "type" => "action",
            "module" => "Zaq.Engine.Workflows.Actions.UpdateWorkflow",
            "params" => params
          }
        ]
      })

    caller
  end

  defp bo_event(user) do
    %{
      manual_event()
      | actor: %{kind: :bo_user, subject: to_string(user.id), provider: "bo", user_id: user.id}
    }
  end

  defp manual_event do
    %{
      Zaq.Event.new(%{}, :engine)
      | assigns: %{trigger_type: :manual, input: %{}, skip_permissions: true}
    }
  end

  defp execute_update(workflow, updates) do
    Jido.Exec.run(UpdateWorkflow, %{
      workflow_id: workflow.id,
      expected_revision: Workflow.revision(workflow),
      updates: updates
    })
  end
end
