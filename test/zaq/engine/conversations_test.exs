defmodule Zaq.Engine.ConversationsTest do
  alias Zaq.Channels.Materializers.CommunicationMedia
  # This module exercises the globally named telemetry buffer, which shares DB
  # sandbox ownership across tests and must not run concurrently.
  use Zaq.DataCase, async: false

  @moduletag capture_log: true

  alias Zaq.Accounts.People
  alias Zaq.Channels.CommunicationBridge
  alias Zaq.CommunicationFixtures
  alias Zaq.Contracts.Record
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Engine.Conversations
  alias Zaq.Engine.Conversations.Message
  alias Zaq.Engine.Messages.Incoming
  alias Zaq.Engine.Telemetry.{Buffer, Point}

  # Production stamps conversation identity on the channels node before the
  # envelope reaches the engine — mirror that here so grouping assertions
  # exercise the real combined path.
  defp complete_exchange(incoming, result) do
    incoming
    |> CommunicationBridge.put_conversation_identity()
    |> Zaq.ConversationLifecycleFixtures.complete_exchange(result)
  end

  defp persist_message_history(incoming, attrs) do
    incoming
    |> CommunicationBridge.put_conversation_identity()
    |> Conversations.persist_message_history(attrs)
  end

  defp admit_incoming(incoming) do
    incoming
    |> CommunicationBridge.put_conversation_identity()
    |> Conversations.admit_incoming()
  end

  # ── Helpers ────────────────────────────────────────────────────────

  defp channel_config_fixture(provider) do
    attrs = %{
      name: "#{provider}-#{System.unique_integer([:positive])}",
      provider: provider,
      kind: "retrieval",
      url: "https://#{provider}.example",
      token: "secret-#{System.unique_integer([:positive])}"
    }

    {:ok, config} = %ChannelConfig{} |> ChannelConfig.changeset(attrs) |> Repo.insert()
    config
  end

  defp conv_attrs(overrides \\ %{}) do
    Map.merge(
      %{channel_type: "bo", channel_user_id: "u_#{System.unique_integer([:positive])}"},
      overrides
    )
  end

  defp person_fixture_for_search do
    {:ok, person} =
      People.create_person(%{
        "full_name" => "Search Person",
        "email" => "search#{System.unique_integer([:positive])}@example.com"
      })

    person
  end

  defp set_updated_at(conv, datetime) do
    {1, _} =
      Repo.update_all(
        from(c in Zaq.Engine.Conversations.Conversation, where: c.id == ^conv.id),
        set: [updated_at: datetime]
      )

    :ok
  end

  # ── create_conversation/1 ───────────────────────────────────────────

  describe "create_conversation/1" do
    test "creates with valid attrs for BO user" do
      user = user_fixture()
      assert {:ok, conv} = Conversations.create_conversation(conv_attrs(%{user_id: user.id}))
      assert conv.channel_type == "bo"
      assert conv.status == "active"
      assert conv.user_id == user.id
    end

    test "creates with nil user_id for anonymous channel user" do
      attrs = %{channel_type: "mattermost", channel_user_id: "mm_user_abc"}
      assert {:ok, conv} = Conversations.create_conversation(attrs)
      assert is_nil(conv.user_id)
      assert conv.channel_user_id == "mm_user_abc"
    end

    test "returns error changeset for invalid channel_type" do
      assert {:error, changeset} = Conversations.create_conversation(%{channel_type: "fax"})
      assert %{channel_type: _} = errors_on(changeset)
    end

    test "enforces one active conversation per complete communication scope" do
      attrs = %{
        channel_type: "mattermost",
        channel_user_id: "scope-user",
        external_channel_id: "room-1",
        external_thread_id: "thread-1"
      }

      assert {:ok, conversation} = Conversations.create_conversation(attrs)
      assert {:error, changeset} = Conversations.create_conversation(attrs)
      assert %{channel_user_id: ["has already been taken"]} = errors_on(changeset)

      assert {:ok, _archived} =
               conversation
               |> Ecto.Changeset.change(status: "archived")
               |> Zaq.Repo.update()

      assert {:ok, replacement} = Conversations.create_conversation(attrs)
      refute replacement.id == conversation.id
    end
  end

  # ── get_conversation!/1 ─────────────────────────────────────────────

  describe "get_conversation!/1" do
    test "returns conversation by id" do
      {:ok, conv} = Conversations.create_conversation(conv_attrs())
      assert Conversations.get_conversation!(conv.id).id == conv.id
    end

    test "raises Ecto.NoResultsError for unknown id" do
      assert_raise Ecto.NoResultsError, fn ->
        Conversations.get_conversation!(Ecto.UUID.generate())
      end
    end
  end

  # ── get_or_create_conversation_for_channel/3 ───────────────────────

  describe "get_or_create_conversation_for_channel/3" do
    test "creates new conversation on first call" do
      assert {:ok, conv} =
               Conversations.get_or_create_conversation_for_channel("chan_1", "mattermost", nil)

      assert conv.channel_user_id == "chan_1"
      assert conv.channel_type == "mattermost"
    end

    test "scopes existing conversations by non-nil channel_config_id" do
      channel_user_id = "chan_cfg_#{System.unique_integer([:positive])}"
      config_one = channel_config_fixture("mattermost")
      config_two = channel_config_fixture("slack")

      {:ok, config_one_conv} =
        Conversations.get_or_create_conversation_for_channel(
          channel_user_id,
          "mattermost",
          config_one.id
        )

      {:ok, config_two_conv} =
        Conversations.get_or_create_conversation_for_channel(
          channel_user_id,
          "mattermost",
          config_two.id
        )

      {:ok, config_one_again} =
        Conversations.get_or_create_conversation_for_channel(
          channel_user_id,
          "mattermost",
          config_one.id
        )

      assert config_one_conv.id == config_one_again.id
      refute config_one_conv.id == config_two_conv.id
      assert config_one_conv.channel_config_id == config_one.id
      assert config_two_conv.channel_config_id == config_two.id
    end

    test "returns same conversation on second call with same channel_user_id + channel_type" do
      {:ok, first} =
        Conversations.get_or_create_conversation_for_channel("chan_2", "mattermost", nil)

      {:ok, second} =
        Conversations.get_or_create_conversation_for_channel("chan_2", "mattermost", nil)

      assert first.id == second.id
    end
  end

  # ── list_conversations/1 ────────────────────────────────────────────

  describe "list_conversations/1" do
    test "filters by user_id" do
      user = user_fixture()
      {:ok, conv} = Conversations.create_conversation(conv_attrs(%{user_id: user.id}))
      {:ok, _other} = Conversations.create_conversation(conv_attrs())

      results = Conversations.list_conversations(user_id: user.id)
      assert Enum.any?(results, &(&1.id == conv.id))
      assert Enum.all?(results, &(&1.user_id == user.id))
    end

    test "filters by status" do
      {:ok, active} = Conversations.create_conversation(conv_attrs(%{status: "active"}))
      {:ok, archived} = Conversations.create_conversation(conv_attrs(%{status: "archived"}))

      active_results = Conversations.list_conversations(status: "active")
      assert Enum.any?(active_results, &(&1.id == active.id))
      refute Enum.any?(active_results, &(&1.id == archived.id))
    end

    test "filters by channel_user_id" do
      {:ok, conv} =
        Conversations.create_conversation(%{
          channel_type: "mattermost",
          channel_user_id: "mm_filter_user"
        })

      results = Conversations.list_conversations(channel_user_id: "mm_filter_user")
      assert Enum.any?(results, &(&1.id == conv.id))
    end

    test "applies offset and ignores unknown opts" do
      {:ok, newest} = Conversations.create_conversation(conv_attrs())
      Process.sleep(2)
      {:ok, middle} = Conversations.create_conversation(conv_attrs())
      Process.sleep(2)
      {:ok, oldest} = Conversations.create_conversation(conv_attrs())

      results = Conversations.list_conversations(offset: 1, ignored: true)

      assert Enum.map(results, & &1.id) == [middle.id, newest.id]
      refute Enum.any?(results, &(&1.id == oldest.id))
    end

    test "respects offset and ignores unknown opts" do
      {:ok, first} = Conversations.create_conversation(conv_attrs(%{title: "Offset First"}))
      {:ok, second} = Conversations.create_conversation(conv_attrs(%{title: "Offset Second"}))

      :ok = set_updated_at(first, ~U[2026-06-01 00:00:00.000000Z])
      :ok = set_updated_at(second, ~U[2026-06-02 00:00:00.000000Z])

      ids =
        Conversations.list_conversations(
          query: "Offset",
          limit: 1,
          offset: 1,
          unsupported: :ignored
        )
        |> Enum.map(& &1.id)

      assert ids == [first.id]
    end

    test "search_in scopes the query to title, content, or all" do
      {:ok, title_hit} = Conversations.create_conversation(conv_attrs(%{title: "Falcon roadmap"}))

      {:ok, content_hit} =
        Conversations.create_conversation(conv_attrs(%{title: "Standup notes"}))

      {:ok, _msg} =
        Conversations.add_message(content_hit, %{role: "user", content: "ship Falcon"})

      title_ids =
        Conversations.list_conversations(query: "Falcon", search_in: :title) |> ids()

      content_ids =
        Conversations.list_conversations(query: "Falcon", search_in: :content) |> ids()

      all_ids = Conversations.list_conversations(query: "Falcon", search_in: :all) |> ids()
      default_ids = Conversations.list_conversations(query: "Falcon") |> ids()

      assert title_ids == [title_hit.id]
      assert content_ids == [content_hit.id]
      assert Enum.sort(all_ids) == Enum.sort([title_hit.id, content_hit.id])
      assert Enum.sort(default_ids) == Enum.sort([title_hit.id, content_hit.id])
    end
  end

  defp ids(conversations), do: Enum.map(conversations, & &1.id)

  # ── update_conversation/2 ───────────────────────────────────────────

  describe "update_conversation/2" do
    test "updates title" do
      {:ok, conv} = Conversations.create_conversation(conv_attrs())
      assert {:ok, updated} = Conversations.update_conversation(conv, %{title: "New Title"})
      assert updated.title == "New Title"
    end

    test "returns error on invalid status" do
      {:ok, conv} = Conversations.create_conversation(conv_attrs())
      assert {:error, changeset} = Conversations.update_conversation(conv, %{status: "deleted"})
      assert %{status: _} = errors_on(changeset)
    end
  end

  # ── archive_conversation/1 ──────────────────────────────────────────

  describe "archive_conversation/1" do
    test "sets status to archived" do
      {:ok, conv} = Conversations.create_conversation(conv_attrs())
      assert {:ok, archived} = Conversations.archive_conversation(conv)
      assert archived.status == "archived"
    end
  end

  # ── delete_conversation/1 ───────────────────────────────────────────

  describe "delete_conversation/1" do
    test "deletes conversation and cascades messages" do
      {:ok, conv} = Conversations.create_conversation(conv_attrs())
      {:ok, _msg} = Conversations.add_message(conv, %{role: "user", content: "hello"})
      assert {:ok, _} = Conversations.delete_conversation(conv)
      assert_raise Ecto.NoResultsError, fn -> Conversations.get_conversation!(conv.id) end
    end
  end

  describe "admit_incoming/1" do
    test "persists the user message before execution and returns trusted references" do
      incoming =
        Incoming.new(%{
          content: "Inspect this request",
          channel_id: "channel-1",
          author_id: "person-1",
          message_id: "provider-message-1",
          provider: :mattermost
        })

      assert {:ok, %{conversation_id: conversation_id, user_message_id: user_message_id}} =
               admit_incoming(incoming)

      assert %{id: ^user_message_id, conversation_id: ^conversation_id, role: "user"} =
               Repo.get(Message, user_message_id)
    end

    test "reuses the admitted user message for a provider redelivery" do
      incoming =
        Incoming.new(%{
          content: "Retry me",
          channel_id: "channel-1",
          author_id: "person-1",
          message_id: "provider-message-2",
          provider: :mattermost
        })

      assert {:ok, first} = admit_incoming(incoming)
      assert {:ok, second} = admit_incoming(incoming)
      assert first.admitted?
      refute second.admitted?
      assert second.finalization_token == nil
      assert first.conversation_id == second.conversation_id
      assert first.user_message_id == second.user_message_id

      conversation = Conversations.get_conversation(first.conversation_id)
      assert length(Conversations.list_messages(conversation)) == 1
    end
  end

  describe "finalize_incoming/3" do
    test "completes the admitted input and persists one assistant response idempotently" do
      incoming =
        Incoming.new(%{
          content: "Question",
          channel_id: "channel-1",
          author_id: "person-1",
          message_id: "provider-message-3",
          provider: :mattermost
        })

      assert {:ok, binding} = admit_incoming(incoming)

      result = %{answer: "Answer", error: false, trace: [%{"kind" => "llm"}]}

      assert {:ok, finalized} =
               Conversations.finalize_incoming(
                 binding.user_message_id,
                 binding.finalization_token,
                 result
               )

      assert {:ok, duplicate} =
               Conversations.finalize_incoming(
                 binding.user_message_id,
                 binding.finalization_token,
                 result
               )

      assert duplicate == %{finalized | origin: :replayed}

      assert {:ok, replay} = admit_incoming(incoming)
      refute replay.admitted?
      assert replay.finalization_token == nil
      assert replay.user_message_id == binding.user_message_id
      assert replay.conversation_id == binding.conversation_id

      input = Repo.get!(Message, binding.user_message_id)
      assert input.metadata["execution_status"] == "completed"

      conversation = Conversations.get_conversation(binding.conversation_id)
      assert [persisted_input, assistant] = Conversations.list_messages(conversation)
      assert persisted_input.id == input.id
      assert assistant.role == "assistant"
      assert assistant.id == finalized.assistant_message_id
      assert assistant.content == "Answer"
      assert assistant.metadata["in_reply_to_message_id"] == input.id
    end

    test "returns the saved citation labels and content on initial finalization and replay" do
      incoming =
        Incoming.new(%{
          content: "Question",
          channel_id: "channel-1",
          author_id: "person-1",
          provider: :mattermost
        })

      assert {:ok, binding} = admit_incoming(incoming)

      path = "data_source/google_drive/1/file-id"
      reference = %{"index" => 1, "type" => "document", "path" => path, "label" => "Guide.pdf"}

      outcome = %{
        answer: "See [[source:#{path}]]",
        sources: [%{"path" => path, "label" => "Guide.pdf"}]
      }

      assert {:ok, finalized} =
               Conversations.finalize_incoming(
                 binding.user_message_id,
                 binding.finalization_token,
                 outcome
               )

      assert finalized.outcome == %{
               status: :completed,
               body: "See [1]",
               sources: [reference],
               error: false
             }

      assert %{content: "See [1]", sources: [^reference]} =
               Repo.get!(Message, finalized.assistant_message_id)

      replay = %{finalized | origin: :replayed}

      assert {:ok, ^replay} =
               Conversations.finalize_incoming(
                 binding.user_message_id,
                 binding.finalization_token,
                 %{answer: "A different answer"}
               )
    end

    test "stores handled failure traces on the input without adding an assistant turn" do
      incoming =
        Incoming.new(%{
          content: "Question",
          channel_id: "channel-1",
          author_id: "person-1",
          provider: :mattermost
        })

      assert {:ok, binding} = admit_incoming(incoming)

      result = %{
        answer: "Safe error",
        error: true,
        error_type: "provider_error",
        reason: ":rate_limited",
        trace: [%{"kind" => "llm", "status" => "failed"}]
      }

      assert {:ok, %{assistant_message_id: nil}} =
               Conversations.finalize_incoming(
                 binding.user_message_id,
                 binding.finalization_token,
                 result
               )

      input = Repo.get!(Message, binding.user_message_id)
      assert input.metadata["execution_status"] == "failed"
      assert input.metadata["execution"]["error_type"] == "provider_error"
      assert input.trace == [%{"kind" => "llm", "status" => "failed"}]

      conversation = Conversations.get_conversation(binding.conversation_id)
      assert [persisted_input] = Conversations.list_messages(conversation)
      assert persisted_input.id == input.id
    end

    test "rejects a finalization that does not carry the admission capability" do
      incoming =
        Incoming.new(%{
          content: "Question",
          channel_id: "channel-1",
          author_id: "person-1",
          provider: :mattermost
        })

      assert {:ok, binding} = admit_incoming(incoming)

      assert {:error, :invalid_finalization_token} =
               Conversations.finalize_incoming(
                 binding.user_message_id,
                 Ecto.UUID.generate(),
                 %{answer: "forged", error: false}
               )

      input = Repo.get!(Message, binding.user_message_id)
      assert input.metadata["execution_status"] == "pending"
    end
  end

  describe "admitted exchange finalization" do
    test "accepts nil trace artifacts and falls back from an invalid configured byte limit" do
      {:ok, conversation} =
        Conversations.create_conversation(%{
          channel_type: "mattermost",
          channel_user_id: "artifact-nil-user"
        })

      incoming = %Zaq.Engine.Messages.Incoming{
        content: "No accessed files",
        channel_id: "chan-artifact-nil",
        author_id: "artifact-nil-user",
        provider: :mattermost,
        metadata: %{conversation_id: conversation.id}
      }

      previous = Application.get_env(:zaq, :message_trace_artifact_max_bytes)
      Application.put_env(:zaq, :message_trace_artifact_max_bytes, "invalid")

      on_exit(fn ->
        if is_nil(previous) do
          Application.delete_env(:zaq, :message_trace_artifact_max_bytes)
        else
          Application.put_env(:zaq, :message_trace_artifact_max_bytes, previous)
        end
      end)

      assert {:ok, %{conversation_id: conversation_id}} =
               Zaq.ConversationLifecycleFixtures.complete_exchange(incoming, %{
                 answer: "All clear.",
                 trace_artifacts: nil
               })

      assert conversation_id == conversation.id
      assert length(Conversations.list_messages(conversation)) == 2
      assert Zaq.Repo.aggregate(Zaq.Engine.Conversations.MessageTraceArtifact, :count) == 0
    end

    test "rejects a non-map trace artifact while preserving the admitted prompt" do
      {:ok, conversation} = Conversations.create_conversation(conv_attrs())

      incoming = %Zaq.Engine.Messages.Incoming{
        content: "Invalid artifact",
        channel_id: "chan-invalid-artifact",
        author_id: "invalid-artifact-user",
        provider: :mattermost,
        metadata: %{conversation_id: conversation.id}
      }

      assert {:error, :invalid_trace_artifact} =
               Zaq.ConversationLifecycleFixtures.complete_exchange(incoming, %{
                 answer: "Nope",
                 trace_artifacts: [nil]
               })

      assert [%{role: "user", metadata: %{"execution_status" => "pending"}}] =
               Conversations.list_messages(conversation)

      assert Zaq.Repo.aggregate(Zaq.Engine.Conversations.MessageTraceArtifact, :count) == 0
    end

    test "rejects non-list trace artifacts while preserving the admitted prompt" do
      {:ok, conversation} = Conversations.create_conversation(conv_attrs())

      incoming = %Zaq.Engine.Messages.Incoming{
        content: "Invalid artifact list",
        channel_id: "chan-invalid-artifact-list",
        author_id: "invalid-artifact-list-user",
        provider: :mattermost,
        metadata: %{conversation_id: conversation.id}
      }

      assert {:error, :invalid_trace_artifact} =
               Zaq.ConversationLifecycleFixtures.complete_exchange(incoming, %{
                 answer: "Nope",
                 trace_artifacts: %{}
               })

      assert [%{role: "user", metadata: %{"execution_status" => "pending"}}] =
               Conversations.list_messages(conversation)

      assert Zaq.Repo.aggregate(Zaq.Engine.Conversations.MessageTraceArtifact, :count) == 0
    end

    test "returns the artifact changeset and rolls back finalization when artifact insert fails" do
      {:ok, conversation} = Conversations.create_conversation(conv_attrs())

      incoming = %Zaq.Engine.Messages.Incoming{
        content: "Bad record",
        channel_id: "chan-artifact-record",
        author_id: "artifact-record-user",
        provider: :mattermost,
        metadata: %{conversation_id: conversation.id}
      }

      artifact = %{
        content: <<1, 2, 3>>,
        name: "record.bin",
        mime_type: "application/octet-stream",
        record: "not a map",
        tool_call_id: "tool-record",
        tool_name: "download_document"
      }

      assert {:error, changeset} =
               Zaq.ConversationLifecycleFixtures.complete_exchange(incoming, %{
                 answer: "Failed",
                 trace_artifacts: [artifact]
               })

      assert %{record: _} = errors_on(changeset)

      assert [%{role: "user", metadata: %{"execution_status" => "pending"}}] =
               Conversations.list_messages(conversation)

      assert Zaq.Repo.aggregate(Zaq.Engine.Conversations.MessageTraceArtifact, :count) == 0
    end

    test "persists accessed media transactionally and links descriptors from the assistant trace" do
      incoming = %Zaq.Engine.Messages.Incoming{
        content: "Describe the image",
        channel_id: "chan-artifact",
        author_id: "artifact-user",
        provider: :mattermost
      }

      result = %{
        answer: "It is a diagram.",
        trace: [%{"id" => "tool-media", "type" => "tool_call"}],
        trace_artifacts: [
          %{
            content: <<0, 1, 2, 3>>,
            name: "diagram.png",
            mime_type: "image/png",
            size: 4,
            record: %{"id" => "media-1", "kind" => "file"},
            tool_call_id: "tool-media",
            tool_name: "download_document"
          }
        ]
      }

      assert {:ok, %{conversation_id: conversation_id, assistant_message_id: assistant_id}} =
               complete_exchange(incoming, result)

      assistant = Zaq.Repo.get!(Zaq.Engine.Conversations.Message, assistant_id)
      artifact = Zaq.Repo.one!(Zaq.Engine.Conversations.MessageTraceArtifact)

      assert artifact.message_id == assistant_id
      assert artifact.content == <<0, 1, 2, 3>>
      assert artifact.record == %{"id" => "media-1", "kind" => "file"}
      assert artifact.sha256 == :crypto.hash(:sha256, artifact.content)

      assert [%{"id" => "tool-media", "artifacts" => [descriptor]}] = assistant.trace
      assert descriptor["id"] == artifact.id
      assert descriptor["name"] == "diagram.png"
      refute Map.has_key?(descriptor, "content")
      assert Conversations.get_conversation!(conversation_id)
    end

    test "preserves the admitted prompt when an accessed artifact exceeds the configured limit" do
      {:ok, conversation} =
        Conversations.create_conversation(%{
          channel_type: "mattermost",
          channel_user_id: "artifact-limit-user"
        })

      incoming = %Zaq.Engine.Messages.Incoming{
        content: "Read this file",
        channel_id: "chan-artifact-limit",
        author_id: "artifact-limit-user",
        provider: :mattermost,
        metadata: %{conversation_id: conversation.id}
      }

      result = %{
        answer: "Unable to read it.",
        trace_artifacts: [
          %{
            content: <<0, 1, 2, 3>>,
            name: "large.bin",
            mime_type: "application/octet-stream",
            size: 4,
            record: %{"id" => "large-media"},
            tool_call_id: "tool-large",
            tool_name: "download_document"
          }
        ]
      }

      assert {:error, :trace_artifact_too_large} =
               Zaq.ConversationLifecycleFixtures.complete_exchange(incoming, result,
                 artifact_max_bytes: 3
               )

      assert [%{role: "user", metadata: %{"execution_status" => "pending"}}] =
               Conversations.list_messages(conversation)

      assert Zaq.Repo.aggregate(Zaq.Engine.Conversations.MessageTraceArtifact, :count) == 0
    end

    test "uses an existing conversation when metadata carries conversation_id" do
      {:ok, existing} =
        Conversations.create_conversation(%{
          channel_type: "mattermost",
          channel_user_id: "persist-existing-#{System.unique_integer([:positive])}"
        })

      incoming = %Zaq.Engine.Messages.Incoming{
        content: "Use the existing conversation",
        channel_id: "chan-existing",
        author_id: "author-existing",
        provider: :mattermost,
        metadata: %{conversation_id: existing.id}
      }

      result = %{
        answer: "Stored on the existing thread.",
        confidence_score: 0.99,
        latency_ms: 12,
        prompt_tokens: 3,
        completion_tokens: 4,
        total_tokens: 7
      }

      existing_id = existing.id

      assert {:ok, %{conversation_id: ^existing_id}} =
               Zaq.ConversationLifecycleFixtures.complete_exchange(incoming, result)

      messages = Conversations.list_messages(existing)

      assert Enum.map(messages, & &1.role) == ["user", "assistant"]

      assert Enum.map(messages, & &1.content) == [
               "Use the existing conversation",
               "Stored on the existing thread."
             ]
    end

    test "creates api conversations from nil provider metadata and uses author_id as channel_user_id" do
      incoming = %Zaq.Engine.Messages.Incoming{
        content: "API inbound message",
        channel_id: "api-chan",
        author_id: "api-author-#{System.unique_integer([:positive])}",
        provider: 123,
        metadata: nil
      }

      result = %{
        answer: "API reply",
        confidence_score: 0.88,
        latency_ms: 18,
        prompt_tokens: 2,
        completion_tokens: 3,
        total_tokens: 5
      }

      assert {:ok, %{conversation_id: conversation_id}} =
               complete_exchange(incoming, result)

      conversation = Conversations.get_conversation!(conversation_id)
      assert conversation.channel_type == "api"
      assert conversation.channel_user_id == incoming.author_id
    end

    test "normalizes legacy email provider and groups by email thread key" do
      result = %{
        answer: "Sure, here is the answer.",
        confidence_score: 0.95,
        latency_ms: 120,
        prompt_tokens: 20,
        completion_tokens: 30,
        total_tokens: 50
      }

      thread_key = "root-thread@example.com"

      first = %Zaq.Engine.Messages.Incoming{
        content: "First email",
        channel_id: "sender@example.com",
        author_id: "sender@example.com",
        provider: :email,
        thread_id: "parent-a@example.com",
        message_id: "<msg-a@example.com>",
        metadata: %{"email" => %{"thread_key" => thread_key}}
      }

      second = %Zaq.Engine.Messages.Incoming{
        content: "Second email in same thread",
        channel_id: "sender@example.com",
        author_id: "sender@example.com",
        provider: :"email:imap",
        thread_id: "parent-b@example.com",
        message_id: "<msg-b@example.com>",
        metadata: %{"email" => %{"thread_key" => thread_key}}
      }

      assert {:ok, %{conversation_id: _, assistant_message_id: _}} =
               complete_exchange(first, result)

      assert {:ok, %{conversation_id: _, assistant_message_id: _}} =
               complete_exchange(second, result)

      [conv] = Conversations.list_conversations(channel_type: "email:imap")
      assert conv.channel_user_id == thread_key

      messages = Conversations.list_messages(conv)
      assert Enum.count(messages, &(&1.role == "user")) == 2
      assert Enum.count(messages, &(&1.role == "assistant")) == 2

      assert MapSet.new(
               for %{role: "assistant", metadata: metadata} <- messages,
                   do: metadata["in_reply_to_message_id"]
             ) ==
               MapSet.new(for %{role: "user", id: id} <- messages, do: id)
    end

    test "uses normalized thread_id when email metadata is invalid" do
      incoming = %Zaq.Engine.Messages.Incoming{
        content: "Email body",
        channel_id: "email-1",
        author_id: "author-thread@example.com",
        provider: :email,
        thread_id: "<thread@example.com>",
        metadata: %{"email" => "invalid"}
      }

      result = %{
        answer: "Thread reply",
        confidence_score: 0.9,
        latency_ms: 10,
        prompt_tokens: 1,
        completion_tokens: 1,
        total_tokens: 2
      }

      assert {:ok, %{conversation_id: conversation_id}} =
               complete_exchange(incoming, result)

      conversation = Conversations.get_conversation!(conversation_id)
      assert conversation.channel_type == "email:imap"
      assert conversation.channel_user_id == "thread@example.com"
    end

    test "uses normalized message_id when email metadata is nil" do
      incoming = %Zaq.Engine.Messages.Incoming{
        content: "Email body",
        channel_id: "email-2",
        author_id: "author-message@example.com",
        provider: :email,
        message_id: "<msg@example.com>",
        metadata: nil
      }

      result = %{
        answer: "Message reply",
        confidence_score: 0.9,
        latency_ms: 10,
        prompt_tokens: 1,
        completion_tokens: 1,
        total_tokens: 2
      }

      assert {:ok, %{conversation_id: conversation_id}} =
               complete_exchange(incoming, result)

      conversation = Conversations.get_conversation!(conversation_id)
      assert conversation.channel_user_id == "msg@example.com"
    end

    test "falls back to author_id when email thread and message ids are missing" do
      incoming = %Zaq.Engine.Messages.Incoming{
        content: "Email body",
        channel_id: "email-3",
        author_id: "author-fallback@example.com",
        provider: :email,
        metadata: %{}
      }

      result = %{
        answer: "Fallback reply",
        confidence_score: 0.9,
        latency_ms: 10,
        prompt_tokens: 1,
        completion_tokens: 1,
        total_tokens: 2
      }

      assert {:ok, %{conversation_id: conversation_id}} =
               complete_exchange(incoming, result)

      conversation = Conversations.get_conversation!(conversation_id)
      assert conversation.channel_user_id == "author-fallback@example.com"
    end

    test "uses atom-keyed email thread metadata" do
      thread_key = "atom-thread-#{System.unique_integer([:positive])}"

      incoming = %Zaq.Engine.Messages.Incoming{
        content: "Email body",
        channel_id: "email-4",
        author_id: "author-atom@example.com",
        provider: :email,
        metadata: %{email: %{"thread_key" => thread_key}}
      }

      result = %{
        answer: "Atom reply",
        confidence_score: 0.9,
        latency_ms: 10,
        prompt_tokens: 1,
        completion_tokens: 1,
        total_tokens: 2
      }

      assert {:ok, %{conversation_id: conversation_id}} =
               complete_exchange(incoming, result)

      conversation = Conversations.get_conversation!(conversation_id)
      assert conversation.channel_user_id == thread_key
    end

    test "falls back to author_id when atom email metadata has no thread_key match" do
      incoming = %Zaq.Engine.Messages.Incoming{
        content: "Email body",
        channel_id: "email-5",
        author_id: "author-atom-fallback@example.com",
        provider: :email,
        metadata: %{email: %{other_key: "ignored"}}
      }

      result = %{
        answer: "Atom fallback reply",
        confidence_score: 0.9,
        latency_ms: 10,
        prompt_tokens: 1,
        completion_tokens: 1,
        total_tokens: 2
      }

      assert {:ok, %{conversation_id: conversation_id}} =
               complete_exchange(incoming, result)

      conversation = Conversations.get_conversation!(conversation_id)
      assert conversation.channel_user_id == "author-atom-fallback@example.com"
    end

    test "does not store assistant tool_calls in message metadata" do
      result = %{
        answer: "Done.",
        confidence_score: 0.91,
        latency_ms: 88,
        prompt_tokens: 10,
        completion_tokens: 12,
        total_tokens: 22,
        tool_calls: [
          %{
            tool_name: "search_knowledge_base",
            timestamp: "2026-05-02T10:00:00Z",
            params: %{"query" => "zaq"},
            response: %{"hits" => 3},
            response_time_ms: 15,
            status: "ok"
          }
        ]
      }

      incoming = %Zaq.Engine.Messages.Incoming{
        content: "Find docs",
        channel_id: "chan-1",
        author_id: "user-1",
        provider: :mattermost
      }

      assert {:ok, %{conversation_id: _, assistant_message_id: _}} =
               complete_exchange(incoming, result)

      [conv] = Conversations.list_conversations(channel_user_id: "user-1")
      messages = Conversations.list_messages(conv)
      assistant = Enum.find(messages, &(&1.role == "assistant"))

      refute Map.has_key?(assistant.metadata, "tool_calls")
    end

    test "stores assistant trace in top-level message trace" do
      trace = [
        %{
          "id" => "llm-1",
          "type" => "content",
          "content" => "answer",
          "turn_id" => "0",
          "started_at" => "2026-06-11T10:00:00Z",
          "unsafe" => {:ok, %{ref: make_ref(), at: ~U[2026-06-11 10:00:00Z]}}
        }
      ]

      result = %{
        answer: "answer",
        confidence_score: 0.91,
        latency_ms: 88,
        prompt_tokens: 10,
        completion_tokens: 12,
        total_tokens: 22,
        trace: trace,
        measurements: %{
          "latency_ms" => 88,
          "input_tokens" => 10,
          "output_tokens" => 12,
          "total_tokens" => 22
        },
        model: "openai:gpt-4o-mini",
        agent: %{id: 12, name: "Answering"}
      }

      incoming = %Zaq.Engine.Messages.Incoming{
        content: "Question",
        channel_id: "chan-trace",
        author_id: "user-trace",
        provider: :mattermost
      }

      assert {:ok, %{conversation_id: _, assistant_message_id: _}} =
               complete_exchange(incoming, result)

      [conv] = Conversations.list_conversations(channel_user_id: "user-trace")
      messages = Conversations.list_messages(conv)
      assistant = Enum.find(messages, &(&1.role == "assistant"))

      assert Jason.encode!(assistant.trace)
      assert [%{"id" => "llm-1", "type" => "content", "unsafe" => unsafe}] = assistant.trace
      assert is_list(unsafe)
      refute Map.has_key?(assistant.metadata, "tool_calls")
      assert assistant.prompt_tokens == 10
      assert assistant.completion_tokens == 12
      assert assistant.total_tokens == 22

      assert assistant.metadata["measurements"] == %{
               "latency_ms" => 88
             }

      assert assistant.metadata["model"] == "openai:gpt-4o-mini"
      assert assistant.metadata["agent"] == %{"id" => 12, "name" => "Answering"}
    end

    test "persists attachment metadata without bytes or events and accepts attachment-only input" do
      source =
        CommunicationMedia.source_metadata("mattermost", "file-1", %{
          "source_author_id" => "attachment-user"
        })

      attachment = %Record{
        id: "file-1",
        kind: :file,
        name: "photo.png",
        mime_type: "image/png",
        size: 4,
        content: <<0, 1, 2, 3>>,
        attributes: %{
          "source_type" => "communication_media",
          "provider" => "mattermost",
          "source_id" => "file-1",
          "materialization_source" => source
        },
        raw: %{token: "secret"},
        materialization_handle: "signed-handle"
      }

      incoming = %Zaq.Engine.Messages.Incoming{
        content: "",
        channel_id: "chan-attachment",
        author_id: "attachment-user",
        provider: :mattermost,
        attachments: [attachment]
      }

      result = %{
        answer: "I can inspect the attachment when needed.",
        confidence_score: 0.9,
        latency_ms: 20,
        prompt_tokens: 1,
        completion_tokens: 2,
        total_tokens: 3
      }

      assert {:ok, %{conversation_id: conversation_id}} = complete_exchange(incoming, result)

      conversation = Conversations.get_conversation!(conversation_id)
      user_message = Enum.find(Conversations.list_messages(conversation), &(&1.role == "user"))

      assert user_message.content == ""
      assert [stored] = user_message.metadata["attachments"]
      assert stored["id"] == "file-1"
      assert stored["kind"] == "file"
      assert stored["name"] == "photo.png"
      refute Map.has_key?(stored, "content")
      refute Map.has_key?(stored, "raw")
      refute Map.has_key?(stored, "materialization_handle")
      assert stored["attributes"] == %{"materialization_source" => source}
    end

    test "falls back to normalized email thread id then message id then author" do
      result = %{
        answer: "Handled.",
        confidence_score: 0.9,
        latency_ms: 50,
        prompt_tokens: 1,
        completion_tokens: 2,
        total_tokens: 3
      }

      with_thread_id = %Zaq.Engine.Messages.Incoming{
        content: "Thread id only",
        channel_id: "email",
        author_id: "sender@example.com",
        provider: :email,
        thread_id: "<thread-only@example.com>",
        message_id: "<message-a@example.com>",
        metadata: %{"email" => "not-a-map"}
      }

      with_message_id = %Zaq.Engine.Messages.Incoming{
        content: "Message id only",
        channel_id: "email",
        author_id: "sender@example.com",
        provider: :email,
        message_id: "<message-only@example.com>",
        metadata: %{}
      }

      with_author = %Zaq.Engine.Messages.Incoming{
        content: "Author only",
        channel_id: "email",
        author_id: "fallback-author@example.com",
        provider: :email,
        metadata: nil
      }

      assert {:ok, _} = complete_exchange(with_thread_id, result)
      assert {:ok, _} = complete_exchange(with_message_id, result)
      assert {:ok, _} = complete_exchange(with_author, result)

      ids =
        Conversations.list_conversations(channel_type: "email:imap")
        |> Enum.map(& &1.channel_user_id)

      assert "thread-only@example.com" in ids
      assert "message-only@example.com" in ids
      assert "fallback-author@example.com" in ids
    end

    test "accepts atom-keyed email metadata and defaults unknown providers to api" do
      result = %{
        answer: "Handled.",
        confidence_score: 0.9,
        latency_ms: 50,
        prompt_tokens: 1,
        completion_tokens: 2,
        total_tokens: 3
      }

      email = %Zaq.Engine.Messages.Incoming{
        content: "Atom metadata",
        channel_id: "email",
        author_id: "sender@example.com",
        provider: :email,
        metadata: %{email: %{thread_key: "atom-thread"}}
      }

      api = %Zaq.Engine.Messages.Incoming{
        content: "Unknown provider",
        channel_id: "api",
        author_id: "api-user",
        provider: 123
      }

      assert {:ok, _} = complete_exchange(email, result)
      assert {:ok, _} = complete_exchange(api, result)

      [email_conv] = Conversations.list_conversations(channel_user_id: "atom-thread")
      [api_conv] = Conversations.list_conversations(channel_user_id: "api-user")

      assert email_conv.channel_type == "email:imap"
      assert api_conv.channel_type == "api"
    end

    test "defaults nil provider, metadata, and author to an api conversation keyed by channel_id" do
      incoming = %Zaq.Engine.Messages.Incoming{
        content: "Direct API history",
        channel_id: "api-history-channel",
        author_id: nil,
        provider: nil,
        metadata: nil
      }

      assert {:ok, %{conversation_id: conversation_id}} =
               persist_message_history(incoming, %{content: "Assistant response"})

      conversation = Conversations.get_conversation!(conversation_id)
      assert conversation.channel_type == "api"
      assert conversation.channel_user_id == incoming.channel_id
      refute Map.has_key?(conversation.metadata, "author_id")
      assert [%{role: "assistant"}] = Conversations.list_messages(conversation)
    end

    test "defaults a non-atom and non-binary provider to api keyed by author" do
      incoming = %Zaq.Engine.Messages.Incoming{
        content: "Unknown provider",
        channel_id: "api-provider-channel",
        author_id: "api-provider-author",
        provider: 123,
        metadata: nil
      }

      assert {:ok, %{conversation_id: conversation_id}} =
               Zaq.ConversationLifecycleFixtures.complete_exchange(incoming, %{
                 answer: "API reply"
               })

      conversation = Conversations.get_conversation!(conversation_id)
      assert conversation.channel_type == "api"
      assert conversation.channel_user_id == incoming.author_id
    end
  end

  describe "persist_message_history/2" do
    test "isolates communication history by configuration, channel, participant, and thread" do
      config_one = channel_config_fixture("mattermost")
      config_two = channel_config_fixture("discord")

      identity = fn overrides ->
        Map.merge(
          %{
            "channel_type" => "mattermost",
            "key" => nil,
            "channel_config_id" => config_one.id,
            "channel_id" => "town-square",
            "thread_id" => "root-1",
            "participant_id" => "user-1",
            "scoped" => true
          },
          overrides
        )
      end

      incoming = fn overrides ->
        conversation = identity.(Map.get(overrides, :identity, %{}))

        struct!(Zaq.Engine.Messages.Incoming, %{
          content: "hello",
          channel_id: conversation["channel_id"],
          author_id: conversation["participant_id"],
          provider: :mattermost,
          thread_id: conversation["thread_id"],
          metadata: %{"conversation" => conversation}
        })
      end

      base = incoming.(%{})

      assert {:ok, %{conversation_id: conversation_id}} =
               Conversations.persist_message_history(base, %{content: "first"})

      assert {:ok, %{conversation_id: ^conversation_id}} =
               Conversations.persist_message_history(base, %{content: "second"})

      for changed <- [
            %{"channel_config_id" => config_two.id},
            %{"channel_id" => "other-room"},
            %{"thread_id" => "root-2"},
            %{"thread_id" => nil},
            %{"participant_id" => "user-2"}
          ] do
        assert {:ok, %{conversation_id: other_id}} =
                 Conversations.persist_message_history(incoming.(%{identity: changed}), %{
                   content: "isolated"
                 })

        other = Conversations.get_conversation!(other_id)

        assert other.channel_config_id ==
                 Map.get(changed, "channel_config_id", config_one.id)

        assert other.external_channel_id == Map.get(changed, "channel_id", "town-square")
        assert other.external_thread_id == Map.get(changed, "thread_id", "root-1")
        assert other.channel_user_id == Map.get(changed, "participant_id", "user-1")

        refute other_id == conversation_id,
               "expected an isolated conversation for #{inspect(changed)}"
      end

      conversation = Conversations.get_conversation!(conversation_id)
      assert conversation.channel_config_id == config_one.id
      assert conversation.external_channel_id == "town-square"
      assert conversation.external_thread_id == "root-1"
      assert conversation.channel_user_id == "user-1"
    end

    test "does not reuse a mixed legacy conversation for newly scoped channel history" do
      {:ok, legacy} =
        Conversations.create_conversation(%{
          channel_type: "mattermost",
          channel_user_id: "legacy-user"
        })

      incoming = %Zaq.Engine.Messages.Incoming{
        content: "new scoped message",
        channel_id: "room-1",
        author_id: "legacy-user",
        provider: :mattermost,
        metadata: %{
          "conversation" => %{
            "channel_type" => "mattermost",
            "key" => nil,
            "channel_config_id" => nil,
            "channel_id" => "room-1",
            "thread_id" => nil,
            "participant_id" => "legacy-user",
            "scoped" => true
          }
        }
      }

      assert {:ok, %{conversation_id: scoped_id}} =
               Conversations.persist_message_history(incoming, %{content: "new response"})

      refute scoped_id == legacy.id
      assert Conversations.get_conversation!(scoped_id).external_channel_id == "room-1"
    end

    test "rejects an explicit conversation from another communication scope" do
      config = channel_config_fixture("mattermost")

      {:ok, existing} =
        Conversations.create_conversation(%{
          channel_type: "mattermost",
          channel_user_id: "user-1",
          channel_config_id: config.id,
          external_channel_id: "room-1",
          external_thread_id: "root-1"
        })

      incoming = %Zaq.Engine.Messages.Incoming{
        content: "wrong room",
        channel_id: "room-2",
        author_id: "user-1",
        provider: :mattermost,
        metadata: %{
          "conversation_id" => existing.id,
          "conversation" => %{
            "channel_type" => "mattermost",
            "key" => nil,
            "channel_config_id" => config.id,
            "channel_id" => "room-2",
            "thread_id" => "root-1",
            "participant_id" => "user-1",
            "scoped" => true
          }
        }
      }

      assert {:error, :conversation_scope_mismatch} =
               Conversations.persist_message_history(incoming, %{content: "must not append"})

      assert Conversations.list_messages(existing) == []
    end

    test "creates a conversation and stores exactly one assistant message by default" do
      incoming = %Zaq.Engine.Messages.Incoming{
        content: "Routing envelope content",
        channel_id: "chan-history",
        author_id: "history-user-#{System.unique_integer([:positive])}",
        provider: :mattermost
      }

      assert {:ok, %{conversation_id: conversation_id, message_id: message_id}} =
               persist_message_history(incoming, %{
                 content: "Assistant initiated follow-up"
               })

      conversation = Conversations.get_conversation!(conversation_id)
      assert conversation.channel_type == "mattermost"
      assert conversation.channel_user_id == incoming.author_id

      [message] = Conversations.list_messages(conversation)
      assert message.id == message_id
      assert message.role == "assistant"
      assert message.content == "Assistant initiated follow-up"
    end

    test "appends to an existing conversation when metadata carries conversation_id" do
      {:ok, existing} =
        Conversations.create_conversation(%{
          channel_type: "mattermost",
          channel_user_id: "persist-history-existing-#{System.unique_integer([:positive])}"
        })

      incoming = %Zaq.Engine.Messages.Incoming{
        content: "ignored",
        channel_id: "chan-existing",
        author_id: "author-existing",
        provider: :mattermost,
        metadata: %{conversation_id: existing.id}
      }

      existing_id = existing.id

      assert {:ok, %{conversation_id: ^existing_id, message_id: _}} =
               Conversations.persist_message_history(incoming, %{
                 role: "user",
                 content: "Manual user note"
               })

      [message] = Conversations.list_messages(existing)
      assert message.role == "user"
      assert message.content == "Manual user note"
    end

    test "reuses email topic grouping for assistant-initiated messages" do
      thread_key = "history-thread-#{System.unique_integer([:positive])}@example.com"

      first = %Zaq.Engine.Messages.Incoming{
        content: "First follow-up",
        channel_id: "sender@example.com",
        author_id: "sender@example.com",
        provider: :email,
        metadata: %{"email" => %{"thread_key" => thread_key}}
      }

      second = %Zaq.Engine.Messages.Incoming{
        content: "Second follow-up",
        channel_id: "sender@example.com",
        author_id: "sender@example.com",
        provider: :email,
        metadata: %{"email" => %{"thread_key" => thread_key}}
      }

      assert {:ok, %{conversation_id: conversation_id}} =
               persist_message_history(first, %{content: "First assistant message"})

      assert {:ok, %{conversation_id: ^conversation_id}} =
               persist_message_history(second, %{
                 content: "Second assistant message"
               })

      conversation = Conversations.get_conversation!(conversation_id)
      assert conversation.channel_type == "email:imap"
      assert conversation.channel_user_id == thread_key

      assert Enum.map(Conversations.list_messages(conversation), & &1.content) == [
               "First assistant message",
               "Second assistant message"
             ]
    end

    test "normalizes email:smtp delivery provider and groups by subject metadata" do
      subject = "Quarterly check-in #{System.unique_integer([:positive])}"

      first = %Zaq.Engine.Messages.Incoming{
        content: "First outbound",
        channel_id: "recipient@example.com",
        author_id: "recipient@example.com",
        provider: "email:smtp",
        metadata: %{"subject" => subject}
      }

      second = %Zaq.Engine.Messages.Incoming{
        content: "Second outbound",
        channel_id: "recipient@example.com",
        author_id: "recipient@example.com",
        provider: "email:smtp",
        metadata: %{"subject" => subject}
      }

      assert {:ok, %{conversation_id: conversation_id}} =
               persist_message_history(first, %{content: "First assistant message"})

      assert {:ok, %{conversation_id: ^conversation_id}} =
               persist_message_history(second, %{
                 content: "Second assistant message"
               })

      conversation = Conversations.get_conversation!(conversation_id)
      assert conversation.channel_type == "email:imap"
      assert conversation.channel_user_id == subject
    end

    test "assigns explicit person_id to assistant-initiated history conversation" do
      {:ok, person} = People.create_person(%{full_name: "History Person"})

      incoming = %Zaq.Engine.Messages.Incoming{
        content: "Outbound body",
        channel_id: "mattermost-dm-#{System.unique_integer([:positive])}",
        author_id: "mattermost-dm-#{System.unique_integer([:positive])}",
        provider: "mattermost"
      }

      assert {:ok, %{conversation_id: conversation_id}} =
               persist_message_history(incoming, %{
                 content: "Outbound body",
                 person_id: person.id
               })

      conversation = Conversations.get_conversation!(conversation_id)
      assert conversation.person_id == person.id
    end

    test "sets title from metadata subject and does not overwrite existing title" do
      subject = "Your team's AI-powered company brain"

      incoming = %Zaq.Engine.Messages.Incoming{
        content: "Outbound body",
        channel_id: "mattermost-title-#{System.unique_integer([:positive])}",
        author_id: "mattermost-title-#{System.unique_integer([:positive])}",
        provider: "mattermost",
        metadata: %{"subject" => subject}
      }

      assert {:ok, %{conversation_id: conversation_id}} =
               persist_message_history(incoming, %{
                 content: "Outbound body",
                 metadata: %{"subject" => subject}
               })

      conversation = Conversations.get_conversation!(conversation_id)
      assert conversation.title == subject

      assert {:ok, _} =
               persist_message_history(
                 %{
                   incoming
                   | metadata: %{"subject" => "Replacement", conversation_id: conversation_id}
                 },
                 %{content: "Second body", metadata: %{"subject" => "Replacement"}}
               )

      assert Conversations.get_conversation!(conversation_id).title == subject
    end

    test "leaves the title nil for blank or whitespace history subjects" do
      for subject <- ["", "   "] do
        incoming = %Zaq.Engine.Messages.Incoming{
          content: "Untitled outbound body",
          channel_id: "untitled-#{System.unique_integer([:positive])}",
          author_id: "untitled-author-#{System.unique_integer([:positive])}",
          provider: "mattermost",
          metadata: %{"subject" => subject}
        }

        assert {:ok, %{conversation_id: conversation_id}} =
                 persist_message_history(incoming, %{
                   content: "Untitled assistant body",
                   metadata: %{"subject" => subject}
                 })

        assert is_nil(Conversations.get_conversation!(conversation_id).title)
      end
    end
  end

  describe "get_authorized_trace_artifact/2" do
    test "returns not_found for invalid artifact id or user" do
      user = user_fixture()

      assert {:error, :not_found} =
               Conversations.get_authorized_trace_artifact(Ecto.UUID.generate(), nil)

      assert {:error, :not_found} =
               Conversations.get_authorized_trace_artifact(nil, user)
    end
  end

  test "stores external_message_id when result has status_message_id" do
    incoming = %Zaq.Engine.Messages.Incoming{
      content: "Rate this",
      channel_id: "chan-rate",
      author_id: "user-rate",
      provider: :telegram
    }

    result = %{
      answer: "OK.",
      confidence_score: 0.95,
      latency_ms: 50,
      prompt_tokens: 5,
      completion_tokens: 10,
      total_tokens: 15,
      status_message_id: 194
    }

    assert {:ok, %{conversation_id: conv_id}} =
             Zaq.ConversationLifecycleFixtures.complete_exchange(incoming, result)

    conv = Conversations.get_conversation!(conv_id)
    messages = Conversations.list_messages(conv)
    assistant = Enum.find(messages, &(&1.role == "assistant"))

    assert assistant.metadata["external_message_id"] == 194
  end

  test "stores external_message_id when result has message_id" do
    incoming = %Zaq.Engine.Messages.Incoming{
      content: "Rate this too",
      channel_id: "chan-rate-2",
      author_id: "user-rate-2",
      provider: :telegram
    }

    result = %{
      answer: "OK.",
      confidence_score: 0.95,
      latency_ms: 50,
      prompt_tokens: 5,
      completion_tokens: 10,
      total_tokens: 15,
      message_id: 195
    }

    assert {:ok, %{conversation_id: conv_id}} =
             Zaq.ConversationLifecycleFixtures.complete_exchange(incoming, result)

    conv = Conversations.get_conversation!(conv_id)
    messages = Conversations.list_messages(conv)
    assistant = Enum.find(messages, &(&1.role == "assistant"))

    assert assistant.metadata["external_message_id"] == 195
  end

  # ── add_message/2 ──────────────────────────────────────────────────

  describe "add_message/2" do
    test "adds user message to conversation" do
      {:ok, conv} = Conversations.create_conversation(conv_attrs())
      assert {:ok, msg} = Conversations.add_message(conv, %{role: "user", content: "Hello ZAQ"})
      assert msg.role == "user"
      assert msg.content == "Hello ZAQ"
      assert msg.conversation_id == conv.id
    end

    test "adds assistant message with full metadata" do
      {:ok, conv} = Conversations.create_conversation(conv_attrs())

      attrs = %{
        role: "assistant",
        content: "Here is the answer.",
        model: "gpt-4",
        prompt_tokens: 100,
        completion_tokens: 50,
        confidence_score: 0.9,
        sources: [%{"id" => "doc1", "title" => "Doc 1", "score" => 0.95}],
        latency_ms: 1200
      }

      assert {:ok, msg} = Conversations.add_message(conv, attrs)
      assert msg.model == "gpt-4"
      assert msg.prompt_tokens == 100
      assert msg.confidence_score == 0.9
    end

    test "records assistant telemetry points and flushes them to storage" do
      config = channel_config_fixture("mattermost")

      {:ok, conv} =
        Conversations.create_conversation(
          conv_attrs(%{channel_type: "mattermost", channel_config_id: config.id})
        )

      assert {:ok, msg} = Conversations.add_message(conv, %{role: "assistant", content: "answer"})
      assert msg.role == "assistant"

      assert :ok = Buffer.flush()

      point =
        Repo.one(
          from p in Point,
            where:
              p.metric_key == "qa.answer.count" and
                p.dimension_key ==
                  ^"channel_config_id=#{config.id}|channel_type=mattermost|role=assistant"
        )

      assert %Point{} = point

      assert point.dimensions == %{
               "channel_config_id" => to_string(config.id),
               "channel_type" => "mattermost",
               "role" => "assistant"
             }
    end

    test "adds assistant message with trace" do
      {:ok, conv} = Conversations.create_conversation(conv_attrs())

      trace = [
        %{
          "id" => "llm-1",
          "type" => "content",
          "content" => "streamed",
          "turn_id" => "0",
          "started_at" => "2026-06-11T10:00:00Z"
        }
      ]

      assert {:ok, msg} =
               Conversations.add_message(conv, %{
                 role: "assistant",
                 content: "answer",
                 trace: trace
               })

      assert msg.trace == trace
    end

    test "rejects invalid role" do
      {:ok, conv} = Conversations.create_conversation(conv_attrs())

      assert {:error, changeset} =
               Conversations.add_message(conv, %{role: "system", content: "x"})

      assert %{role: _} = errors_on(changeset)
    end
  end

  # ── list_messages/1 ─────────────────────────────────────────────────

  describe "list_messages/1" do
    test "returns messages in insertion order" do
      {:ok, conv} = Conversations.create_conversation(conv_attrs())
      {:ok, _m1} = Conversations.add_message(conv, %{role: "user", content: "first"})
      {:ok, _m2} = Conversations.add_message(conv, %{role: "assistant", content: "second"})

      messages = Conversations.list_messages(conv)
      assert length(messages) == 2
      assert hd(messages).content == "first"
      assert List.last(messages).content == "second"
    end
  end

  # ── list_messages/2 :limit (Comment 56 — push LIMIT into SQL) ────────

  describe "list_messages/2 :limit" do
    test "limits the number of messages returned via SQL" do
      {:ok, conv} = Conversations.create_conversation(conv_attrs())

      for i <- 1..8 do
        {:ok, _} = Conversations.add_message(conv, %{role: "user", content: "m#{i}"})
      end

      assert length(Conversations.list_messages(conv, limit: 3)) == 3
    end

    test "without :limit returns all messages (back-compat with /1)" do
      {:ok, conv} = Conversations.create_conversation(conv_attrs())

      for i <- 1..4 do
        {:ok, _} = Conversations.add_message(conv, %{role: "user", content: "m#{i}"})
      end

      assert length(Conversations.list_messages(conv)) == 4
      assert length(Conversations.list_messages(conv, [])) == 4
    end

    test "keeps ascending inserted_at order under the limit" do
      {:ok, conv} = Conversations.create_conversation(conv_attrs())
      {:ok, _} = Conversations.add_message(conv, %{role: "user", content: "first"})
      {:ok, _} = Conversations.add_message(conv, %{role: "assistant", content: "second"})

      assert [%{content: "first"}] = Conversations.list_messages(conv, limit: 1)
    end
  end

  # ── rate_message/2 ──────────────────────────────────────────────────

  describe "rate_message/2" do
    test "creates rating for authenticated user" do
      user = user_fixture()
      {:ok, conv} = Conversations.create_conversation(conv_attrs())
      {:ok, msg} = Conversations.add_message(conv, %{role: "assistant", content: "answer"})

      assert {:ok, rating} = Conversations.rate_message(msg, %{user_id: user.id, rating: 5})
      assert rating.rating == 5
      assert rating.user_id == user.id
    end

    test "creates rating for channel user" do
      {:ok, conv} = Conversations.create_conversation(conv_attrs())
      {:ok, msg} = Conversations.add_message(conv, %{role: "assistant", content: "answer"})

      assert {:ok, rating} =
               Conversations.rate_message(msg, %{channel_user_id: "mm_xyz", rating: 3})

      assert rating.channel_user_id == "mm_xyz"
    end

    test "rejects rating outside 1-5" do
      {:ok, conv} = Conversations.create_conversation(conv_attrs())
      {:ok, msg} = Conversations.add_message(conv, %{role: "assistant", content: "answer"})

      assert {:error, changeset} = Conversations.rate_message(msg, %{rating: 6})
      assert %{rating: _} = errors_on(changeset)

      assert {:error, changeset2} = Conversations.rate_message(msg, %{rating: 0})
      assert %{rating: _} = errors_on(changeset2)
    end
  end

  # ── rate_message_by_id/2 ────────────────────────────────────────────

  describe "rate_message_by_id/2" do
    test "creates a new rating by message UUID" do
      user = user_fixture()
      {:ok, conv} = Conversations.create_conversation(conv_attrs())
      {:ok, msg} = Conversations.add_message(conv, %{role: "assistant", content: "answer"})

      assert {:ok, rating} =
               Conversations.rate_message_by_id(msg.id, %{user_id: user.id, rating: 5})

      assert rating.rating == 5
      assert rating.message_id == msg.id
    end

    test "returns an error changeset when attrs contain an invalid rating" do
      {:ok, conv} = Conversations.create_conversation(conv_attrs())
      {:ok, msg} = Conversations.add_message(conv, %{role: "assistant", content: "answer"})

      assert {:error, changeset} = Conversations.rate_message_by_id(msg.id, %{rating: 6})
      assert %{rating: _} = errors_on(changeset)
    end

    test "updates existing rating (upsert) for the same user" do
      user = user_fixture()
      {:ok, conv} = Conversations.create_conversation(conv_attrs())
      {:ok, msg} = Conversations.add_message(conv, %{role: "assistant", content: "answer"})

      {:ok, _} = Conversations.rate_message_by_id(msg.id, %{user_id: user.id, rating: 5})

      assert {:ok, updated} =
               Conversations.rate_message_by_id(msg.id, %{user_id: user.id, rating: 1})

      assert updated.rating == 1
    end

    test "stores comment on negative feedback" do
      user = user_fixture()
      {:ok, conv} = Conversations.create_conversation(conv_attrs())
      {:ok, msg} = Conversations.add_message(conv, %{role: "assistant", content: "answer"})

      assert {:ok, rating} =
               Conversations.rate_message_by_id(msg.id, %{
                 user_id: user.id,
                 rating: 1,
                 comment: "Not factually correct\nmore details here"
               })

      assert rating.comment == "Not factually correct\nmore details here"
    end

    test "returns error for unknown message id" do
      user = user_fixture()

      assert {:error, :not_found} =
               Conversations.rate_message_by_id(Ecto.UUID.generate(), %{
                 user_id: user.id,
                 rating: 3
               })
    end

    test "returns changeset error for invalid rating on an existing message" do
      {:ok, conv} = Conversations.create_conversation(conv_attrs())
      {:ok, msg} = Conversations.add_message(conv, %{role: "assistant", content: "answer"})

      assert {:error, changeset} = Conversations.rate_message_by_id(msg.id, %{rating: 6})
      assert %{rating: _} = errors_on(changeset)
    end
  end

  # ── list_messages/1 ratings preload ─────────────────────────────────

  describe "list_messages/1 ratings preload" do
    test "preloads ratings on returned messages" do
      user = user_fixture()
      {:ok, conv} = Conversations.create_conversation(conv_attrs())
      {:ok, msg} = Conversations.add_message(conv, %{role: "assistant", content: "answer"})
      {:ok, _} = Conversations.rate_message(msg, %{user_id: user.id, rating: 4})

      [loaded_msg] =
        Conversations.list_messages(conv)
        |> Enum.filter(&(&1.role == "assistant"))

      assert [rating] = loaded_msg.ratings
      assert rating.rating == 4
    end

    test "preloads empty ratings list when no ratings exist" do
      {:ok, conv} = Conversations.create_conversation(conv_attrs())
      {:ok, _} = Conversations.add_message(conv, %{role: "assistant", content: "answer"})

      [msg] = Conversations.list_messages(conv)
      assert msg.ratings == []
    end
  end

  # ── share_conversation/2 ────────────────────────────────────────────

  describe "share_conversation/2" do
    test "creates share with auto-generated token" do
      {:ok, conv} = Conversations.create_conversation(conv_attrs())
      assert {:ok, share} = Conversations.share_conversation(conv, %{permission: "read"})
      assert is_binary(share.share_token)
      assert String.length(share.share_token) > 0
    end

    test "creates share for specific user" do
      user = user_fixture()
      {:ok, conv} = Conversations.create_conversation(conv_attrs())

      assert {:ok, share} =
               Conversations.share_conversation(conv, %{
                 shared_with_user_id: user.id,
                 permission: "read"
               })

      assert share.shared_with_user_id == user.id
      assert share.permission == "read"
    end

    test "token is unique across shares" do
      {:ok, conv1} = Conversations.create_conversation(conv_attrs())
      {:ok, conv2} = Conversations.create_conversation(conv_attrs())

      {:ok, share1} = Conversations.share_conversation(conv1, %{permission: "read"})
      {:ok, share2} = Conversations.share_conversation(conv2, %{permission: "read"})

      assert share1.share_token != share2.share_token
    end
  end

  # ── get_conversation_by_token/1 ─────────────────────────────────────

  describe "get_conversation_by_token/1" do
    test "returns conversation for valid token" do
      {:ok, conv} = Conversations.create_conversation(conv_attrs())
      {:ok, share} = Conversations.share_conversation(conv, %{permission: "read"})

      result = Conversations.get_conversation_by_token(share.share_token)
      assert result.id == conv.id
    end

    test "returns nil for unknown token" do
      assert is_nil(Conversations.get_conversation_by_token("nonexistent_token_xyz"))
    end
  end

  # ── revoke_share/1 ──────────────────────────────────────────────────

  describe "revoke_share/1" do
    test "deletes the share" do
      {:ok, conv} = Conversations.create_conversation(conv_attrs())
      {:ok, share} = Conversations.share_conversation(conv, %{permission: "read"})

      assert {:ok, _} = Conversations.revoke_share(share)
      assert is_nil(Conversations.get_conversation_by_token(share.share_token))
    end
  end

  # ── get_conversation/1 ──────────────────────────────────────────────

  describe "get_conversation/1" do
    test "returns conversation by id" do
      {:ok, conv} = Conversations.create_conversation(conv_attrs())
      assert %{id: id} = Conversations.get_conversation(conv.id)
      assert id == conv.id
    end

    test "returns nil for unknown id" do
      assert is_nil(Conversations.get_conversation(Ecto.UUID.generate()))
    end
  end

  # ── list_conversations/1 edge cases ─────────────────────────────────

  describe "list_conversations/1 additional filters" do
    test "returns all conversations when called with no opts" do
      {:ok, c1} = Conversations.create_conversation(conv_attrs())
      {:ok, c2} = Conversations.create_conversation(conv_attrs())

      ids = Conversations.list_conversations() |> Enum.map(& &1.id)
      assert c1.id in ids
      assert c2.id in ids
    end

    test "filters by channel_type" do
      {:ok, mm_conv} =
        Conversations.create_conversation(%{
          channel_type: "mattermost",
          channel_user_id: "filter_ct_#{System.unique_integer([:positive])}"
        })

      {:ok, _bo_conv} = Conversations.create_conversation(conv_attrs())

      results = Conversations.list_conversations(channel_type: "mattermost")
      assert Enum.any?(results, &(&1.id == mm_conv.id))
      assert Enum.all?(results, &(&1.channel_type == "mattermost"))
    end

    test "respects limit opt" do
      for _ <- 1..3 do
        Conversations.create_conversation(conv_attrs())
      end

      results = Conversations.list_conversations(limit: 2)
      assert length(results) <= 2
    end

    test "returns telegram conversations with nil channel_user_id without crashing" do
      {:ok, conv} =
        Conversations.create_conversation(%{
          channel_type: "telegram",
          channel_user_id: nil
        })

      [loaded] = Conversations.list_conversations(channel_type: "telegram")

      assert loaded.id == conv.id
      assert loaded.person_id == nil
    end
  end

  # ── get_or_create_conversation_for_channel/3 edge cases ─────────────

  describe "get_or_create_conversation_for_channel/3 edge cases" do
    test "always creates a new conversation when channel_user_id is nil" do
      {:ok, first} =
        Conversations.get_or_create_conversation_for_channel(nil, "bo", nil)

      {:ok, second} =
        Conversations.get_or_create_conversation_for_channel(nil, "bo", nil)

      assert first.id != second.id
    end

    test "returns different conversations when channel_config_id differs (nil vs nil is same)" do
      # Two calls with the same channel_user_id, channel_type, and both nil channel_config_id
      # should return the same existing conversation
      channel_user_id = "scoped_user_#{System.unique_integer([:positive])}"

      {:ok, conv_a} =
        Conversations.get_or_create_conversation_for_channel(channel_user_id, "mattermost", nil)

      {:ok, conv_a2} =
        Conversations.get_or_create_conversation_for_channel(channel_user_id, "mattermost", nil)

      assert conv_a.id == conv_a2.id
    end

    test "scopes active lookup by channel_config_id" do
      config_a = channel_config_fixture("mattermost")
      config_b = channel_config_fixture("slack")
      channel_user_id = "scoped_user_#{System.unique_integer([:positive])}"

      {:ok, first} =
        Conversations.get_or_create_conversation_for_channel(
          channel_user_id,
          "mattermost",
          config_a.id
        )

      {:ok, second} =
        Conversations.get_or_create_conversation_for_channel(
          channel_user_id,
          "mattermost",
          config_b.id
        )

      {:ok, first_again} =
        Conversations.get_or_create_conversation_for_channel(
          channel_user_id,
          "mattermost",
          config_a.id
        )

      assert first.id == first_again.id
      assert second.id != first.id
    end

    test "does not return archived conversation for existing channel user" do
      channel_user_id = "archived_user_#{System.unique_integer([:positive])}"

      {:ok, conv} =
        Conversations.get_or_create_conversation_for_channel(channel_user_id, "mattermost", nil)

      {:ok, _archived} = Conversations.archive_conversation(conv)

      {:ok, new_conv} =
        Conversations.get_or_create_conversation_for_channel(channel_user_id, "mattermost", nil)

      assert new_conv.id != conv.id
      assert new_conv.status == "active"
    end
  end

  # ── get_rating/2 ────────────────────────────────────────────────────

  describe "get_rating/2" do
    test "returns rating for authenticated user" do
      user = user_fixture()
      {:ok, conv} = Conversations.create_conversation(conv_attrs())
      {:ok, msg} = Conversations.add_message(conv, %{role: "assistant", content: "reply"})
      {:ok, _rating} = Conversations.rate_message(msg, %{user_id: user.id, rating: 4})

      found = Conversations.get_rating(msg, %{user_id: user.id})
      assert found.rating == 4
      assert found.user_id == user.id
    end

    test "returns the only rating when no rater attrs are provided" do
      user = user_fixture()
      {:ok, conv} = Conversations.create_conversation(conv_attrs())
      {:ok, msg} = Conversations.add_message(conv, %{role: "assistant", content: "reply"})
      {:ok, rating} = Conversations.rate_message(msg, %{user_id: user.id, rating: 4})

      assert found = Conversations.get_rating(msg, %{})
      assert found.id == rating.id
      assert found.rating == 4
    end

    test "returns rating for channel user" do
      {:ok, conv} = Conversations.create_conversation(conv_attrs())
      {:ok, msg} = Conversations.add_message(conv, %{role: "assistant", content: "reply"})

      {:ok, _rating} =
        Conversations.rate_message(msg, %{channel_user_id: "mm_get_rating_test", rating: 2})

      found = Conversations.get_rating(msg, %{channel_user_id: "mm_get_rating_test"})
      assert found.rating == 2
    end

    test "returns nil when no rating exists for user" do
      user = user_fixture()
      {:ok, conv} = Conversations.create_conversation(conv_attrs())
      {:ok, msg} = Conversations.add_message(conv, %{role: "assistant", content: "reply"})

      assert is_nil(Conversations.get_rating(msg, %{user_id: user.id}))
    end

    test "returns a rating when no rater filter is provided" do
      user = user_fixture()
      {:ok, conv} = Conversations.create_conversation(conv_attrs())
      {:ok, msg} = Conversations.add_message(conv, %{role: "assistant", content: "reply"})
      {:ok, rating} = Conversations.rate_message(msg, %{user_id: user.id, rating: 4})

      assert Conversations.get_rating(msg, %{}).id == rating.id
    end
  end

  # ── update_rating/2 ─────────────────────────────────────────────────

  describe "update_rating/2" do
    test "updates the rating value" do
      user = user_fixture()
      {:ok, conv} = Conversations.create_conversation(conv_attrs())
      {:ok, msg} = Conversations.add_message(conv, %{role: "assistant", content: "answer"})
      {:ok, rating} = Conversations.rate_message(msg, %{user_id: user.id, rating: 3})

      assert {:ok, updated} = Conversations.update_rating(rating, %{rating: 5})
      assert updated.rating == 5
    end

    test "rejects out-of-range update" do
      user = user_fixture()
      {:ok, conv} = Conversations.create_conversation(conv_attrs())
      {:ok, msg} = Conversations.add_message(conv, %{role: "assistant", content: "answer"})
      {:ok, rating} = Conversations.rate_message(msg, %{user_id: user.id, rating: 3})

      assert {:error, changeset} = Conversations.update_rating(rating, %{rating: 0})
      assert %{rating: _} = errors_on(changeset)
    end
  end

  # ── delete_rating/1 ─────────────────────────────────────────────────

  describe "delete_rating/1" do
    test "removes the rating" do
      user = user_fixture()
      {:ok, conv} = Conversations.create_conversation(conv_attrs())
      {:ok, msg} = Conversations.add_message(conv, %{role: "assistant", content: "answer"})
      {:ok, rating} = Conversations.rate_message(msg, %{user_id: user.id, rating: 5})

      assert {:ok, _} = Conversations.delete_rating(rating)
      assert is_nil(Conversations.get_rating(msg, %{user_id: user.id}))
    end
  end

  # ── list_shares/1 ───────────────────────────────────────────────────

  describe "list_shares/1" do
    test "returns all shares for a conversation" do
      {:ok, conv} = Conversations.create_conversation(conv_attrs())
      {:ok, _s1} = Conversations.share_conversation(conv, %{permission: "read"})
      {:ok, _s2} = Conversations.share_conversation(conv, %{permission: "read"})

      shares = Conversations.list_shares(conv)
      assert length(shares) == 2
    end

    test "returns empty list when no shares exist" do
      {:ok, conv} = Conversations.create_conversation(conv_attrs())
      assert Conversations.list_shares(conv) == []
    end

    test "does not return shares from other conversations" do
      {:ok, conv1} = Conversations.create_conversation(conv_attrs())
      {:ok, conv2} = Conversations.create_conversation(conv_attrs())
      {:ok, _share} = Conversations.share_conversation(conv1, %{permission: "read"})

      assert Conversations.list_shares(conv2) == []
    end
  end

  # ── share_conversation/2 edge cases ─────────────────────────────────

  describe "share_conversation/2 edge cases" do
    test "rejects invalid permission" do
      {:ok, conv} = Conversations.create_conversation(conv_attrs())

      assert {:error, changeset} =
               Conversations.share_conversation(conv, %{permission: "write"})

      assert %{permission: _} = errors_on(changeset)
    end
  end

  # ── archive_conversation_by_id/1 ────────────────────────────────────

  describe "archive_conversation_by_id/1" do
    test "sets conversation status to archived by id" do
      {:ok, conv} = Conversations.create_conversation(conv_attrs())
      assert :ok = Conversations.archive_conversation_by_id(conv.id)

      updated = Conversations.get_conversation!(conv.id)
      assert updated.status == "archived"
    end

    test "is idempotent when called twice" do
      {:ok, conv} = Conversations.create_conversation(conv_attrs())
      assert :ok = Conversations.archive_conversation_by_id(conv.id)
      assert :ok = Conversations.archive_conversation_by_id(conv.id)

      updated = Conversations.get_conversation!(conv.id)
      assert updated.status == "archived"
    end

    test "is a no-op for unknown id (returns :ok)" do
      assert :ok = Conversations.archive_conversation_by_id(Ecto.UUID.generate())
    end
  end

  # ── delete_conversation_by_id/1 ─────────────────────────────────────

  describe "delete_conversation_by_id/1" do
    test "deletes the conversation" do
      {:ok, conv} = Conversations.create_conversation(conv_attrs())
      assert :ok = Conversations.delete_conversation_by_id(conv.id)
      assert is_nil(Conversations.get_conversation(conv.id))
    end

    test "is a no-op for unknown id (returns :ok)" do
      assert :ok = Conversations.delete_conversation_by_id(Ecto.UUID.generate())
    end
  end

  # ── list_conversations/1 with person_id and team_id ─────────────────

  describe "list_conversations/1 person_id and team_id filters" do
    test "filters by person_id" do
      {:ok, person} =
        People.create_person(%{
          "full_name" => "Conversation Person",
          "email" => "convperson#{System.unique_integer([:positive])}@example.com"
        })

      {:ok, conv} =
        Conversations.create_conversation(conv_attrs(%{person_id: person.id}))

      {:ok, _other} = Conversations.create_conversation(conv_attrs())

      results = Conversations.list_conversations(person_id: person.id)
      assert Enum.any?(results, &(&1.id == conv.id))
      assert Enum.all?(results, &(&1.person_id == person.id))
    end

    test "filters by team_id — returns conversations for persons in that team" do
      {:ok, team} =
        People.create_team(%{name: "Conv Team #{System.unique_integer([:positive])}"})

      {:ok, person} =
        People.create_person(%{
          "full_name" => "Team Member Conv",
          "email" => "tmconv#{System.unique_integer([:positive])}@example.com"
        })

      {:ok, person} = People.assign_team(person, team.id)

      {:ok, conv} =
        Conversations.create_conversation(conv_attrs(%{person_id: person.id}))

      {:ok, _unrelated} = Conversations.create_conversation(conv_attrs())

      results = Conversations.list_conversations(team_id: team.id)
      assert Enum.any?(results, &(&1.id == conv.id))
    end
  end

  # ── list_conversations/1 search and date filters ─────────────────────

  describe "list_conversations/1 search and date filters" do
    test ":query matches conversation by title, case-insensitively" do
      {:ok, conv} =
        Conversations.create_conversation(conv_attrs(%{title: "Company X negotiation"}))

      {:ok, other} = Conversations.create_conversation(conv_attrs(%{title: "Weekly sync"}))

      ids = Conversations.list_conversations(query: "company x") |> Enum.map(& &1.id)
      assert conv.id in ids
      refute other.id in ids
    end

    test ":query matches conversation by message content" do
      {:ok, conv} = Conversations.create_conversation(conv_attrs(%{title: "Untitled"}))

      {:ok, _msg} =
        Conversations.add_message(conv, %{
          role: "user",
          content: "we decided to raise salaries by 5 percent"
        })

      {:ok, other} = Conversations.create_conversation(conv_attrs(%{title: "Untitled"}))
      {:ok, _msg} = Conversations.add_message(other, %{role: "user", content: "lunch plans"})

      ids = Conversations.list_conversations(query: "raise salaries") |> Enum.map(& &1.id)
      assert conv.id in ids
      refute other.id in ids
    end

    test ":query does not duplicate a conversation with multiple matching messages" do
      {:ok, conv} = Conversations.create_conversation(conv_attrs())
      {:ok, _} = Conversations.add_message(conv, %{role: "user", content: "budget question"})
      {:ok, _} = Conversations.add_message(conv, %{role: "assistant", content: "budget answer"})

      ids = Conversations.list_conversations(query: "budget") |> Enum.map(& &1.id)
      assert Enum.count(ids, &(&1 == conv.id)) == 1
    end

    test ":query treats SQL wildcards literally" do
      {:ok, conv} = Conversations.create_conversation(conv_attrs(%{title: "100% sure"}))
      {:ok, other} = Conversations.create_conversation(conv_attrs(%{title: "100 reasons"}))

      ids = Conversations.list_conversations(query: "100%") |> Enum.map(& &1.id)
      assert conv.id in ids
      refute other.id in ids
    end

    test "blank :query applies no filter" do
      {:ok, conv} = Conversations.create_conversation(conv_attrs())

      ids = Conversations.list_conversations(query: "   ") |> Enum.map(& &1.id)
      assert conv.id in ids
    end

    test ":from and :to bound on updated_at" do
      now = DateTime.utc_now()

      {:ok, recent} = Conversations.create_conversation(conv_attrs())
      :ok = set_updated_at(recent, DateTime.add(now, -2, :day))

      {:ok, old} = Conversations.create_conversation(conv_attrs())
      :ok = set_updated_at(old, DateTime.add(now, -40, :day))

      {:ok, future} = Conversations.create_conversation(conv_attrs())
      :ok = set_updated_at(future, DateTime.add(now, 2, :day))

      ids =
        Conversations.list_conversations(
          from: DateTime.add(now, -7, :day),
          to: now
        )
        |> Enum.map(& &1.id)

      assert recent.id in ids
      refute old.id in ids
      refute future.id in ids
    end

    test ":query composes with :person_id — never leaks another person's match" do
      person = person_fixture_for_search()
      other_person = person_fixture_for_search()

      {:ok, mine} =
        Conversations.create_conversation(
          conv_attrs(%{person_id: person.id, title: "Project Atlas decision"})
        )

      {:ok, theirs} =
        Conversations.create_conversation(
          conv_attrs(%{person_id: other_person.id, title: "Project Atlas decision"})
        )

      ids =
        Conversations.list_conversations(query: "Atlas", person_id: person.id)
        |> Enum.map(& &1.id)

      assert mine.id in ids
      refute theirs.id in ids
    end

    test ":query, :from/:to, :person_id and :limit compose" do
      now = DateTime.utc_now()
      person = person_fixture_for_search()

      convs =
        for i <- 1..3 do
          {:ok, conv} =
            Conversations.create_conversation(
              conv_attrs(%{person_id: person.id, title: "Quarterly review #{i}"})
            )

          :ok = set_updated_at(conv, DateTime.add(now, -i, :day))
          conv
        end

      {:ok, outside_range} =
        Conversations.create_conversation(
          conv_attrs(%{person_id: person.id, title: "Quarterly review old"})
        )

      :ok = set_updated_at(outside_range, DateTime.add(now, -30, :day))

      results =
        Conversations.list_conversations(
          query: "Quarterly",
          person_id: person.id,
          from: DateTime.add(now, -7, :day),
          to: now,
          limit: 2
        )

      ids = Enum.map(results, & &1.id)
      assert length(results) == 2
      refute outside_range.id in ids
      assert Enum.all?(ids, &(&1 in Enum.map(convs, fn c -> c.id end)))
    end
  end

  # ── backfill_missing_person_ids via list_conversations ───────────────

  describe "backfill_missing_person_ids" do
    test "equal identifiers on different connectors never cross-link, and missing scope stays unresolved" do
      identifier = "same-#{System.unique_integer([:positive])}"

      pairs =
        for index <- 1..2 do
          config =
            Repo.insert!(%ChannelConfig{
              name: "Backfill #{index}",
              provider: "mattermost",
              kind: "retrieval",
              url: "https://server#{index}.example.test",
              token: "",
              enabled: false
            })

          {:ok, person} = People.create_person(%{full_name: "Backfill #{index}"})

          assert {:ok, _} =
                   People.add_channel(%{
                     person_id: person.id,
                     platform: "mattermost",
                     channel_config_id: config.id,
                     channel_identifier: identifier
                   })

          {:ok, conversation} =
            Conversations.create_conversation(%{
              channel_type: "mattermost",
              channel_config_id: config.id,
              channel_user_id: identifier
            })

          {conversation.id, person.id}
        end

      {:ok, unscoped} =
        Conversations.create_conversation(%{
          channel_type: "mattermost",
          channel_user_id: identifier
        })

      resolved =
        Map.new(
          Conversations.list_conversations(channel_user_id: identifier),
          &{&1.id, &1.person_id}
        )

      for {conversation_id, person_id} <- pairs,
          do: assert(resolved[conversation_id] == person_id)

      assert resolved[unscoped.id] == nil
    end

    test "resolves person_id from PersonChannel when conversation has channel_user_id match" do
      {:ok, person} =
        People.create_person(%{
          "full_name" => "Backfill Person",
          "email" => "backfill#{System.unique_integer([:positive])}@example.com"
        })

      channel_identifier = "bf_chan_#{System.unique_integer([:positive])}"
      config = CommunicationFixtures.connector_fixture("mattermost")

      {:ok, _channel} =
        People.add_channel(%{
          "person_id" => person.id,
          "platform" => "mattermost",
          "channel_config_id" => config.id,
          "channel_identifier" => channel_identifier
        })

      {:ok, conv} =
        Conversations.create_conversation(%{
          channel_type: "mattermost",
          channel_config_id: config.id,
          channel_user_id: channel_identifier
        })

      # Confirm person_id starts nil
      assert is_nil(conv.person_id)

      results = Conversations.list_conversations(channel_user_id: channel_identifier)
      [loaded] = results
      assert loaded.person_id == person.id
    end

    test "resolves person_id via metadata author_id for email:imap conversations" do
      {:ok, person} =
        People.create_person(%{
          "full_name" => "Email Backfill",
          "email" => "emailbf#{System.unique_integer([:positive])}@example.com"
        })

      author_id = "author_#{System.unique_integer([:positive])}@example.com"
      config = CommunicationFixtures.connector_fixture("email")

      {:ok, _channel} =
        People.add_channel(%{
          "person_id" => person.id,
          "platform" => "email",
          "channel_config_id" => config.id,
          "channel_identifier" => author_id
        })

      thread_key = "thread_#{System.unique_integer([:positive])}"

      {:ok, conv} =
        Conversations.create_conversation(%{
          channel_type: "email:imap",
          channel_config_id: config.id,
          channel_user_id: thread_key,
          metadata: %{"author_id" => author_id}
        })

      assert is_nil(conv.person_id)

      results = Conversations.list_conversations(channel_user_id: thread_key)
      [loaded] = results
      assert loaded.person_id == person.id
    end

    test "skips backfill when no PersonChannel match exists" do
      {:ok, conv} =
        Conversations.create_conversation(%{
          channel_type: "mattermost",
          channel_user_id: "nomatch_#{System.unique_integer([:positive])}"
        })

      assert is_nil(conv.person_id)

      results = Conversations.list_conversations(channel_user_id: conv.channel_user_id)
      [loaded] = results
      assert is_nil(loaded.person_id)
    end
  end
end
