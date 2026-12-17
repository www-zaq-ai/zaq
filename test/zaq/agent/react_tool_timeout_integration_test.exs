defmodule Zaq.Agent.ReActToolTimeoutIntegrationTest do
  use ExUnit.Case, async: true

  alias Jido.AI.Reasoning.ReAct
  alias Zaq.Agent.StreamEvents
  alias Zaq.Engine.Messages.Incoming
  alias Zaq.TestSupport.{MultiAgentOpenAIStub, OpenAIStub}

  defmodule BlockedValidation do
    @moduledoc false
    use Jido.Action,
      name: "blocked_validation",
      description: "Waits in validation before the action attempt starts",
      schema: Zoi.object(%{})

    @impl true
    def on_before_validate_params(_params) do
      receive do
        :release -> {:ok, %{}}
      end
    end

    @impl true
    def run(_params, _context), do: {:ok, %{}}
  end

  defmodule InvocationProbe do
    @moduledoc false
    use Jido.Action,
      name: "invocation_probe",
      description: "Returns the native tool call ID",
      schema: Zoi.object(%{})

    @impl true
    def run(_params, %{tool_call_id: id}), do: {:ok, %{invocation_id: id}}
  end

  test "a task timeout keeps its invocation ID and the parallel result in the next model turn" do
    parent = self()
    model = "gpt-4.1-mini"

    handler = fn _conn, body ->
      case MultiAgentOpenAIStub.tool_results(body) do
        [] ->
          {200,
           MultiAgentOpenAIStub.tool_calls_sse(
             [
               {BlockedValidation.name(), %{}, "call_blocked", "fc_blocked"},
               {InvocationProbe.name(), %{}, "call_probe", "fc_probe"}
             ],
             model
           )}

        results ->
          send(parent, {:model_tool_results, results})
          {200, MultiAgentOpenAIStub.text_sse("Tool round finished.", model)}
      end
    end

    {_server, endpoint} = OpenAIStub.start!(handler, parent)

    events =
      "Run both tools"
      |> ReAct.stream(%{
        model: "openai:#{model}",
        llm_opts: [api_key: "test-key", base_url: endpoint],
        tools: %{
          BlockedValidation.name() => BlockedValidation,
          InvocationProbe.name() => InvocationProbe
        },
        tool_timeout_ms: 500,
        tool_max_retries: 0
      })
      |> Enum.to_list()

    assert [
             %{tool_call_id: "call_blocked", data: %{result: {:error, %{type: :timeout}, []}}},
             %{
               tool_call_id: "call_probe",
               data: %{result: {:ok, %{invocation_id: "call_probe"}, []}}
             }
           ] = Enum.filter(events, &(&1.kind == :tool_completed))

    assert_received {:model_tool_results, results}

    assert [
             %{
               call_id: "call_blocked",
               output: %{"ok" => false, "error" => %{"type" => "timeout"}}
             },
             %{
               call_id: "call_probe",
               output: %{"ok" => true, "result" => %{"invocation_id" => "call_probe"}}
             }
           ] = results

    assert %{kind: :request_completed, data: %{result: "Tool round finished."}} =
             List.last(events)

    incoming =
      Incoming.new(%{provider: :workflow, channel_id: "timeout-test", content: "Run both tools"})

    assert {:ok, %{tool_calls: tool_calls}} = StreamEvents.consume(events, incoming)

    assert [
             %{"invocation_id" => "call_blocked", "status" => "completed", "outcome" => "failed"},
             %{"invocation_id" => "call_probe", "status" => "completed", "outcome" => "succeeded"}
           ] = tool_calls
  end
end
