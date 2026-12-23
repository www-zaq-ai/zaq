defmodule Zaq.Agent.ToolCallLoopStubTest do
  @moduledoc """
  Exercises single and chained tool calls through Executor, Factory, ReqLLM's
  Responses API and Jido.AI ReAct.
  """
  use Zaq.DataCase, async: false

  import Zaq.AccountsFixtures
  import Zaq.SystemConfigFixtures

  alias Zaq.Agent
  alias Zaq.Agent.Executor
  alias Zaq.Agent.ServerManager
  alias Zaq.Engine.Messages.Incoming
  alias Zaq.TestSupport.{MultiAgentOpenAIStub, OpenAIStub, ToolCallingLLMStub}

  @model "gpt-4.1-mini"

  setup tags do
    {endpoint, tool_keys} = start_llm(tags)

    credential =
      ai_credential_fixture(%{
        name: "Tool Loop Cred #{System.unique_integer([:positive, :monotonic])}",
        provider: "openai",
        endpoint: endpoint,
        api_key: "test-key"
      })

    {:ok, configured_agent} =
      Agent.create_agent(%{
        name: "Tool Loop Agent #{System.unique_integer([:positive])}",
        description: "",
        job: "Use tools to compute arithmetic.",
        model: @model,
        model_max_context_tokens: if(tags[:scheduling], do: 16_000, else: 5_000),
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: tool_keys,
        conversation_enabled: false,
        active: true,
        advanced_options: %{"stream" => false}
      })

    on_exit(fn -> _ = ServerManager.stop_server(configured_agent) end)
    %{configured_agent: configured_agent}
  end

  defp start_llm(%{scheduling: true}) do
    scheduled_at = DateTime.utc_now() |> DateTime.add(3_600) |> DateTime.to_iso8601()

    handler = fn _conn, body ->
      respond_to_schedule(MultiAgentOpenAIStub.tool_results(body), scheduled_at)
    end

    {_server, endpoint} = OpenAIStub.start!(handler, self())
    {endpoint, ["workflow.schedule_action", "basic.increment", "basic.get_job_status"]}
  end

  defp start_llm(_tags) do
    routes = [
      %{
        match: &String.contains?(&1, "add 2 and 3"),
        tool: "add",
        arguments: fn _ -> %{value: 2, amount: 3} end
      },
      %{
        match: &String.contains?(&1, "subtract 3 from 10"),
        tool: "subtract",
        arguments: fn _ -> %{value: 10, amount: 3} end
      }
    ]

    {child_spec, endpoint} =
      ToolCallingLLMStub.server(routes,
        final_response: fn %{tool_result: result} ->
          "Observed result: #{Jason.encode!(result)}"
        end
      )

    start_supervised!(child_spec)
    {endpoint, ["arithmetic.add", "arithmetic.subtract"]}
  end

  defp respond_to_schedule([], scheduled_at) do
    args = %{
      schedule_id: "agent-loop",
      action_key: "basic.increment",
      params: %{value: 1},
      scheduled_at: scheduled_at
    }

    {200,
     MultiAgentOpenAIStub.tool_call_sse("schedule_action", args,
       model: @model,
       call_id: "call_schedule",
       fc_id: "fc_schedule"
     )}
  end

  defp respond_to_schedule(
         [
           %{call_id: "call_schedule", output: %{"ok" => true, "result" => %{"job_id" => job_id}}}
         ],
         _scheduled_at
       ) do
    {200,
     MultiAgentOpenAIStub.tool_call_sse("get_job_status", %{root_job_id: job_id},
       model: @model,
       call_id: "call_status",
       fc_id: "fc_status"
     )}
  end

  defp respond_to_schedule(
         [
           %{call_id: "call_schedule"},
           %{call_id: "call_status", output: %{"ok" => true, "result" => status}}
         ],
         _scheduled_at
       ) do
    %{"root_job_id" => job_id, "details" => [%{"state" => state}]} = status
    {200, MultiAgentOpenAIStub.text_sse("Job #{job_id} is #{state}.", @model)}
  end

  @tag :scheduling
  test "the agent schedules an action and reads its status using the returned job ID", %{
    configured_agent: agent
  } do
    user = user_fixture(%{must_change_password: false})

    incoming = %Incoming{
      content: "Please schedule an increment and check its status",
      channel_id: "bo-test",
      provider: :web
    }

    actor = %{
      kind: :bo_user,
      subject: to_string(user.id),
      user_id: user.id,
      configured_agent_id: 0
    }

    outgoing =
      Executor.run(incoming,
        agent_id: to_string(agent.id),
        event: Zaq.Event.new(incoming, :agent, actor: actor)
      )

    assert outgoing.metadata.error == false
    assert_received {:openai_request, "POST", "/v1/responses", _, initial_body}
    assert MultiAgentOpenAIStub.tool_results(initial_body) == []
    assert_received {:openai_request, "POST", "/v1/responses", _, schedule_body}

    assert [
             %{
               call_id: "call_schedule",
               output: %{"ok" => true, "result" => %{"job_id" => job_id}}
             }
           ] =
             MultiAgentOpenAIStub.tool_results(schedule_body)

    assert_received {:openai_request, "POST", "/v1/responses", _, status_body}
    refute_received {:openai_request, _, _, _, _}

    request = MultiAgentOpenAIStub.decode_request!(status_body)

    assert [
             %{"name" => "schedule_action", "call_id" => "call_schedule"},
             %{"name" => "get_job_status", "call_id" => "call_status", "arguments" => arguments}
           ] = Enum.filter(request["input"], &(&1["type"] == "function_call"))

    assert Jason.decode!(arguments) == %{"root_job_id" => job_id}

    assert [
             %{call_id: "call_schedule"},
             %{
               call_id: "call_status",
               output: %{
                 "ok" => true,
                 "result" => %{
                   "root_job_id" => ^job_id,
                   "terminal" => false,
                   "details" => [
                     %{"id" => ^job_id, "state" => "scheduled", "step" => "scheduled_action"}
                   ]
                 }
               }
             }
           ] = MultiAgentOpenAIStub.tool_results(request)

    assert outgoing.body == "Job #{job_id} is scheduled."
    job = Repo.get!(Oban.Job, job_id)
    assert job.args["actor"]["configured_agent_id"] == agent.id
    assert job.meta["owner_id"] == user.id
  end

  for {message, tool, value, result} <- [
        {"Please add 2 and 3", "add", 2, 5.0},
        {"Please subtract 3 from 10", "subtract", 10, 7.0}
      ] do
    @message message
    @tool tool
    @value value
    @result result
    test "#{tool} is selected from the message and its real result reaches the LLM", %{
      configured_agent: agent
    } do
      incoming = %Incoming{content: @message, channel_id: "bo-test", provider: :web}

      outgoing =
        Executor.run(incoming,
          agent_id: to_string(agent.id),
          event:
            Zaq.Event.new(incoming, :agent, actor: %{kind: :anonymous, subject: "tool-loop-test"})
        )

      assert_received {:llm_tool_call, @tool, %{"value" => @value, "amount" => 3}}
      assert_received {:llm_tool_result, @tool, tool_result}
      assert tool_result === %{"ok" => true, "result" => %{"result" => @result}}
      refute_received {:llm_stub_error, _}
      assert outgoing.metadata.error == false
      assert outgoing.body == "Observed result: #{Jason.encode!(tool_result)}"

      assert_received {:openai_request, "POST", "/v1/responses", _, body}
      names = body |> Jason.decode!() |> Map.fetch!("tools") |> Enum.map(& &1["name"])
      assert "add" in names
      assert "subtract" in names
      assert_received {:openai_request, "POST", "/v1/responses", _, _}
      refute_received {:openai_request, _, _, _, _}
    end
  end
end
