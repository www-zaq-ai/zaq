defmodule Zaq.Agent.Tools.Workflow.UpdateWorkflow do
  @moduledoc "Routes workflow updates requested by configured agents to Engine."

  alias Zaq.Contracts.WorkflowUpdate
  alias Zaq.Event
  alias Zaq.NodeRouter

  use Jido.Action,
    name: "update_workflow",
    description: "Update an existing workflow using its current definition revision",
    schema: WorkflowUpdate.input_schema(),
    output_schema: WorkflowUpdate.output_schema()

  @impl Jido.Action
  def run(params, context) do
    router = context[:node_router] || NodeRouter

    request =
      params
      |> Map.take([:workflow_id, :expected_revision, :updates])
      |> Map.put(:action, "update")

    event =
      Event.new(request, :engine,
        actor: context[:actor],
        opts: [action: :workflow, confidential: true]
      )

    router.dispatch(event).response
  end
end
