defmodule Zaq.Channels.WhatsAppHistoryIntegrationTest do
  use Zaq.DataCase, async: false
  use ExUnitProperties

  alias Jido.Chat.UserInfo
  alias Jido.Chat.WhatsApp.Adapter
  alias Zaq.Accounts.People
  alias Zaq.Channels.JidoChatBridge
  alias Zaq.CommunicationFixtures
  alias Zaq.Engine.ChannelHistoryAdmin
  alias Zaq.Engine.Conversations.Message
  alias Zaq.Engine.HistoryIngress
  alias Zaq.People.IdentityResolver

  defmodule ProfileAdapter do
    def get_user(id, _opts) do
      send(self(), {:profile_lookup, id})
      {:ok, UserInfo.new(%{id: id, metadata: %{phone: nil}})}
    end
  end

  setup do
    channels = Application.fetch_env!(:zaq, :channels)
    Application.put_env(:zaq, :channels, put_in(channels.whatsapp.adapter, ProfileAdapter))
    on_exit(fn -> Application.put_env(:zaq, :channels, channels) end)
    %{config: CommunicationFixtures.connector_fixture("whatsapp")}
  end

  test "a profile without a name does not erase the sender name from an incoming message", %{
    config: config
  } do
    sender = "12345@lid"
    incoming = JidoChatBridge.to_internal(message(sender, sender), config)
    assert incoming.author_name == "Sam Lee"
    assert {:ok, person} = IdentityResolver.resolve(incoming, [])
    assert_received {:profile_lookup, ^sender}
    assert person.full_name == "Sam Lee"
    assert is_nil(person.phone)
    assert {:ok, matched} = People.match_by_channel("whatsapp", sender, config.id)
    assert matched.id == person.id
  end

  test "direct and group messages reach the existing transcripts with room-scoped IDs", %{
    config: config
  } do
    for {room, sender, strategy} <- [
          {"12345@lid", "12345@lid", "direct"},
          {"15550001@s.whatsapp.net", "15550001@s.whatsapp.net", "direct"},
          {"12345@g.us", "12345@lid", "shared"}
        ] do
      incoming = JidoChatBridge.to_internal(message(room, sender), config)
      assert incoming.routing_context.source_scope == room

      if strategy == "shared" do
        assert %{member_id: ^sender, identity_platform: "whatsapp"} =
                 incoming.routing_context.sender_membership
      end

      assert {:ok, captured} = HistoryIngress.capture(incoming)
      assert {:ok, rows} = ChannelHistoryAdmin.dispatch(%{op: :list})
      assert transcript = Enum.find(rows, &(&1.id == captured.transcript_id))
      assert transcript.provider == "whatsapp"
      assert transcript.strategy == strategy
      assert transcript.channel_config_id == config.id
      assert transcript.channel_id == room
      stored = Repo.get!(Message, captured.message_id)
      assert stored.author_name == "Sam Lee"
      assert DateTime.compare(stored.provider_sent_at, DateTime.from_unix!(1_700_000_000)) == :eq
    end
  end

  property "contradictory WhatsApp room facts cannot create history", %{config: config} do
    check all(
            room <- member_of(["123@lid", "123@s.whatsapp.net", "123@g.us"]),
            other <- member_of(["456@lid", "456@g.us", nil]),
            max_runs: 10
          ) do
      chat = message(room, "123@lid")
      mismatch = put_in(chat.raw.channel_jid, other)
      wrong_kind = put_in(chat.channel_meta.is_dm, !chat.channel_meta.is_dm)

      for invalid <- [mismatch, wrong_kind] do
        incoming = JidoChatBridge.to_internal(invalid, config)
        assert {:error, :unsupported_history_kind} = HistoryIngress.capture(incoming)
      end
    end
  end

  defp message(room, sender) do
    assert {:ok, incoming} =
             Adapter.transform_incoming(%{
               id: "message-1",
               channel_jid: room,
               from_jid: sender,
               pushname: "Sam Lee",
               type: :text,
               text: "Hello",
               timestamp: 1_700_000_000
             })

    incoming
  end
end
