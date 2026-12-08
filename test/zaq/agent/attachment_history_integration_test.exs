defmodule Zaq.Agent.AttachmentHistoryIntegrationTest do
  use Zaq.DataCase, async: false

  alias Jido.Chat.{Author, ChannelMeta, Media}
  alias Jido.Chat.Incoming, as: ChatIncoming
  alias Zaq.Accounts.People
  alias Zaq.Agent.{Executor, ServerManager}
  alias Zaq.Agent.Tools.Workflow.RunAgent
  alias Zaq.Channels.{CommunicationBridge, EventNames, JidoChatBridge}

  alias Zaq.Engine.{
    ChannelConfig,
    Conversations,
    EventRegistry,
    HistoryIngress,
    IncomingMessageRouting,
    Workflows
  }

  alias Zaq.Engine.Conversations.Message
  alias Zaq.Engine.Messages.Incoming
  alias Zaq.Event
  alias Zaq.Permissions
  alias Zaq.Permissions.ChannelHistoryResource
  alias Zaq.TestSupport.{HistoryMediaAdapter, IntegrationAgent, MultiAgentOpenAIStub, OpenAIStub}

  @media_bytes Base.decode64!(
                 "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a5WQAAAAASUVORK5CYII="
               )

  defp media_stub(answer, assert_initial_request) do
    owner = self()

    handler = fn conn, body ->
      cond do
        conn.request_path == "/v1/media/native-file" ->
          send(owner, :downloaded_history_media)
          {200, @media_bytes}

        MultiAgentOpenAIStub.tool_result?(body) ->
          assert body =~ Base.encode64(@media_bytes)
          send(owner, :model_consumed_history_media)

          {200, MultiAgentOpenAIStub.text_sse(answer, "gpt-4.1-mini")}

        true ->
          refute body =~ "materialization_source"
          refute body =~ Base.encode64(@media_bytes)
          assert_initial_request.(body)
          [_, handle] = Regex.run(~r/(mat_[A-Za-z0-9_-]+)/, body)
          send(owner, {:model_history_alias, handle})

          {200,
           MultiAgentOpenAIStub.tool_call_sse(
             "download_document",
             %{materialization_handle: handle},
             model: "gpt-4.1-mini"
           )}
      end
    end

    {server, endpoint} = OpenAIStub.server(handler, owner)
    start_supervised!(server)
    endpoint
  end

  defp channel_message(endpoint) do
    Code.ensure_loaded!(HistoryMediaAdapter)
    channels = Application.fetch_env!(:zaq, :channels)

    Application.put_env(
      :zaq,
      :channels,
      Map.put(channels, :mattermost, %{bridge: JidoChatBridge, adapter: HistoryMediaAdapter})
    )

    on_exit(fn -> Application.put_env(:zaq, :channels, channels) end)

    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        name: "History media",
        provider: "mattermost",
        kind: "retrieval",
        enabled: true,
        url: endpoint,
        token: "test-token"
      })
      |> Repo.insert!()

    {:ok, person} = People.create_person(%{full_name: "Media author"})

    {:ok, _} =
      People.add_channel(%{
        person_id: person.id,
        platform: "mattermost",
        channel_identifier: "media-author",
        channel_config_id: config.id
      })

    source = %ChatIncoming{
      text: nil,
      external_room_id: "history-media-room",
      external_message_id: "media-message",
      author: %Author{user_id: "media-author", user_name: "Media author"},
      raw: %{
        "channel_type" => "O",
        "post" => %{"channel_id" => "history-media-room", "user_id" => "media-author"}
      },
      channel_meta: %ChannelMeta{
        adapter_name: :mattermost,
        external_room_id: "history-media-room",
        is_dm: false,
        chat_type: :public
      },
      media: [
        %Media{
          kind: :image,
          filename: "photo.png",
          media_type: "image/png",
          size_bytes: byte_size(@media_bytes),
          url: "https://wrong-provider-url.invalid/photo.png",
          metadata: %{file_id: "native-file"}
        }
      ]
    }

    incoming = JidoChatBridge.to_internal(source, %{provider: :mattermost, id: config.id})
    {incoming, person, config}
  end

  test "media-only capture remains downloadable by a later agent after runtime restart" do
    endpoint =
      media_stub("The historical image was analysed.", fn body ->
        refute body =~ "channel_config_id"
      end)

    {incoming, person, config} = channel_message(endpoint)

    assert {:ok, capture} = HistoryIngress.capture(incoming)
    original = Repo.get!(Message, capture.message_id)
    assert original.content == ""
    assert [stored] = original.attachments
    refute Map.has_key?(stored, "materialization_handle")
    refute inspect(stored) =~ "wrong-provider-url"
    refute_received :downloaded_history_media

    {:ok, _} =
      Permissions.grant(
        ChannelHistoryResource.for("mattermost", config.id, incoming.channel_id),
        %{person_id: person.id, access_rights: ["read"]}
      )

    agent =
      IntegrationAgent.create!(
        endpoint,
        "delayed-media-#{Ecto.UUID.generate()}",
        "Analyse historical media using its download handle.",
        ["data_source.download_document"]
      )

    on_exit(fn -> ServerManager.stop_server(agent) end)

    for attempt <- 1..2 do
      question =
        Incoming.new(%{
          content: "Analyse the previously uploaded image",
          channel_id: incoming.channel_id,
          author_id: "media-author",
          author_name: person.full_name,
          person: person,
          provider: :mattermost,
          message_id: "analysis-#{attempt}",
          routing_context: %{channel_config_id: config.id, conversation_type: :room}
        })
        |> CommunicationBridge.put_conversation_identity()

      assert {:ok, _} = HistoryIngress.capture(question)
      assert {:ok, binding} = Conversations.admit_incoming(question)

      event =
        Event.new(question, :agent,
          actor: %{id: "media-author", person: %{id: person.id}, provider: :mattermost}
        )

      outgoing =
        Executor.run(question,
          agent_id: to_string(agent.id),
          conversation_binding: binding,
          conversation_id: binding.conversation_id,
          event: event
        )

      assert outgoing.metadata.error == false
      assert outgoing.body =~ "historical image was analysed"
      assert_receive {:model_history_alias, alias}, 5_000
      assert String.starts_with?(alias, "mat_")
      assert_receive :downloaded_history_media, 5_000
      assert_receive :model_consumed_history_media, 5_000
      assert Repo.get!(Message, capture.message_id).attachments == original.attachments
      :ok = ServerManager.stop_server(agent)
    end
  end

  test "an incoming channel attachment triggers a workflow that delivers the media to its agent" do
    start_supervised!(EventRegistry)
    router = Application.fetch_env!(:zaq, :node_router)
    Application.put_env(:zaq, :node_router, Zaq.NodeRouter)
    on_exit(fn -> Application.put_env(:zaq, :node_router, router) end)

    answer = "The workflow image was analysed."

    endpoint =
      media_stub(answer, fn body ->
        assert MultiAgentOpenAIStub.latest_user_message(body) =~ "photo.png"
      end)

    {incoming, person, config} = channel_message(endpoint)
    assert [attachment] = incoming.attachments
    assert attachment.content == nil
    assert attachment.provenance_ref == nil

    assert {:ok, _} =
             IncomingMessageRouting.upsert_rule(%{channel_config_id: config.id}, %{
               routing_mode: :none
             })

    agent =
      IntegrationAgent.create!(
        endpoint,
        "workflow-media-#{Ecto.UUID.generate()}",
        "Analyse the attached image using its download handle.",
        ["data_source.download_document"]
      )

    on_exit(fn -> ServerManager.stop_server(agent) end)

    {:ok, workflow} =
      Workflows.create_workflow(%{
        name: "Analyse channel attachment",
        status: "active",
        nodes: [
          %{
            name: "analyse",
            type: "action",
            module: inspect(RunAgent),
            index: 0,
            params: %{"agent_id" => agent.id, "input" => "Analyse the attached image"}
          }
        ],
        edges: [
          %{"from" => "start", "to" => "analyse", "mapping" => %{"attachments" => "attachments"}}
        ]
      })

    event_name =
      EventNames.message_received(incoming, :workflow_only, channel_config_id: config.id)

    {:ok, trigger} =
      Workflows.create_trigger(%{event_name: event_name, enabled: true})

    assert {:ok, _} = Workflows.assign_workflow_to_trigger(trigger, workflow)
    Phoenix.PubSub.subscribe(Zaq.PubSub, "workflow:#{workflow.id}")

    assert :ok =
             CommunicationBridge.route_incoming_message(
               incoming,
               [],
               %{id: "media-author", provider: :mattermost, person: %{id: person.id}},
               channel_config_id: config.id
             )

    assert_receive {:run_finished, %{id: run_id, status: status}}, 10_000
    assert status == "completed", inspect(Enum.map(Workflows.list_step_runs(run_id), & &1.errors))

    assert_received first
                    when first == :downloaded_history_media or
                           elem(first, 0) == :model_history_alias

    assert {:model_history_alias, "mat_" <> _} = first
    assert_received :downloaded_history_media
    assert_received :model_consumed_history_media
    assert_received {:openai_request, "POST", "/v1/responses", _, initial_request}
    refute String.contains?(initial_request, attachment.materialization_handle)

    assert %{status: "completed", input: input, results: %{"output" => ^answer}} =
             Workflows.get_step_run_by_name(run_id, "analyse")

    assert [%{"id" => "native-file", "materialization_handle" => handle}] = input["attachments"]
    assert handle == attachment.materialization_handle

    assert %{actor: %{"person" => %{"id" => person_id}}, assigns: assigns} =
             Workflows.get_run!(run_id).source_event

    assert person_id == person.id
    assert assigns["skip_permissions"] == false
    refute_received :downloaded_history_media
  end
end
