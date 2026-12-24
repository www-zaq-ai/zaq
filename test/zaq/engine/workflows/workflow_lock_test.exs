defmodule Zaq.Engine.Workflows.WorkflowLockTest do
  use Zaq.DataCase, async: true

  import Mox

  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.Test.OkAction
  alias Zaq.Event

  setup do
    stub(Zaq.NodeRouterMock, :dispatch, fn event -> event end)

    {:ok, workflow} =
      Workflows.create_workflow(%{
        name: "Programmatically managed",
        status: "active",
        nodes: [%{name: "finish", type: "action", module: inspect(OkAction), index: 0}]
      })

    %{workflow: workflow}
  end

  test "only dedicated calls can set the lock and repeat calls are idempotent", %{
    workflow: workflow
  } do
    refute workflow.locked
    assert {:ok, %{locked: true} = locked} = Workflows.lock_workflow(workflow)
    assert {:ok, ^locked} = Workflows.lock_workflow(workflow)
    assert {:error, :workflow_locked} = Workflows.update_workflow(workflow, %{locked: false})
    assert {:ok, %{locked: false} = unlocked} = Workflows.unlock_workflow(locked)
    assert {:ok, ^unlocked} = Workflows.unlock_workflow(locked)

    assert {:ok, updated} = Workflows.update_workflow(locked, %{name: "Renamed", locked: true})
    assert updated.name == "Renamed"
    refute updated.locked
  end

  test "a stale workflow cannot edit, change status, archive, or delete a locked definition", %{
    workflow: workflow
  } do
    event = Event.new(%{}, :engine)
    assert {:ok, run} = Workflows.create_run(workflow, event)
    assert {:ok, _locked} = Workflows.lock_workflow(workflow)
    assert {:error, :workflow_locked} = Workflows.update_workflow(workflow, %{name: "Changed"})
    assert {:error, :workflow_locked} = Workflows.update_workflow(workflow, %{status: "draft"})
    assert {:error, :workflow_locked} = Workflows.archive_workflow(workflow)
    assert {:error, :workflow_locked} = Workflows.delete_workflow(workflow)
    assert Workflows.get_workflow!(workflow.id).status == "active"
    assert Workflows.get_run!(run.id).workflow_id == workflow.id
  end

  test "a locked workflow runs in either mode and exports without copying the lock", %{
    workflow: workflow
  } do
    assert {:ok, locked} = Workflows.lock_workflow(workflow)
    event = Event.new(%{}, :engine)

    for mode <- [:persisted, :ephemeral] do
      assert {:ok, %{"value" => "done"}} =
               Workflows.create_and_start_run(locked, event, %{}, mode: mode, return: :output)
    end

    exported = Workflows.export_workflow(locked)
    refute Map.has_key?(exported, "locked")

    assert {:ok, %{locked: false}} =
             Workflows.import_workflow(Map.merge(exported, %{"name" => "Copy", "locked" => true}))
  end

  test "trigger management stays available while a workflow is locked", %{workflow: workflow} do
    assert {:ok, locked} = Workflows.lock_workflow(workflow)

    assert {:ok, trigger} =
             Workflows.create_trigger(%{
               trigger_type: "event",
               event_name: "test.lock.#{Ecto.UUID.generate()}"
             })

    assert {:ok, _link} = Workflows.assign_workflow_to_trigger(trigger, locked)
    assert {:ok, updated} = Workflows.update_trigger(trigger, %{enabled: false})
    assert [%{enabled: false}] = Workflows.list_triggers_for_workflow(locked.id)
    assert {:ok, _deleted} = Workflows.delete_trigger(updated)
    assert Workflows.list_triggers_for_workflow(locked.id) == []
  end
end
