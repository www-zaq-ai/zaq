defmodule Zaq.Agent.WorkflowUpdateIntegrationTest do
  use Zaq.DataCase, async: false

  alias Zaq.Accounts.People
  alias Zaq.Agent.Executor
  alias Zaq.Engine.Messages.Incoming
  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.Workflow
  alias Zaq.TestSupport.{IntegrationAgent, MultiAgentOpenAIStub, OpenAIStub, ToolCallingLLMStub}

  setup do
    Mox.stub(Zaq.NodeRouterMock, :dispatch, & &1)

    {:ok, workflow} =
      Workflows.create_workflow(%{name: "Original workflow", status: "draft"})

    {:ok, person} = People.create_person(%{full_name: "Workflow editor"})

    {:ok, _permission} =
      Zaq.Permissions.grant(workflow, %{person_id: person.id, access_rights: ["edit"]})

    %{workflow: workflow, person: person}
  end

  test "a provisioned agent invokes workflow.update and saves the returned definition", context do
    args = %{
      "workflow_id" => context.workflow.id,
      "expected_revision" => Workflow.revision(context.workflow),
      "updates" => %{"name" => "Renamed by the configured agent"}
    }

    routes = [
      %{
        match: &String.contains?(&1, "Rename the workflow"),
        tool: "update_workflow",
        arguments: fn _ -> args end
      }
    ]

    {child, endpoint} = ToolCallingLLMStub.server(routes, final_response: "Workflow renamed.")
    start_supervised!(child)

    outgoing = ask(context, endpoint, ["workflow.update"], "Rename the workflow")

    assert_received {:llm_tool_call, "update_workflow", ^args}

    assert_received {:llm_tool_result, "update_workflow",
                     %{
                       "ok" => true,
                       "result" => %{"workflow" => %{"name" => "Renamed by the configured agent"}}
                     }}

    assert outgoing.metadata.error == false
    assert outgoing.body == "Workflow renamed."
    assert Workflows.get_workflow!(context.workflow.id).name == "Renamed by the configured agent"
  end

  test "an unprovisioned agent has no workflow update tool to select", context do
    handler = fn _conn, _body ->
      {200, MultiAgentOpenAIStub.text_sse("Workflow editing is unavailable.", "gpt-4.1-mini")}
    end

    {_server, endpoint} = OpenAIStub.start!(handler, self())
    outgoing = ask(context, endpoint, ["arithmetic.add"], "Rename the workflow")

    assert_received {:openai_request, "POST", "/v1/responses", _, body}
    assert %{"tools" => [%{"name" => "add"}]} = Jason.decode!(body)
    assert outgoing.metadata.error == false
    assert outgoing.body == "Workflow editing is unavailable."
    assert Workflows.get_workflow!(context.workflow.id).name == "Original workflow"
  end

  defp ask(context, endpoint, keys, message) do
    scope = "workflow-update-#{context.workflow.id}"
    agent = IntegrationAgent.create!(endpoint, scope, "Help edit workflows.", keys)

    incoming = %Incoming{
      content: message,
      channel_id: scope,
      provider: :web,
      person: context.person
    }

    Executor.run(incoming, agent_id: to_string(agent.id), scope: scope)
  end
end
