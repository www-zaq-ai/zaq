defmodule Zaq.Channels.JidoChatBridge.StateRoutingTest do
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias Zaq.Accounts.People
  alias Zaq.Channels.JidoChatBridge.State
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Engine.Conversations.{Message, Transcript, TranscriptMessage}
  alias Zaq.Engine.Messages.Incoming
  alias Zaq.Event
  alias Zaq.Repo

  @processed [:zaq, :chat_bridge, :message, :processed]
  @failed [:zaq, :chat_bridge, :message, :failed]

  setup do
    :ok = Phoenix.PubSub.subscribe(Zaq.PubSub, "node_router:events")
    %{author_id: Ecto.UUID.generate()}
  end

  test "the real routing path processes an unaddressed room silently and a DM as workflow-only",
       %{author_id: author_id} do
    owner = Sandbox.start_owner!(Repo, shared: false)
    on_exit(fn -> Sandbox.stop_owner(owner) end)
    {connector, _person} = create_sender!(author_id)
    bridge = start_bridge!(connector, owner)
    telemetry_ref = observe_bridge(bridge)

    room_post_id = Ecto.UUID.generate()
    assert :ok = deliver_post(bridge, connector, author_id, room_post_id, "O")
    assert_processed(telemetry_ref)
    refute_received {:node_router_event, %Event{request: %Incoming{message_id: ^room_post_id}}}
    assert Repo.get_by!(Message, external_message_id: room_post_id).role == "external"

    dm_post_id = Ecto.UUID.generate()
    assert :ok = deliver_post(bridge, connector, author_id, dm_post_id, "D")
    assert_workflow_only(dm_post_id, connector.id)
    assert_processed(telemetry_ref)
  end

  test "the bridge sees a committed sender and commits history visible on a different PostgreSQL connection",
       %{author_id: author_id} do
    bridge_owner =
      start_supervised!(
        {Agent,
         fn ->
           :ok = Sandbox.checkout(Repo, sandbox: false)
           backend_pid()
         end}
      )

    {connector, person} =
      Sandbox.unboxed_run(Repo, fn ->
        refute backend_pid() == Agent.get(bridge_owner, & &1)
        create_sender!(author_id)
      end)

    post_id = Ecto.UUID.generate()
    on_exit(fn -> delete_committed_history!(connector, person, post_id) end)

    bridge = start_bridge!(connector, bridge_owner)
    telemetry_ref = observe_bridge(bridge)
    assert :ok = deliver_post(bridge, connector, author_id, post_id, "D")
    assert_workflow_only(post_id, connector.id)
    assert_processed(telemetry_ref)

    Sandbox.unboxed_run(Repo, fn ->
      refute backend_pid() == Agent.get(bridge_owner, & &1)

      assert %Message{role: "external", content: "Routing test post", author_id: ^author_id} =
               Repo.get_by!(Message, external_message_id: post_id)
    end)
  end

  defp start_bridge!(connector, owner) do
    bridge =
      start_supervised!(
        {State, bridge_id: "mattermost_#{connector.id}", config: connector, provider: :mattermost}
      )

    :ok = Sandbox.allow(Repo, owner, bridge)
    bridge
  end

  defp create_sender!(author_id) do
    {:ok, fixtures} =
      Repo.transact(fn ->
        connector =
          Repo.insert!(%ChannelConfig{
            name: "Routing test #{author_id}",
            provider: "mattermost",
            kind: "retrieval",
            url: "https://mattermost.example.invalid",
            token: "",
            settings: %{
              "jido_chat" => %{"bot_name" => "zaq", "bot_user_id" => "routing-test-bot"}
            }
          })

        {:ok, person} = People.create_person(%{full_name: "Routing Test Sender"})

        {:ok, _channel} =
          People.add_channel(%{
            person_id: person.id,
            platform: "mattermost",
            channel_identifier: author_id,
            channel_config_id: connector.id
          })

        {:ok, {connector, person}}
      end)

    fixtures
  end

  defp deliver_post(bridge, connector, author_id, post_id, channel_type) do
    payload = %{
      "channel_type" => channel_type,
      "post" => %{
        "id" => post_id,
        "channel_id" => "room-#{post_id}",
        "user_id" => author_id,
        "message" => "Routing test post"
      }
    }

    State.process_listener_payload(bridge, connector, payload, transport: :websocket)
  end

  defp assert_workflow_only(post_id, connector_id) do
    assert_received {:node_router_event,
                     %Event{
                       next_hop: nil,
                       request: %Incoming{message_id: ^post_id},
                       assigns: %{
                         "incoming_message_routing" => %{
                           "mode" => "none",
                           "source" => "no_matching_rule",
                           "person_resolved" => true,
                           "channel_config_id" => ^connector_id
                         }
                       }
                     }}
  end

  defp assert_processed(telemetry_ref) do
    assert_received {@processed, ^telemetry_ref, %{count: 1}, %{provider: :mattermost}}
    refute_received {@failed, ^telemetry_ref, _, %{provider: :mattermost}}
  end

  defp observe_bridge(bridge) do
    observer = self()
    ref = make_ref()

    :ok =
      :telemetry.attach_many(
        ref,
        [@processed, @failed],
        fn event, measurements, metadata, _ ->
          if self() == bridge, do: send(observer, {event, ref, measurements, metadata})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(ref) end)
    ref
  end

  defp backend_pid do
    %{rows: [[pid]]} = Repo.query!("SELECT pg_backend_pid()")
    pid
  end

  defp delete_committed_history!(connector, person, post_id) do
    Sandbox.unboxed_run(Repo, fn ->
      {:ok, :ok} =
        Repo.transact(fn ->
          transcripts =
            from(transcript in Transcript, where: transcript.channel_config_id == ^connector.id)

          transcript_ids = from(transcript in transcripts, select: transcript.id)

          Repo.delete_all(
            from(link in TranscriptMessage, where: link.transcript_id in subquery(transcript_ids))
          )

          Repo.delete_all(transcripts)

          Repo.delete_all(
            from(message in Message, where: message.external_message_id == ^post_id)
          )

          {:ok, _person} = People.delete_person(person)
          Repo.delete!(connector)
          {:ok, :ok}
        end)
    end)
  end
end
