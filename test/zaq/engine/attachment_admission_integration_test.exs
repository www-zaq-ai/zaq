defmodule Zaq.Engine.AttachmentAdmissionIntegrationTest do
  use Zaq.DataCase, async: false
  use ExUnitProperties

  alias Jido.Chat.Telegram.Adapter
  alias Zaq.Accounts.People
  alias Zaq.Agent
  alias Zaq.Agent.ServerManager
  alias Zaq.Channels.JidoChatBridge
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Engine.Conversations
  alias Zaq.Engine.Conversations.{ExecutionRecord, Message}
  alias Zaq.Engine.{HistoryIngress, IncomingMessageRouter, IncomingMessageRouting}
  alias Zaq.Engine.LiveUpdateSettings
  alias Zaq.Event

  alias Zaq.TestSupport.{
    IntegrationAgent,
    MultiAgentOpenAIStub,
    OpenAIStub,
    ToolCallingLLMStub,
    TranscriptionFixture
  }

  setup do
    original = Application.fetch_env!(:zaq, :node_router)
    Application.put_env(:zaq, :node_router, Zaq.NodeRouter)
    on_exit(fn -> Application.put_env(:zaq, :node_router, original) end)
    :ok
  end

  test "native attachment-only capture admits one durable execution and rejects replay" do
    scope = "attachment-admission-#{Ecto.UUID.generate()}"
    agent = IntegrationAgent.create!("http://127.0.0.1:1/v1", scope, "Inspect attachments", [])
    assert {:ok, agent} = Agent.update_agent(agent, %{conversation_enabled: true})

    for {content, kind} <- [
          {nil, :voice},
          {"", :voice},
          {"Please listen", :voice},
          {"Inspect this file", :document},
          {"Hello", :text}
        ] do
      {config, person, incoming} = source_fixture(content, kind)
      assert {:ok, captured} = HistoryIngress.capture(incoming)
      assert Repo.get!(Message, captured.message_id).content == (content || "")
      assert Repo.get!(Message, captured.message_id).role == "external"
      route_to_agent(config, agent.id)

      routed = IncomingMessageRouter.route(event(incoming))
      refute match?({:error, _}, routed.response)
      assert routed.next_hop.destination == :agent
      binding = routed.assigns["conversation_binding"]
      assert binding["user_message_id"] == captured.message_id
      assert Repo.get!(Message, captured.message_id).role == "user"
      execution = Repo.get!(ExecutionRecord, binding["execution_id"])
      assert execution.user_message_id == captured.message_id
      assert execution.person_id == person.id

      execution_binding = %{
        conversation_id: binding["conversation_id"],
        user_message_id: binding["user_message_id"],
        execution_id: binding["execution_id"],
        finalization_token: binding["finalization_token"]
      }

      assert {:ok, projection} =
               Conversations.admit_execution(execution_binding, routed.actor, content)

      assert projection.input.content == (content || "")

      if content not in [nil, ""] do
        assert {:error, :unauthorized} =
                 Conversations.admit_execution(execution_binding, routed.actor, nil)
      end

      replay = IncomingMessageRouter.route(event(incoming))
      assert replay.response == {:ok, :duplicate_incoming}
      assert replay.next_hop == nil

      assert Repo.aggregate(
               from(e in ExecutionRecord, where: e.user_message_id == ^captured.message_id),
               :count
             ) == 1
    end
  end

  test "canonical adoption keeps genuine content, author and room conflicts closed" do
    {_config, person, incoming} = source_fixture(nil, :voice)
    assert {:ok, captured} = HistoryIngress.capture(incoming)
    incoming = %{incoming | person: person}

    for conflicting <- [
          %{incoming | content: "Different content"},
          %{incoming | author_id: "different-author"},
          %{incoming | channel_id: "other-room"}
        ] do
      assert {:error, _} = Conversations.admit_incoming(conflicting)
      assert Repo.get!(Message, captured.message_id).role == "external"
    end

    assert Repo.aggregate(ExecutionRecord, :count) == 0
  end

  test "images, generic files and uncertain media stay captured without automatic execution" do
    scope = "capture-only-#{Ecto.UUID.generate()}"
    agent = IntegrationAgent.create!("http://127.0.0.1:1/v1", scope, "Inspect attachments", [])
    assert {:ok, agent} = Agent.update_agent(agent, %{conversation_enabled: true})

    for content <- [nil, ""],
        kind <- [:image, :images, :document, :unknown, :missing, :conflict] do
      {config, _person, incoming} = source_fixture(content, kind)
      route_to_agent(config, agent.id)
      assert {:ok, captured} = HistoryIngress.capture(incoming)
      routed = IncomingMessageRouter.route(event(incoming))
      assert routed.next_hop == nil
      assert routed.response == {:ok, :captured_incoming}
      assert Repo.get!(Message, captured.message_id).role == "external"
      assert Repo.aggregate(ExecutionRecord, :count) == 0
    end
  end

  test "audio plus images and captioned images retain their explicit eligibility" do
    scope = "mixed-media-#{Ecto.UUID.generate()}"
    agent = IntegrationAgent.create!("http://127.0.0.1:1/v1", scope, "Inspect media", [])
    assert {:ok, agent} = Agent.update_agent(agent, %{conversation_enabled: true})

    for {content, kind} <- [{nil, :audio_images}, {"Explain this image", :image}] do
      {config, _person, incoming} = source_fixture(content, kind)
      route_to_agent(config, agent.id)
      routed = IncomingMessageRouter.route(event(incoming))
      assert routed.next_hop.destination == :agent
      assert is_binary(routed.assigns["conversation_binding"]["execution_id"])
    end
  end

  property "a filename never changes image-only automatic execution eligibility" do
    {_config, _person, incoming} = source_fixture(nil, :image)
    [image] = incoming.attachments

    check all(name <- string(:alphanumeric, max_length: 40)) do
      renamed = %{image | name: "#{name}.m4a"}

      refute IncomingMessageRouting.agent_execution_eligible?(%{
               incoming
               | attachments: [renamed]
             })
    end
  end

  test "a later text question can reference a captured image without an automatic image reply" do
    owner = self()
    answer = "I can reference your earlier image."

    {_pid, endpoint} =
      OpenAIStub.start!(
        fn conn, body ->
          case conn.request_path do
            "/v1/responses" ->
              request = Jason.decode!(body)

              text =
                request["input"]
                |> Enum.flat_map(fn
                  %{"content" => parts} when is_list(parts) ->
                    Enum.map(parts, &(&1["text"] || ""))

                  %{"content" => content} when is_binary(content) ->
                    [content]

                  _ ->
                    []
                end)
                |> Enum.join("\n")

              assert text =~ "Explain the image"
              assert text =~ ~s("id":"telegram://file/image")
              assert text =~ ~s("mime_type":"image/jpeg")
              assert text =~ ~s("materialization_handle":"mat_)
              send(owner, :earlier_image_referenced)
              {200, MultiAgentOpenAIStub.text_sse(answer, "gpt-4.1-mini")}

            "/botvoice-test/sendChatAction" ->
              {200, %{ok: true, result: true}}

            path
            when path in [
                   "/botvoice-test/sendMessage",
                   "/botvoice-test/sendRichMessage",
                   "/botvoice-test/editMessageText",
                   "/botvoice-test/editMessageRich"
                 ] ->
              if body =~ answer, do: send(owner, {:image_question_answer, body})
              telegram_reply(answer)
          end
        end,
        self()
      )

    scope = "image-follow-up-#{Ecto.UUID.generate()}"
    agent = IntegrationAgent.create!(endpoint, scope, "Answer questions about shared images", [])
    assert {:ok, agent} = Agent.update_agent(agent, %{conversation_enabled: true})
    on_exit(fn -> ServerManager.stop_server(agent) end)

    {config, _person, incoming} =
      source_fixture(nil, :image, String.trim_trailing(endpoint, "/v1"))

    assert {:ok, _} =
             LiveUpdateSettings.execute(%{
               op: :save,
               id: config.id,
               policy: %{"enabled" => false}
             })

    route_to_agent(config, agent.id)

    captured = Zaq.NodeRouter.dispatch(event(incoming))
    assert captured.response == {:ok, :captured_incoming}
    assert Repo.aggregate(ExecutionRecord, :count) == 0
    refute_received {:openai_request, _, _, _, _}

    assert {:ok, transport} =
             Adapter.transform_incoming(%{
               "message" => %{
                 "message_id" => 43,
                 "chat" => %{"id" => 123, "type" => "private"},
                 "from" => %{
                   "id" => String.to_integer(incoming.author_id),
                   "first_name" => "Voice author"
                 },
                 "text" => "Explain the image",
                 "date" => 1_700_000_001
               }
             })

    question = JidoChatBridge.to_internal(transport, config)
    delivered = Zaq.NodeRouter.dispatch(event(question))
    refute match?({:error, _}, delivered.response)
    assert delivered.request.body == answer
    assert_received :earlier_image_referenced
    assert_received {:image_question_answer, _}
    assert Repo.aggregate(ExecutionRecord, :count) == 1
    assert Repo.one!(ExecutionRecord).status == "completed"
  end

  property "missing attachment text never substitutes for nonempty source content" do
    check all(caption <- string(:alphanumeric, min_length: 1, max_length: 40), max_runs: 15) do
      {_config, person, incoming} = source_fixture(caption, :voice)
      assert {:ok, captured} = HistoryIngress.capture(incoming)

      assert {:error, :source_conflict} =
               Conversations.admit_incoming(%{incoming | person: person, content: nil})

      assert Repo.get!(Message, captured.message_id).role == "external"
      assert Repo.aggregate(ExecutionRecord, :count) == 0
    end
  end

  test "routing none and denied identity or source do not admit attachment-only work" do
    {config, _person, incoming} = source_fixture(nil, :voice)

    assert {:ok, _} =
             IncomingMessageRouting.upsert_rule(%{channel_config_id: config.id}, %{
               routing_mode: :none
             })

    none = IncomingMessageRouter.route(event(incoming))
    assert none.next_hop == nil
    assert Repo.aggregate(ExecutionRecord, :count) == 0

    denied = IncomingMessageRouter.route(%{event(incoming) | actor: %{person: nil}})
    assert match?({:error, _}, denied.response)
    assert denied.next_hop == nil

    config |> Ecto.Changeset.change(enabled: false) |> Repo.update!()
    invalid_source = IncomingMessageRouter.route(event(incoming))
    assert match?({:error, _}, invalid_source.response)
    assert invalid_source.next_hop == nil
    assert Repo.aggregate(ExecutionRecord, :count) == 0
  end

  test "a voice-only Telegram input transcribes and delivers its reply without a text follow-up" do
    answer = "Here is your answer."
    owner = self()

    chat =
      ToolCallingLLMStub.handler(
        routes: [
          %{
            match: fn _ -> true end,
            tool: "transcribe_audio",
            arguments: fn message ->
              [_, attachments] = String.split(message, "Attachments:\n", parts: 2)

              [metadata] =
                attachments |> String.split("\n\n[Input context:") |> hd() |> Jason.decode!()

              %{record: metadata}
            end
          }
        ],
        final_response: fn %{tool_result: result} ->
          assert result == %{"ok" => true, "result" => %{"text" => "Help me with my account"}}
          answer
        end
      )

    credential =
      TranscriptionFixture.configure!(
        fn conn, body ->
          case conn.request_path do
            "/v1/responses" ->
              chat.(conn, body)

            "/v1/audio/transcriptions" ->
              {200, %{text: "Help me with my account"}}

            "/botvoice-test/getFile" ->
              {200,
               %{ok: true, result: %{file_id: "voice", file_path: "voice.oga", file_size: 8}}}

            "/file/botvoice-test/voice.oga" ->
              {200, <<"OggS", 0, 2, 255, 0>>}

            "/botvoice-test/sendChatAction" ->
              {200, %{ok: true, result: true}}

            path
            when path in [
                   "/botvoice-test/sendMessage",
                   "/botvoice-test/sendRichMessage",
                   "/botvoice-test/editMessageText",
                   "/botvoice-test/editMessageRich"
                 ] ->
              if body =~ answer, do: send(owner, {:telegram_answer, body})

              telegram_reply(answer)
          end
        end,
        self()
      )

    scope = "telegram-voice-#{Ecto.UUID.generate()}"

    agent =
      IntegrationAgent.create!(credential.endpoint, scope, "Transcribe audio and answer", [
        "general.transcribe_audio"
      ])

    assert {:ok, agent} = Agent.update_agent(agent, %{conversation_enabled: true})
    on_exit(fn -> ServerManager.stop_server(agent) end)

    {config, _person, incoming} =
      source_fixture(nil, :voice, String.trim_trailing(credential.endpoint, "/v1"))

    assert {:ok, _} =
             LiveUpdateSettings.execute(%{
               op: :save,
               id: config.id,
               policy: %{"enabled" => false}
             })

    route_to_agent(config, agent.id)
    assert incoming.content == nil

    delivered = Zaq.NodeRouter.dispatch(event(incoming))
    refute match?({:error, _}, delivered.response)
    assert delivered.request.body == answer
    assert_received {:llm_tool_call, "transcribe_audio", _}

    assert_received {:llm_tool_result, "transcribe_audio",
                     %{"ok" => true, "result" => %{"text" => "Help me with my account"}}}

    assert_received {:telegram_answer, body}
    assert Jason.decode!(body)["chat_id"] in [123, "123"]
    assert body =~ answer
    refute_received {:llm_stub_error, _}

    execution = Repo.one!(ExecutionRecord)
    assert execution.status == "completed"
    assert Repo.get!(Message, execution.user_message_id).content == ""
    assert Repo.get!(Message, execution.public_answer_message_id).content == answer

    replay = Zaq.NodeRouter.dispatch(event(incoming))
    assert replay.response == {:ok, :duplicate_incoming}
    assert Repo.aggregate(ExecutionRecord, :count) == 1
    refute_received {:llm_tool_call, _, _}
  end

  defp source_fixture(content, kind, endpoint \\ "http://127.0.0.1:1") do
    author_id = System.unique_integer([:positive])

    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        name: "Telegram attachments #{Ecto.UUID.generate()}",
        provider: "telegram",
        kind: "retrieval",
        url: endpoint,
        token: "voice-test",
        enabled: true
      })
      |> Repo.insert!()

    {:ok, person} = People.create_person(%{full_name: "Voice author #{Ecto.UUID.generate()}"})

    {:ok, _} =
      People.add_channel(%{
        person_id: person.id,
        platform: "telegram",
        channel_identifier: to_string(author_id),
        channel_config_id: config.id
      })

    message = %{
      "message_id" => 42,
      "chat" => %{"id" => 123, "type" => "private"},
      "from" => %{"id" => author_id, "first_name" => "Voice author"},
      "date" => 1_700_000_000
    }

    message = Map.merge(message, native_media(kind))

    message =
      if kind == :text,
        do: Map.put(message, "text", content),
        else: Map.put(message, "caption", content)

    assert {:ok, transport} = Adapter.transform_incoming(%{"message" => message})

    incoming =
      transport
      |> with_additional_media(kind)
      |> JidoChatBridge.to_internal(config)
      |> with_uncertain_media(kind)

    incoming = if content == "", do: %{incoming | content: ""}, else: incoming
    assert incoming.content == content
    {config, person, incoming}
  end

  defp native_media(:voice) do
    %{
      "voice" => %{
        "file_id" => "voice",
        "mime_type" => "audio/ogg",
        "file_size" => 8,
        "duration" => 1
      }
    }
  end

  defp native_media(:document) do
    %{
      "document" => %{
        "file_id" => "pdf",
        "file_name" => "report.pdf",
        "mime_type" => "application/pdf",
        "file_size" => 8
      }
    }
  end

  defp native_media(:text), do: %{}

  defp native_media(kind)
       when kind in [:image, :images, :audio_images, :unknown, :missing, :conflict] do
    %{
      "photo" => [
        %{"file_id" => "image", "file_size" => 8, "width" => 10, "height" => 10}
      ]
    }
  end

  defp with_additional_media(transport, kind) do
    case kind do
      :images ->
        extra = %{
          hd(transport.media)
          | url: "second-image",
            metadata: %{file_id: "second-image"}
        }

        %{transport | media: transport.media ++ [extra]}

      :audio_images ->
        audio = %Jido.Chat.Media{
          kind: :audio,
          url: "voice",
          media_type: "audio/ogg",
          size_bytes: 8
        }

        %{transport | media: transport.media ++ [audio]}

      _ ->
        transport
    end
  end

  defp with_uncertain_media(incoming, kind) do
    if kind in [:unknown, :missing, :conflict] do
      [record] = incoming.attachments

      attributes =
        case kind do
          :unknown -> Map.put(record.attributes, "media_kind", "unknown")
          :missing -> Map.delete(record.attributes, "media_kind")
          :conflict -> Map.put(record.attributes, "media_kind", "audio")
        end

      %{incoming | attachments: [%{record | attributes: attributes}]}
    else
      incoming
    end
  end

  defp route_to_agent(config, agent_id) do
    assert {:ok, _} =
             IncomingMessageRouting.upsert_rule(%{channel_config_id: config.id}, %{
               routing_mode: :agent,
               configured_agent_id: agent_id
             })
  end

  defp telegram_reply(answer) do
    {200,
     %{
       ok: true,
       result: %{
         message_id: 88,
         date: 1_700_000_001,
         chat: %{id: 123, type: "private"},
         from: %{id: 999, is_bot: true, first_name: "ZAQ"},
         text: answer
       }
     }}
  end

  defp event(incoming),
    do:
      Event.new(incoming, :engine, opts: [action: :route_incoming_message, agent_hop_type: :sync])
end
