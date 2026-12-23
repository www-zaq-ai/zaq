defmodule Zaq.Engine.Messages.OutgoingTest do
  use ExUnit.Case, async: true

  alias Zaq.Engine.Messages.{Incoming, Outgoing}
  alias Zaq.Engine.Messages.Incoming.RoutingContext

  test "from_pipeline_result preserves stamped routing independently of metadata" do
    context = %RoutingContext{channel_config_id: 42}

    incoming = %Incoming{
      content: "hello",
      channel_id: "c1",
      provider: :mattermost,
      routing_context: context,
      metadata: %{channel_config_id: 99}
    }

    outgoing = Outgoing.from_pipeline_result(incoming, %{answer: "ok"})
    assert outgoing.routing_context == context
    assert outgoing.metadata.channel_config_id == 99
  end

  test "from_pipeline_result carries canonical person in metadata" do
    incoming = %Incoming{
      content: "hello",
      channel_id: "c1",
      provider: :mattermost,
      person: %{id: 42, full_name: "Ada", team_ids: [7]}
    }

    outgoing = Outgoing.from_pipeline_result(incoming, %{answer: "ok"})

    assert outgoing.metadata.person == %{id: 42, full_name: "Ada", team_ids: [7]}
    refute Map.has_key?(outgoing.metadata, :person_id)
  end

  test "from_pipeline_result omits person metadata when incoming has no person" do
    incoming = %Incoming{content: "hello", channel_id: "c1", provider: :mattermost}

    outgoing = Outgoing.from_pipeline_result(incoming, %{answer: "ok"})

    refute Map.has_key?(outgoing.metadata, :person)
    refute Map.has_key?(outgoing.metadata, :person_id)
  end

  test "applies a saved answer and removes stale response fields and private artifacts" do
    id = Ecto.UUID.generate()

    outgoing = %Outgoing{
      body: "Retry",
      channel_id: "c1",
      provider: :web,
      metadata: %{
        "answer" => "Stale",
        "sources" => ["guide.md"],
        "error" => true,
        "error_retryable" => true,
        "persisted_assistant_message_id" => "stale",
        answer: "Retry",
        error_type: :budget_exceeded,
        error_recovery: :personal_credentials,
        reason: "Retry failed",
        suppressed: true,
        assistant_message_id: id,
        trace_artifacts: [%{content: "private"}],
        request_id: "request"
      }
    }

    finalized = result(id, %{body: "Saved", sources: [], error: false})
    assert {:ok, reply} = Outgoing.with_finalization(outgoing, finalized)

    assert reply == %{
             outgoing
             | body: "Saved",
               metadata: %{
                 answer: "Saved",
                 error: false,
                 sources: [],
                 assistant_message_id: id,
                 persisted_assistant_message_id: id,
                 user_message_id: finalized.user_message_id,
                 conversation_id: finalized.conversation_id,
                 request_id: "request"
               }
           }

    assert {:error, :answer_identity_conflict} =
             Outgoing.with_finalization(outgoing, %{
               finalized
               | assistant_message_id: Ecto.UUID.generate()
             })
  end

  test "applies failure diagnostics without claiming a saved assistant answer" do
    reservation = Ecto.UUID.generate()

    outgoing = %Outgoing{
      body: "Prior response",
      channel_id: "c1",
      provider: :web,
      metadata: %{
        "assistant_message_id" => reservation,
        sources: ["guide.md"],
        error_type: :budget_exceeded,
        suppressed: true
      }
    }

    answer = %{
      body: "Check credentials",
      error: true,
      error_recovery: :personal_credentials,
      error_retryable: false
    }

    finalized = result(nil, answer)
    assert {:ok, reserved} = Outgoing.bind_answer_identity(outgoing, reservation)
    assert {:ok, reply} = Outgoing.with_finalization(reserved, finalized)

    assert reply.body == answer.body

    assert reply.metadata == %{
             answer: answer.body,
             error: true,
             error_recovery: :personal_credentials,
             error_retryable: false,
             assistant_message_id: reservation,
             persisted_assistant_message_id: nil,
             conversation_id: finalized.conversation_id,
             user_message_id: finalized.user_message_id
           }
  end

  defp result(id, outcome) do
    %{
      assistant_message_id: id,
      user_message_id: Ecto.UUID.generate(),
      conversation_id: Ecto.UUID.generate(),
      outcome: outcome
    }
  end
end
