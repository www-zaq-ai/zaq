defmodule Zaq.Agent.WorkflowUpdateIntegrationTest do
  use Zaq.DataCase, async: false

  alias Zaq.Accounts.People
  alias Zaq.Agent.Executor
  alias Zaq.Engine.Messages.Incoming
  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.Workflow
  alias Zaq.Event
  alias Zaq.NodeRouter
  alias Zaq.Permissions
  alias Zaq.TestSupport.{IntegrationAgent, MultiAgentOpenAIStub, OpenAIStub, ToolCallingLLMStub}

  setup :verify_on_exit!

  setup do
    Mox.set_mox_global()
    test_pid = self()

    Mox.stub(Zaq.NodeRouterMock, :dispatch, fn
      %Event{request: %{action: "update"}, next_hop: %{destination: :engine}} = event ->
        result = NodeRouter.dispatch(event)
        send(test_pid, {:workflow_update_routed, event, result.response})
        result

      event ->
        NodeRouter.dispatch(event)
    end)

    {:ok, workflow} =
      Workflows.create_workflow(%{name: "Original workflow", status: "draft"})

    {:ok, person} = People.create_person(%{full_name: "Workflow editor"})

    {:ok, _permission} =
      Permissions.grant(workflow, %{person_id: person.id, access_rights: ["edit"]})

    %{workflow: workflow, person: person}
  end

  test "a provisioned agent invokes workflow.update and saves the returned definition", context do
    args = update_args(context.workflow)
    outgoing = ask_with_update_tool(context, args, "Workflow renamed.")

    id = context.workflow.id
    person_id = context.person.id
    revision = args["expected_revision"]

    assert_received {:workflow_update_routed,
                     %Event{
                       request: %{
                         workflow_id: ^id,
                         expected_revision: ^revision,
                         updates: %{"name" => "Renamed by the configured agent"}
                       },
                       actor: %{person: %{id: ^person_id}},
                       opts: [action: :workflow, confidential: true]
                     }, {:ok, %{workflow: %{"id" => ^id}}}}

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

  test "Engine rejects a provisioned agent's update for a caller with run-only access", context do
    {:ok, person} = People.create_person(%{full_name: "Workflow runner"})

    {:ok, _grant} =
      Permissions.grant(context.workflow, %{person_id: person.id, access_rights: ["run"]})

    outgoing =
      ask_with_update_tool(
        %{context | person: person},
        update_args(context.workflow),
        "Update denied."
      )

    person_id = person.id

    assert_received {:workflow_update_routed, %Event{actor: %{person: %{id: ^person_id}}},
                     {:error, %{details: %{code: :unauthorized}}}}

    assert_received {:llm_tool_result, "update_workflow", %{"ok" => false}}
    assert outgoing.metadata.error == false
    assert outgoing.body == "Update denied."
    assert Workflows.get_workflow!(context.workflow.id).name == "Original workflow"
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
    refute_received {:workflow_update_routed, _, _}
    assert Workflows.get_workflow!(context.workflow.id).name == "Original workflow"
  end

  defp update_args(workflow) do
    %{
      "workflow_id" => workflow.id,
      "expected_revision" => Workflow.revision(workflow),
      "updates" => %{"name" => "Renamed by the configured agent"}
    }
  end

  defp ask_with_update_tool(context, args, final_response) do
    routes = [
      %{
        match: &String.contains?(&1, "Rename the workflow"),
        tool: "update_workflow",
        arguments: fn _ -> args end
      }
    ]

    {child, endpoint} = ToolCallingLLMStub.server(routes, final_response: final_response)
    start_supervised!(child)

    ask(context, endpoint, ["workflow.update"], "Rename the workflow")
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

    Executor.run(incoming,
      agent_id: to_string(agent.id),
      scope: scope,
      node_router: Zaq.NodeRouterMock
    )
  end
end
