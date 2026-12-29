defmodule Zaq.Engine.HistoryIngressTest do
  use Zaq.DataCase, async: false
  use Oban.Testing, repo: Zaq.Repo
  use ExUnitProperties

  alias Jido.Chat.Telegram.Adapter, as: TelegramAdapter
  alias Zaq.Accounts.People
  alias Zaq.AccountsFixtures
  alias Zaq.Agent.ConfiguredAgent
  alias Zaq.Channels.{CommunicationBridge, JidoChatBridge}
  alias Zaq.Channels.EmailBridge
  alias Zaq.Channels.EmailBridge.ImapAdapter.Parser
  alias Zaq.Contracts.Record
  alias Zaq.Engine.Api
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Engine.ChannelHistoryAdmin
  alias Zaq.Engine.{Conversations, HistoryDeliveryWorker, HistoryIngress, IncomingMessageRouter}
  alias Zaq.Engine.Conversations.{Message, Transcript, TranscriptMessage}
  alias Zaq.Engine.History.{CommunicationPolicy, Facts}
  alias Zaq.Engine.Messages.Incoming
  alias Zaq.Engine.Messages.Outgoing
  alias Zaq.Engine.RoutingRuleSettings
  alias Zaq.Event
  alias Zaq.Permissions
  alias Zaq.Permissions.ChannelHistoryResource
  alias Zaq.SystemConfigFixtures

  defmodule NoopRouter do
    def fire(event), do: event
  end

  defmodule RoutingEditDuringAgentLookup do
    def get_conversation_enabled_agent(id) do
      Process.delete(__MODULE__).()
      Zaq.Agent.get_conversation_enabled_agent(id)
    end
  end

  defmodule EmailIngressRouter do
    alias Zaq.Engine.Api

    def dispatch(%{opts: opts} = event) do
      send(self(), {:email_ingress_action, opts[:action]})

      case opts[:action] do
        :route_incoming_message -> %{event | response: :ok}
        action -> Api.handle_event(event, action, nil)
      end
    end
  end

  defp capture_delivered(delivery) do
    with {:ok, id} <-
           HistoryIngress.record_confirmation(Map.put(delivery, :confirmation, :confirmed)),
         {:ok, :ok} <- HistoryIngress.associate_confirmation(id) do
      message = Repo.get!(Message, id)

      targets =
        Map.new(message.metadata["history_association"]["transcript_ids"], fn target_id ->
          target = Repo.get!(Transcript, target_id)
          {target.owner_person_id, target.id}
        end)

      {:ok, %{message_id: id, transcript_ids: targets}}
    end
  end

  test "admission reuses source validation and confirmation reuses its locked response" do
    config = connector("mattermost")
    person = author("Query author", "mattermost", "query-author", config.id)

    incoming =
      Incoming.new(%{
        content: "question",
        channel_id: "query-room",
        author_id: "query-author",
        message_id: "query-input",
        provider: :mattermost,
        person: person,
        routing_context: %{channel_config_id: config.id, conversation_type: :room}
      })

    assert {:ok, captured} = HistoryIngress.capture(incoming)

    {{:ok, binding}, queries} =
      Zaq.QueryRecorder.capture(fn -> Conversations.admit_incoming(incoming) end)

    assert binding.user_message_id == captured.message_id
    assert Enum.count(queries, &(&1.source == "channel_configs")) == 1

    assert {:ok, %{assistant_message_id: assistant_id}} =
             Conversations.finalize_incoming(
               binding.user_message_id,
               binding.finalization_token,
               %{
                 answer: "answer",
                 error: false
               },
               actor: %{person: %{id: person.id}}
             )

    delivery = %{
      confirmation: :confirmed,
      provider: "mattermost",
      kind: :channel,
      channel_config_id: config.id,
      channel_id: "query-room",
      message_id: "query-response",
      content: "answer",
      user_message_id: binding.user_message_id,
      assistant_message_id: assistant_id
    }

    {{:ok, ^assistant_id}, queries} =
      Zaq.QueryRecorder.capture(fn -> HistoryIngress.record_confirmation(delivery) end)

    message_reads =
      Enum.filter(queries, &(&1.source == "messages" and String.starts_with?(&1.query, "SELECT")))

    assert length(message_reads) == 2
    assert {:ok, ^assistant_id} = HistoryIngress.record_confirmation(delivery)
    assert {:ok, :ok} = HistoryIngress.associate_confirmation(assistant_id)
    assert Repo.get!(Message, assistant_id).external_message_id == "query-response"
  end

  test "unscoped admission retains its existing post-insert side-effect boundary" do
    incoming =
      Incoming.new(%{
        content: "question",
        channel_id: "bo",
        provider: :web,
        author_id: "unscoped",
        message_id: "unscoped-input"
      })

    {{:ok, _binding}, queries} =
      Zaq.QueryRecorder.capture(fn -> Conversations.admit_incoming(incoming) end)

    assert [insert] =
             Enum.filter(
               queries,
               &(&1.source == "messages" and String.starts_with?(&1.query, "INSERT"))
             )

    refute insert.in_transaction
  end

  test "email recipient copies follow header threads across senders and separate identical subjects" do
    config = connector("email:imap")
    {:ok, sender} = People.create_person(%{full_name: "Sender", email: "sender@example.com"})
    {:ok, cc} = People.create_person(%{full_name: "CC Person", email: "cc@example.com"})

    make = fn from, id, refs ->
      incoming =
        Parser.to_incoming(
          %{
            from: %{address: from, name: "Header name"},
            to: "sender@example.com",
            cc: "cc@example.com",
            message_id: id,
            references: refs,
            subject: "Same subject",
            body_text: "Message #{id}"
          },
          config,
          mailbox: "INBOX"
        )

      %{
        incoming
        | routing_context: %{incoming.routing_context | conversation_type: :recipient_addressed}
      }
    end

    assert {:ok, root} =
             HistoryIngress.capture(make.("sender@example.com", "<root@example.com>", nil))

    assert Map.keys(root.transcript_ids) |> Enum.sort() == Enum.sort([sender.id, cc.id])

    assert {:ok, reply} =
             HistoryIngress.capture(
               make.("cc@example.com", "<reply@example.com>", "<root@example.com>")
             )

    assert reply.transcript_ids == root.transcript_ids

    assert {:ok, other} =
             HistoryIngress.capture(make.("sender@example.com", "<other@example.com>", nil))

    refute other.transcript_ids[sender.id] == root.transcript_ids[sender.id]

    assert Repo.aggregate(
             from(p in TranscriptMessage, where: p.message_id == ^root.message_id),
             :count
           ) == 2

    assert {:ok, rows} = ChannelHistoryAdmin.dispatch(%{op: :list})
    row = Enum.find(rows, &(&1.id == root.transcript_ids[sender.id]))
    assert row.channel_name == "Sender: Same subject"
    assert row.participant_count == 2
    assert Enum.any?(row.participants, &(&1.person_id == cc.id))
  end

  test "parser through outgoing and real SMTP replies to visible targets and confirms their thread copies" do
    config = connector("email:imap")
    smtp = Repo.get_by!(ChannelConfig, name: "History SMTP")

    smtp
    |> ChannelConfig.changeset(%{settings: %{"from_email" => "bot@example.com"}})
    |> Repo.update!()

    config =
      config
      |> ChannelConfig.changeset(%{
        settings: %{
          "imap" => %{
            "selected_mailboxes" => ["INBOX"],
            "smtp_config_id" => smtp.id,
            "username" => "login@example.com"
          }
        }
      })
      |> Repo.update!()

    raw = %{
      from: %{address: "sender@example.com", name: "Sender"},
      to: "bot@example.com, other@example.com",
      cc: "copied@example.com, other@example.com",
      reply_to: "reply@example.com",
      raw_header:
        "Delivered-To: bot-alias@example.com\r\nTo: bot-alias@example.com, login@example.com, bot@example.com, other@example.com\r\nCc: copied@example.com, other@example.com\r\nReply-To: reply@example.com",
      message_id: "<smtp-root@example.com>",
      subject: "Report",
      body_text: "Please reply to everyone"
    }

    incoming =
      EmailBridge.to_internal(raw, %{config: config, mailbox: "INBOX"})

    # Other configured SMTP senders are not evidence about this inbox's audience.
    %ChannelConfig{}
    |> ChannelConfig.changeset(%{
      name: "Unselected sender",
      provider: "email:smtp",
      kind: "retrieval",
      url: "https://example.invalid",
      token: "fixture-token",
      settings: %{"from_email" => "other@example.com"}
    })
    |> Repo.insert!()

    assert EmailBridge.to_internal(raw, %{config: config, mailbox: "INBOX"}) == incoming

    incoming = %{
      incoming
      | routing_context: %{incoming.routing_context | conversation_type: :recipient_addressed}
    }

    assert {:ok, root} = HistoryIngress.capture(incoming)

    for address <- ["bot@example.com", "bot-alias@example.com", "login@example.com"] do
      refute Repo.exists?(from p in Zaq.Accounts.Person, where: p.email == ^address)

      refute Repo.exists?(
               from c in Zaq.Accounts.PersonChannel, where: c.channel_identifier == ^address
             )

      refute address in incoming.routing_context.audience.recipients

      refute Enum.any?(
               incoming.routing_context.audience.participants,
               &(&1.identifier == address)
             )
    end

    assert map_size(root.transcript_ids) == 3
    incoming = CommunicationBridge.put_conversation_identity(incoming)
    assert {:ok, binding} = Conversations.admit_incoming(incoming)
    assert binding.user_message_id == root.message_id

    assert {:ok, %{assistant_message_id: assistant_id}} =
             Conversations.finalize_incoming(
               binding.user_message_id,
               binding.finalization_token,
               %{answer: "Here is the report", error: false}
             )

    outgoing =
      Outgoing.from_pipeline_result(incoming, %{answer: "Here is the report"})

    assert {:ok, receipt} = EmailBridge.send_reply(outgoing, %{})
    assert_receive {:email, email}
    assert email.to == [{"", "reply@example.com"}, {"", "other@example.com"}]
    assert email.cc == [{"", "copied@example.com"}]
    assert email.bcc == []
    assert email.from == {"ZAQ", "bot-alias@example.com"}
    assert email.headers["Auto-Submitted"] == "auto-replied"
    assert email.headers["In-Reply-To"] == "<smtp-root@example.com>"

    assert receipt.audience.recipients == [
             "reply@example.com",
             "other@example.com",
             "copied@example.com"
           ]

    assert receipt.conversation_id == incoming.routing_context.conversation_id

    # Historical bad discovery must not turn the assistant's transport sender
    # into a recipient of the confirmed response.
    {:ok, old_bot} =
      People.find_or_create_from_channel("email", %{
        channel_id: "bot-alias@example.com",
        channel_config_id: config.id
      })

    assert {:ok, replayed} = HistoryIngress.capture(incoming)
    refute Map.has_key?(replayed.transcript_ids, old_bot.id)

    assert {:ok, delivered} =
             capture_delivered(%{
               provider: "email:imap",
               channel_config_id: config.id,
               kind: :replicated,
               channel_id: "reply@example.com",
               conversation_id: receipt.conversation_id,
               message_id: receipt.message_id,
               assistant_message_id: assistant_id,
               content: outgoing.body,
               audience: receipt.audience,
               source_scope: receipt.source_scope
             })

    {:ok, copied} = People.match_by_channel("email", "copied@example.com", config.id)
    refute Map.has_key?(delivered.transcript_ids, old_bot.id)
    refute Repo.exists?(from t in Transcript, where: t.owner_person_id == ^old_bot.id)

    refute Repo.exists?(
             from g in Zaq.Permissions.ResourcePermission, where: g.person_id == ^old_bot.id
           )

    assert delivered.message_id == assistant_id

    reference = %{
      provider: "email:imap",
      channel_config_id: config.id,
      source_scope: receipt.source_scope,
      message_id: receipt.message_id
    }

    assert {:ok, true} = HistoryIngress.confirmed_delivery?(reference)

    assert {:ok, false} =
             HistoryIngress.confirmed_delivery?(%{reference | message_id: "unknown@example.com"})

    assert {:ok, false} =
             HistoryIngress.confirmed_delivery?(
               Map.merge(reference, %{
                 source_scope: "another-mailbox",
                 assistant_message_id: assistant_id
               })
             )

    other = connector("email:imap")

    assert {:ok, false} =
             HistoryIngress.confirmed_delivery?(%{reference | channel_config_id: other.id})

    assert {:error, :invalid_delivery_scope} =
             HistoryIngress.confirmed_delivery?(%{reference | provider: "telegram"})

    assert {:error, :invalid_delivery_scope} = HistoryIngress.confirmed_delivery?(%{})

    assert {:ok, false} =
             HistoryIngress.confirmed_delivery?(%{
               reference
               | source_scope: "INBOX",
                 message_id: "smtp-root@example.com"
             })

    previous_router = Application.fetch_env(:zaq, :email_bridge_node_router_module)
    Application.put_env(:zaq, :email_bridge_node_router_module, EmailIngressRouter)

    on_exit(fn ->
      for {key, previous} <- [
            email_bridge_node_router_module: previous_router
          ] do
        case previous do
          {:ok, value} -> Application.put_env(:zaq, key, value)
          :error -> Application.delete_env(:zaq, key)
        end
      end
    end)

    echoed = %{
      from: %{address: "bot@example.com"},
      message_id: receipt.message_id,
      body_text: outgoing.body,
      raw_header:
        "Delivered-To: bot-alias@example.com\r\nTo: other@example.com\r\nAuto-Submitted: auto-replied"
    }

    count = Repo.aggregate(Message, :count)
    assert :ok = EmailBridge.handle_from_listener(config, echoed, mailbox: "INBOX")
    assert_received {:email_ingress_action, :confirmed_history_delivery}
    refute_received {:email_ingress_action, :route_incoming_message}
    assert Repo.aggregate(Message, :count) == count
    refute_received {:email, _}

    assert :ok =
             EmailBridge.handle_from_listener(
               config,
               %{echoed | raw_header: "To: other@example.com"},
               mailbox: "INBOX"
             )

    assert Repo.aggregate(Message, :count) == count
    refute_received {:email_ingress_action, :route_incoming_message}

    # The automatic-reply header stops generation even before a confirmation is available.
    assert :ok =
             EmailBridge.handle_from_listener(
               config,
               %{echoed | message_id: "early-auto@example.com"},
               mailbox: "INBOX"
             )

    assert_received {:email_ingress_action, :receive_incoming_message}
    refute_received {:email_ingress_action, :route_incoming_message}
    refute_received {:email, _}

    human = %{
      echoed
      | from: %{address: "login@example.com"},
        message_id: "zaq-human@example.com",
        raw_header: "To: other@example.com"
    }

    assert :ok = EmailBridge.handle_from_listener(config, human, mailbox: "INBOX")
    assert_received {:email_ingress_action, :route_incoming_message}
    {:ok, reply} = People.match_by_channel("email", "reply@example.com", config.id)
    {:ok, sender} = People.match_by_channel("email", "sender@example.com", config.id)
    assert delivered.transcript_ids[copied.id] == root.transcript_ids[copied.id]
    assert delivered.transcript_ids[reply.id]
    refute delivered.transcript_ids[sender.id]

    refute Repo.exists?(
             from p in TranscriptMessage,
               where:
                 p.transcript_id == ^delivered.transcript_ids[reply.id] and
                   p.message_id == ^root.message_id
           )
  end

  test "reply From preserves the receiving alias while the main account remains the SMTP connector" do
    config = connector("email:imap")
    smtp = Repo.get_by!(ChannelConfig, name: "History SMTP")

    smtp
    |> ChannelConfig.changeset(%{settings: %{"from_email" => "julien@eweev.com"}})
    |> Repo.update!()

    config =
      config
      |> ChannelConfig.changeset(%{
        settings: %{
          "imap" => %{
            "smtp_config_id" => smtp.id,
            "selected_mailboxes" => ["INBOX"],
            "username" => "julien@eweev.com"
          }
        }
      })
      |> Repo.update!()

    incoming =
      Parser.to_incoming(
        %{
          from: %{address: "julien@fayad.fr"},
          message_id: "<alias-regression@example.com>",
          raw_header:
            "Delivered-To: zaq-local@eweev.com\r\nTo: zaq-local@eweev.com\r\nCc: j.tarabay@zaq.ai",
          body_text: "Reply to everyone"
        },
        config,
        mailbox: "INBOX"
      )

    outgoing = Outgoing.from_pipeline_result(incoming, %{answer: "Reply"})

    assert {:ok, receipt} = EmailBridge.send_reply(outgoing, %{})
    assert_receive {:email, email}
    assert email.from == {"ZAQ", "zaq-local@eweev.com"}
    assert email.to == [{"", "julien@fayad.fr"}]
    assert email.cc == [{"", "j.tarabay@zaq.ai"}]
    assert email.bcc == []
    assert email.headers["Auto-Submitted"] == "auto-replied"
    assert receipt.audience.sender == "zaq-local@eweev.com"
    assert receipt.audience.recipients == ["julien@fayad.fr", "j.tarabay@zaq.ai"]
    assert Repo.get!(ChannelConfig, config.id).settings["imap"]["smtp_config_id"] == smtp.id
    assert Repo.get!(ChannelConfig, smtp.id).settings["from_email"] == "julien@eweev.com"
  end

  test "reply filtering leaves no destination rather than falling back to the original sender" do
    config = connector("email:imap")
    smtp = Repo.get_by!(ChannelConfig, name: "History SMTP")

    smtp
    |> ChannelConfig.changeset(%{settings: %{"from_email" => "bot@example.com"}})
    |> Repo.update!()

    config =
      config
      |> ChannelConfig.changeset(%{
        settings: %{"imap" => %{"smtp_config_id" => smtp.id, "selected_mailboxes" => ["INBOX"]}}
      })
      |> Repo.update!()

    incoming =
      Parser.to_incoming(
        %{
          from: %{address: "bot@example.com"},
          raw_header:
            "Delivered-To: alias@example.com\r\nTo: alias@example.com\r\nCc: bot@example.com",
          body_text: "Echo"
        },
        config,
        mailbox: "INBOX"
      )

    outgoing = Outgoing.from_pipeline_result(incoming, %{answer: "Must not be sent"})
    assert {:error, :no_reply_recipients} = EmailBridge.send_reply(outgoing, %{})
    refute_received {:email, _}
  end

  test "real Telegram adapter IDs capture private, group and topic history idempotently" do
    config = connector("telegram")
    person = author("Telegram author", "telegram", "456", config.id)

    for {type, room, topic} <- [
          {"private", 123, nil},
          {"group", -123, nil},
          {"supergroup", -100_123, 9}
        ] do
      payload = %{
        "message" => %{
          "message_id" => 42,
          "chat" => %{"id" => room, "type" => type},
          "from" => %{"id" => 456},
          "text" => "Telegram history",
          "message_thread_id" => topic,
          "is_topic_message" => not is_nil(topic)
        }
      }

      assert {:ok, transport} = TelegramAdapter.transform_incoming(payload)
      incoming = JidoChatBridge.to_internal(transport, config)
      assert incoming.channel_id == to_string(room)

      assert {:ok, captured} =
               HistoryIngress.capture_resolved(
                 incoming,
                 person.id,
                 elem(CommunicationPolicy.kind(incoming), 1)
               )

      assert {:ok, ^captured} =
               HistoryIngress.capture_resolved(
                 incoming,
                 person.id,
                 elem(CommunicationPolicy.kind(incoming), 1)
               )

      transcript = Repo.get!(Transcript, captured.transcript_id)
      assert transcript.external_channel_id == to_string(room)
      assert transcript.external_thread_id == if(topic, do: to_string(topic), else: nil)

      stored = Repo.get!(Message, captured.message_id)
      assert stored.external_message_id == "42"

      reply_payload = %{
        "message" => %{
          "message_id" => 43,
          "chat" => payload["message"]["chat"],
          "from" => %{"id" => 456},
          "message_thread_id" => topic,
          "is_topic_message" => not is_nil(topic),
          "voice" => %{"file_id" => "voice-reply", "mime_type" => "audio/ogg", "duration" => 3},
          "reply_to_message" => payload["message"]
        }
      }

      assert {:ok, reply_transport} = TelegramAdapter.transform_incoming(reply_payload)
      reply = JidoChatBridge.to_internal(reply_transport, config)
      assert reply.message_id == "43"
      assert reply.reply_to_message_id == stored.external_message_id

      if type == "private" do
        assert {:ok, rows} = ChannelHistoryAdmin.dispatch(%{op: :list})
        row = Enum.find(rows, &(&1.id == captured.transcript_id))
        assert row.channel_name == "Telegram author"
        assert row.connector == config.name
      end

      incoming =
        CommunicationBridge.put_conversation_identity(%{incoming | person: %{id: person.id}})

      assert {:ok, admitted} = Conversations.admit_incoming(incoming)
      assert admitted.user_message_id == captured.message_id
      assert {:ok, replay} = Conversations.admit_incoming(incoming)
      assert replay.user_message_id == admitted.user_message_id
      refute replay.admitted?
    end

    assert Repo.aggregate(Message, :count) == 3
    assert Repo.aggregate(TranscriptMessage, :count) == 3
  end

  describe "Telegram captionless replies in history" do
    for {scenario, type, room_id, topic_fields, reply_fields, expected_topic} <- [
          {"basic group", "group", -123, %{}, %{}, nil},
          {"ordinary supergroup", "supergroup", -100_123, %{}, %{"message_thread_id" => 40}, nil},
          {"ordinary supergroup with a false topic flag", "supergroup", -100_123, %{},
           %{"message_thread_id" => 40, "is_topic_message" => false}, nil},
          {"General", "supergroup", -100_123, %{}, %{}, nil},
          {"explicit topic", "supergroup", -100_123,
           %{"message_thread_id" => 9, "is_topic_message" => true}, %{}, "9"}
        ] do
      test "#{scenario} preserves placement, attachments and immediate reply targets on replay" do
        config = connector("telegram")
        person = author("Telegram author", "telegram", "456", config.id)
        room_id = unquote(room_id)
        topic = unquote(expected_topic)

        chat = %{
          "id" => room_id,
          "type" => unquote(type),
          "is_forum" => unquote(scenario in ["General", "explicit topic"])
        }

        original =
          Map.merge(unquote(Macro.escape(topic_fields)), %{
            "message_id" => 40,
            "chat" => chat,
            "from" => %{"id" => 789, "is_bot" => true},
            "text" => "Bot response"
          })

        transcript_id = seed_telegram_bot_message(config, person, original)
        transcript = Repo.get!(Transcript, transcript_id)
        assert transcript.external_thread_id == topic

        voice = %{"file_id" => "voice-41", "mime_type" => "audio/ogg", "duration" => 3}

        standalone =
          original
          |> Map.delete("text")
          |> Map.merge(%{"message_id" => 41, "from" => %{"id" => 456}, "voice" => voice})

        reply =
          standalone
          |> Map.merge(unquote(Macro.escape(reply_fields)))
          |> Map.merge(%{"message_id" => 42, "reply_to_message" => original})
          |> put_in(["voice", "file_id"], "voice-42")

        nested =
          reply
          |> Map.merge(%{
            "message_id" => 43,
            "reply_to_message" => Map.delete(reply, "reply_to_message")
          })
          |> put_in(["voice", "file_id"], "voice-43")

        for {message, expected_reply} <- [{standalone, nil}, {reply, "40"}, {nested, "42"}] do
          id = to_string(message["message_id"])

          incoming = telegram_incoming(config, message)
          assert incoming.thread_id == topic
          assert incoming.reply_to_message_id == expected_reply

          for _ <- 1..2 do
            event =
              incoming
              |> CommunicationBridge.put_conversation_identity()
              |> Event.new(:engine,
                opts: [action: :route_incoming_message, node_router: NoopRouter]
              )
              |> IncomingMessageRouter.route()

            refute match?({:error, _}, event.response)
            assert event.next_hop == nil
          end

          stored = Repo.get_by!(Message, external_message_id: id)
          assert stored.external_reply_to_message_id == expected_reply
          assert stored.content == ""
          assert stored.author_id == "456"

          assert [%{"attributes" => %{"materialization_source" => %{"locator" => locator}}}] =
                   stored.attachments

          assert locator["reference"] == "telegram://file/voice-#{id}"
          assert to_string(locator["source_message_id"]) == id
          assert locator["source_author_id"] == "456"

          assert Repo.get_by!(TranscriptMessage, message_id: stored.id).transcript_id ==
                   transcript_id
        end

        assert Repo.aggregate(Transcript, :count) == 1 + length(List.wrap(topic))
        assert Repo.aggregate(Message, :count) == 4
        assert Repo.aggregate(TranscriptMessage, :count) == 4

        {:ok, unrelated} = People.create_person(%{full_name: "Unrelated person"})

        assert {:error, :unauthorized} =
                 Conversations.list_canonical_messages(unrelated, transcript_id,
                   external_message_id: "40"
                 )

        assert {:ok, [%{external_reply_to_message_id: original_id}]} =
                 Conversations.list_canonical_messages(person, transcript_id,
                   external_message_id: "42"
                 )

        assert {:ok, [%{content: "Bot response"}]} =
                 Conversations.list_canonical_messages(person, transcript_id,
                   external_message_id: original_id
                 )
      end
    end
  end

  test "captionless Telegram voice is captured, authorized for the routed agent and deduplicated" do
    config = connector("telegram")
    author("Voice sender", "telegram", "456", config.id)
    agent = insert_routing_agent("Voice destination")
    user = AccountsFixtures.super_admin_fixture(%{must_change_password: false})
    scope = %{channel_config_id: config.id}

    rule = %{
      routing_mode: :agent,
      configured_agent_id: agent.id,
      condition: %{
        mode: :builder,
        params: %{
          "match" => "all",
          "conditions" => [
            %{"key" => "has_text", "value" => false},
            %{"key" => "attachment_media_categories", "op" => "contains", "value" => "audio"}
          ]
        }
      }
    }

    save =
      Event.new(
        %{
          operation: :replace_scope,
          scope: scope,
          revision: RoutingRuleSettings.revision(scope, []),
          rules: [rule, %{routing_mode: :none, condition: :always}]
        },
        :engine,
        actor: %{provider: "bo", user_id: user.id},
        opts: [confidential: true]
      )

    assert {:ok, %{rules: [voice_rule, _fallback]}} = RoutingRuleSettings.write(save)

    incoming =
      telegram_incoming(config, %{
        "message_id" => 721,
        "chat" => %{"id" => 456, "type" => "private"},
        "from" => %{"id" => 456},
        "voice" => %{"file_id" => "voice-721", "mime_type" => "audio/ogg", "duration" => 3}
      })
      |> CommunicationBridge.put_conversation_identity()

    event =
      Event.new(incoming, :engine,
        opts: [action: :route_incoming_message, chat_eligibility: true, confidential: true]
      )

    results =
      [incoming, %{incoming | content: " \t"}]
      |> Task.async_stream(
        &IncomingMessageRouter.route(%{event | request: &1}),
        max_concurrency: 2,
        timeout: 10_000
      )
      |> Enum.map(fn {:ok, result} -> result end)

    assert [routed] = Enum.filter(results, &match?(%{destination: :agent}, &1.next_hop))
    assert [%{response: {:ok, :duplicate_incoming}, next_hop: nil}] = results -- [routed]
    assert routed.assigns["agent_selection"]["agent_id"] == agent.id
    assert routed.assigns["incoming_message_routing"]["rule_id"] == voice_rule.id
    assert %Incoming{content: "", attachments: [%Record{mime_type: "audio/ogg"}]} = routed.request

    binding = routed.assigns["conversation_binding"]
    stored = Repo.get!(Message, binding["user_message_id"])
    assert stored.content == ""
    assert [_] = stored.attachments

    execution_binding = %{
      conversation_id: binding["conversation_id"],
      user_message_id: binding["user_message_id"],
      finalization_token: binding["finalization_token"],
      execution_id: binding["execution_id"]
    }

    admission =
      Event.new(%{binding: execution_binding, content: routed.request.content}, :engine,
        actor: routed.actor,
        opts: [confidential: true]
      )

    assert %{response: {:ok, %{kind: :canonical}}} =
             Api.handle_event(admission, :admit_execution, %{})

    for content <- [nil, "", " \n\t"] do
      assert %{response: {:ok, :duplicate_incoming}, next_hop: nil} =
               IncomingMessageRouter.route(%{event | request: %{incoming | content: content}})
    end

    assert %{response: {:error, :source_conflict}, next_hop: nil} =
             IncomingMessageRouter.route(%{event | request: %{incoming | content: "New caption"}})

    assert %{response: {:error, :source_conflict}, next_hop: nil} =
             IncomingMessageRouter.route(%{
               event
               | request: %{incoming | attachments: [%Record{id: "other", kind: :file}]}
             })

    assert Repo.aggregate(from(m in Message, where: m.external_message_id == "721"), :count) == 1
  end

  test "blank incoming structs with only invalid attachments are rejected before routing" do
    incoming = %Incoming{
      provider: :web,
      channel_id: "room",
      content: " \n",
      attachments: [%Record{id: nil, kind: :file}, %{"id" => "not-a-record"}]
    }

    assert %{response: {:error, :invalid_input}, next_hop: nil} =
             IncomingMessageRouter.route(Event.new(incoming, :engine))

    assert Repo.aggregate(Message, :count) == 0
  end

  test "an IMAP file-only input can be captured and admitted as the same message" do
    config = connector("email:imap")
    {:ok, person} = People.create_person(%{full_name: "Sender", email: "sender@example.com"})
    attachment = %Record{id: "invoice", kind: :file, mime_type: "application/pdf"}

    incoming =
      Parser.to_incoming(
        %{
          from: %{address: person.email},
          to: person.email,
          message_id: "<files@example.com>",
          attachments: [attachment]
        },
        config,
        mailbox: "INBOX"
      )

    assert %{"has_text" => false, "has_attachments" => true} = Incoming.routing_facts(incoming)
    assert {:ok, capture} = HistoryIngress.capture(incoming)
    assert {:ok, binding} = Conversations.admit_incoming(%{incoming | person: person})
    assert binding.user_message_id == capture.message_id
    assert Repo.get!(Message, binding.user_message_id).content == ""

    assert {:error, :source_conflict} =
             Conversations.admit_incoming(%{incoming | person: person, attachments: []})
  end

  defp telegram_incoming(config, message) do
    {:ok, transport} = TelegramAdapter.transform_incoming(%{"message" => message})
    JidoChatBridge.to_internal(transport, config)
  end

  defp seed_telegram_bot_message(config, person, original) do
    incoming = telegram_incoming(config, original)
    {:ok, facts} = Facts.for_capture(incoming, person.id, :channel)

    {:ok, %{transcript_id: transcript_id}} =
      Conversations.capture_canonical_message(
        facts,
        %{
          role: "assistant",
          content: incoming.content,
          external_message_id: incoming.message_id,
          author_id: incoming.author_id
        },
        %{
          provider: "telegram",
          channel_config_id: config.id,
          provenance: "provider_confirmed",
          source_scope: incoming.routing_context.source_scope
        }
      )

    transcript_id
  end

  defp insert_routing_agent(name) do
    credential = SystemConfigFixtures.ai_credential_fixture()

    %ConfiguredAgent{}
    |> ConfiguredAgent.changeset(%{
      name: name,
      job: "Handle routed messages",
      model: "gpt-4.1-mini",
      credential_id: credential.id,
      strategy: "react",
      conversation_enabled: true,
      active: true
    })
    |> Repo.insert!()
  end

  defp connector(provider) do
    if provider == "email:imap" do
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        name: "History SMTP",
        provider: "email:smtp",
        kind: "retrieval",
        url: "https://example.invalid",
        token: "test-token"
      })
      |> Repo.insert!()
    end

    %ChannelConfig{}
    |> ChannelConfig.changeset(%{
      name: "History ingress #{System.unique_integer([:positive])}",
      provider: provider,
      kind: "retrieval",
      url: "https://example.invalid",
      token: "test-token",
      settings:
        if(provider == "email:imap",
          do: %{"imap" => %{"selected_mailboxes" => ["INBOX"]}},
          else: %{}
        )
    })
    |> Repo.insert!()
  end

  defp author(name, provider, identifier, config_id) do
    {:ok, person} = People.create_person(%{"full_name" => name})

    {:ok, _} =
      People.add_channel(%{
        "person_id" => person.id,
        "platform" => provider,
        "channel_identifier" => identifier,
        "channel_config_id" => config_id
      })

    person
  end

  test "passive shared nonmention persists without admitting a turn or granting the author access" do
    config = connector("mattermost")
    person = author("Alex", "mattermost", "alex-1", config.id)

    incoming =
      Incoming.new(%{
        content: "Deploy notes for the team",
        channel_id: "room-1",
        author_id: "alex-1",
        message_id: "post-1",
        provider: :mattermost,
        routing_context: %{channel_config_id: config.id, conversation_type: :room}
      })

    assert {:ok, captured} = HistoryIngress.capture(incoming)
    assert {:ok, ^captured} = HistoryIngress.capture(incoming)
    assert Repo.aggregate(Message, :count) == 1
    assert Repo.aggregate(TranscriptMessage, :count) == 1

    assert {:error, :unauthorized} =
             Conversations.list_canonical_messages(person, captured.transcript_id)

    resource = ChannelHistoryResource.for("mattermost", config.id, "room-1")

    assert {:ok, _} =
             Permissions.grant(resource, %{person_id: person.id, access_rights: ["read"]})

    assert {:ok, [%{content: "Deploy notes for the team"}]} =
             Conversations.list_canonical_messages(person, captured.transcript_id)
  end

  test "unsupported room type does not mint a transcript" do
    config = connector("mattermost")

    incoming =
      Incoming.new(%{
        content: "unproven",
        channel_id: "room-1",
        provider: :mattermost,
        author_id: "alex",
        routing_context: %{channel_config_id: config.id}
      })

    assert {:error, :unsupported_history_kind} = HistoryIngress.capture(incoming)
    assert Repo.aggregate(Message, :count) == 0
  end

  test "unaddressed chat is captured without a reply or routing hop" do
    config = connector("mattermost")
    author("Alex", "mattermost", "alex-1", config.id)

    incoming =
      Incoming.new(%{
        content: "silent note",
        channel_id: "room-1",
        provider: :mattermost,
        author_id: "alex-1",
        message_id: "post-2",
        routing_context: %{channel_config_id: config.id, conversation_type: :room}
      })

    event =
      Event.new(incoming, :engine,
        opts: [action: :route_incoming_message, chat_eligibility: true, confidential: true]
      )

    result = Api.handle_event(event, :route_incoming_message, %{})
    assert %{response: :ok, next_hop: nil, name: name} = result
    assert name == event.name
    assert result.assigns["incoming_message_routing"]["mode"] == "silent"
    assert Repo.aggregate(Message, :count) == 1
  end

  test "a routing edit after capture keeps one history message and one agent handoff" do
    config = connector("mattermost")
    author("Alex", "mattermost", "alex-1", config.id)
    agent = insert_routing_agent("Routing snapshot destination")
    admin = AccountsFixtures.super_admin_fixture(%{must_change_password: false})
    scope = %{channel_config_id: config.id}

    rule = %{
      routing_mode: :agent,
      configured_agent_id: agent.id,
      condition: %{
        mode: :builder,
        params: %{"conditions" => [%{"key" => "has_text", "value" => true}]}
      }
    }

    event =
      Event.new(
        %{
          operation: :replace_scope,
          scope: scope,
          revision: RoutingRuleSettings.revision(scope, []),
          rules: [rule]
        },
        :engine,
        actor: %{provider: "bo", user_id: admin.id},
        opts: [confidential: true]
      )

    assert {:ok, %{rules: [saved], revision: revision}} = RoutingRuleSettings.write(event)

    Process.put(RoutingEditDuringAgentLookup, fn ->
      assert Repo.aggregate(Message, :count) == 1
      request = %{event.request | rules: [], revision: revision}
      assert {:ok, %{count: 0}} = RoutingRuleSettings.write(%{event | request: request})
    end)

    incoming =
      Incoming.new(%{
        content: "Route this message",
        channel_id: "room-1",
        provider: :mattermost,
        author_id: "alex-1",
        message_id: "snapshot-race",
        routing_context: %{channel_config_id: config.id, conversation_type: :room}
      })

    routed =
      Event.new(incoming, :engine,
        opts: [
          action: :route_incoming_message,
          agent_module: RoutingEditDuringAgentLookup,
          config: Zaq.TestSupport.RoutingTimeoutConfig
        ]
      )
      |> Api.handle_event(:route_incoming_message, %{})

    assert %{destination: :agent} = routed.next_hop
    assert routed.assigns["incoming_message_routing"]["rule_id"] == saved.id
    assert routed.assigns["agent_selection"]["agent_id"] == agent.id
    assert [message] = Repo.all(Message)
    assert routed.assigns["conversation_binding"]["user_message_id"] == message.id
    assert Repo.aggregate(TranscriptMessage, :count) == 1
  end

  test "addressed Engine routing captures before resolving a response" do
    config = connector("mattermost")
    author("Alex", "mattermost", "alex-1", config.id)

    incoming =
      Incoming.new(%{
        content: "@zaq hello",
        channel_id: "room-1",
        provider: :mattermost,
        author_id: "alex-1",
        message_id: "post-3",
        routing_context: %{channel_config_id: config.id, conversation_type: :room}
      })

    event =
      Event.new(incoming, :engine,
        opts: [action: :route_incoming_message, node_router: NoopRouter]
      )

    result = IncomingMessageRouter.route(event)

    refute match?({:error, _}, result.response)
    assert Repo.aggregate(Message, :count) == 1
    assert Repo.aggregate(TranscriptMessage, :count) == 1
  end

  test "email sender and visible recipient receive distinct authorized histories" do
    config = connector("email:imap")
    sender = author("Sender", "email", "sender@example.com", config.id)
    recipient = author("Recipient", "email", "visible@example.com", config.id)
    excluded = author("Hidden", "email", "hidden@example.com", config.id)

    incoming =
      Incoming.new(%{
        content: "per-message audience",
        channel_id: "mail-thread",
        author_id: "sender@example.com",
        message_id: "mail-1",
        provider: :"email:imap",
        routing_context: %{
          channel_config_id: config.id,
          conversation_type: :recipient_addressed,
          topic_id: "INBOX",
          source_scope: "INBOX",
          identity_platform: "email",
          audience: %{
            platform: "email",
            sender: "sender@example.com",
            recipients: ["visible@example.com"]
          }
        }
      })

    assert {:ok, %{transcript_ids: ids}} = HistoryIngress.capture(incoming)
    assert Map.keys(ids) |> Enum.sort() == Enum.sort([sender.id, recipient.id])

    assert {:ok, [%{content: "per-message audience"}]} =
             Conversations.list_canonical_messages(sender, ids[sender.id])

    assert {:ok, [%{content: "per-message audience"}]} =
             Conversations.list_canonical_messages(recipient, ids[recipient.id])

    refute Map.has_key?(ids, excluded.id)
  end

  test "confirmed outbound mail targets only its actual message recipients when the sender is not linked" do
    config = connector("email:imap")
    first = author("First", "email", "first@example.com", config.id)
    later = author("Later", "email", "later@example.com", config.id)

    common = %{
      provider: "email:imap",
      kind: :replicated,
      source_scope: "smtp:confirmed",
      channel_config_id: config.id,
      channel_id: "first@example.com",
      content: "confirmed first delivery",
      message_id: "sent-1",
      audience: %{
        platform: "email",
        sender: "system@example.com",
        recipients: ["first@example.com"]
      }
    }

    assert {:ok, capture} = capture_delivered(common)
    assert {:ok, ^capture} = capture_delivered(common)

    assert {:ok, [%{content: "confirmed first delivery"}]} =
             Conversations.list_canonical_messages(first, capture.transcript_ids[first.id])

    refute Map.has_key?(capture.transcript_ids, later.id)

    second = %{
      common
      | message_id: "sent-2",
        content: "later message",
        audience: %{common.audience | recipients: ["first@example.com", "later@example.com"]}
    }

    assert {:ok, later_capture} = capture_delivered(second)

    assert {:ok, [%{content: "later message"}]} =
             Conversations.list_canonical_messages(later, later_capture.transcript_ids[later.id])

    assert Repo.aggregate(Message, :count) == 2

    assert {:error, :conflicting_delivery_confirmation} =
             capture_delivered(%{
               common
               | audience: %{common.audience | recipients: ["hidden@example.com"]}
             })
  end

  test "reference-only recovery retains the original audience across identity relinking" do
    config = connector("email:imap")
    first = author("Original", "email", "first@example.com", config.id)

    delivery = %{
      confirmation: :confirmed,
      provider: "email:imap",
      kind: :replicated,
      source_scope: "smtp:confirmed",
      channel_config_id: config.id,
      channel_id: "first@example.com",
      content: "persist once",
      message_id: "confirmed-1",
      audience: %{
        platform: "email",
        sender: "system@example.com",
        recipients: ["first@example.com"]
      }
    }

    assert {:error, :abort_confirmation} =
             Repo.transaction(fn ->
               assert {:ok, _} = HistoryIngress.record_confirmation(delivery)
               Repo.rollback(:abort_confirmation)
             end)

    assert Repo.aggregate(Message, :count) == 0
    assert Repo.aggregate(Transcript, :count) == 0
    refute_enqueued(worker: HistoryDeliveryWorker)

    results =
      1..2
      |> Task.async_stream(fn _ -> HistoryIngress.record_confirmation(delivery) end,
        max_concurrency: 2
      )
      |> Enum.map(fn {:ok, result} -> result end)

    assert [{:ok, message_id}, {:ok, same_id}] = results
    assert message_id == same_id
    assert Repo.aggregate(Message, :count) == 1
    assert Repo.aggregate(TranscriptMessage, :count) == 0

    assert [%{args: %{"message_id" => ^message_id}}] =
             all_enqueued(worker: HistoryDeliveryWorker)

    stored = Repo.get!(Message, message_id)
    assert stored.content == "persist once"
    [target_id] = stored.metadata["history_association"]["transcript_ids"]

    assert {:ok, _} = People.update_person(People.get_person!(first.id), %{email: nil})
    for channel <- People.list_person_channels(first.id), do: People.delete_channel(channel)
    replacement = author("Replacement", "email", "first@example.com", config.id)
    assert {:ok, ^message_id} = HistoryIngress.record_confirmation(delivery)
    assert {:ok, :ok} = HistoryIngress.associate_confirmation(message_id)
    assert {:ok, :ok} = HistoryIngress.associate_confirmation(message_id)
    assert Repo.aggregate(Message, :count) == 1
    assert Repo.aggregate(TranscriptMessage, :count) == 1
    for job <- all_enqueued(worker: HistoryDeliveryWorker), do: Repo.delete!(job)
    assert {:ok, :ok} = HistoryIngress.associate_confirmation(message_id)

    assert Repo.get!(Message, message_id).metadata["delivery_confirmation"]["message_id"] ==
             "confirmed-1"

    assert {:ok, [%{message_id: ^message_id}]} =
             Conversations.list_canonical_messages(first, target_id)

    assert {:error, :unauthorized} = Conversations.list_canonical_messages(replacement, target_id)

    assert {:error, :conflicting_delivery_confirmation} =
             HistoryIngress.record_confirmation(%{delivery | content: "changed"})
  end

  property "confirmation replays keep one message, target and reference-only job" do
    check all(
            body <- string(:alphanumeric, min_length: 1, max_length: 300),
            attempts <- integer(1..4),
            max_runs: 12
          ) do
      config = connector("email:imap")

      {:ok, recipient} =
        People.find_or_create_from_channel("email", %{
          channel_id: "recipient@example.com",
          email: "recipient@example.com",
          channel_config_id: config.id
        })

      delivery = %{
        confirmation: :confirmed,
        provider: "email:imap",
        kind: :replicated,
        channel_config_id: config.id,
        channel_id: "recipient@example.com",
        source_scope: "smtp:confirmed",
        message_id: "property-message",
        content: body,
        audience: %{
          platform: "email",
          sender: "system@example.com",
          recipients: ["recipient@example.com"]
        }
      }

      assert {:ok, id} = HistoryIngress.record_confirmation(delivery)

      for _ <- 1..attempts do
        assert {:ok, ^id} = HistoryIngress.record_confirmation(delivery)
        assert {:ok, :ok} = HistoryIngress.capture_confirmed(delivery)
      end

      assert [%{transcript_id: target_id}] =
               Repo.all(from p in TranscriptMessage, where: p.message_id == ^id)

      assert Repo.get!(Transcript, target_id).owner_person_id == recipient.id

      assert [%{args: %{"message_id" => ^id}}] =
               Enum.filter(
                 all_enqueued(worker: HistoryDeliveryWorker),
                 &(&1.args["message_id"] == id)
               )

      assert Repo.get!(Message, id).content == body
    end
  end

  test "confirmed agent email reply reuses its persisted assistant UUID without exposing previous recipients" do
    config = connector("email:imap")
    correspondent = author("Correspondent", "email", "correspondent@example.com", config.id)
    previous = author("Other", "email", "previous@example.com", config.id)

    incoming =
      Incoming.new(%{
        content: "question",
        channel_id: "correspondent@example.com",
        author_id: "correspondent@example.com",
        message_id: "incoming-1",
        provider: :"email:imap",
        metadata: %{"email" => %{"mailbox" => "INBOX"}},
        routing_context: %{
          channel_config_id: config.id,
          conversation_type: :recipient_addressed,
          topic_id: "INBOX",
          source_scope: "INBOX",
          identity_platform: "email",
          audience: %{
            platform: "email",
            sender: "correspondent@example.com",
            recipients: ["previous@example.com"]
          }
        }
      })

    assert {:ok, input} = HistoryIngress.capture(incoming)
    assert {:ok, binding} = Conversations.admit_incoming(incoming)
    assert input.message_id == binding.user_message_id

    assert {:ok, %{assistant_message_id: assistant_id}} =
             Conversations.finalize_incoming(
               binding.user_message_id,
               binding.finalization_token,
               %{
                 answer: "email answer",
                 error: false
               }
             )

    assert {:ok, outbound} =
             capture_delivered(%{
               provider: "email:imap",
               kind: :replicated,
               source_scope: "smtp:confirmed",
               channel_config_id: config.id,
               channel_id: "correspondent@example.com",
               audience: %{
                 platform: "email",
                 sender: "support@example.com",
                 recipients: ["correspondent@example.com"]
               },
               message_id: "smtp-1",
               content: "email answer",
               assistant_message_id: assistant_id
             })

    assert outbound.message_id == assistant_id

    assert {:error, :conflicting_delivery_confirmation} =
             capture_delivered(%{
               provider: "email:imap",
               kind: :replicated,
               source_scope: "smtp:confirmed",
               channel_config_id: config.id,
               channel_id: "correspondent@example.com",
               audience: %{
                 platform: "email",
                 sender: "different@example.com",
                 recipients: ["correspondent@example.com"]
               },
               message_id: "smtp-1",
               content: "email answer",
               assistant_message_id: assistant_id
             })

    assert {:ok, [%{content: "question"}, %{content: "email answer"}]} =
             Conversations.list_canonical_messages(
               correspondent,
               outbound.transcript_ids[correspondent.id]
             )

    assert {:ok, [%{content: "question"}]} =
             Conversations.list_canonical_messages(previous, input.transcript_ids[previous.id])

    assert Repo.aggregate(Message, :count) == 2
  end

  test "capture rejects invalid requests without persisting history" do
    config = connector("mattermost")

    incoming =
      Incoming.new(%{
        content: "request",
        channel_id: "room",
        provider: :mattermost,
        author_id: "person",
        routing_context: %{channel_config_id: config.id, conversation_type: :room}
      })

    assert {:error, :invalid_request} = HistoryIngress.capture(:not_incoming)
    assert {:error, :invalid_request} = HistoryIngress.capture(%{}, :not_options)

    assert {:error, :invalid_request} =
             HistoryIngress.capture_resolved(:not_incoming, 1, :channel)

    assert {:error, :invalid_request} = HistoryIngress.capture_resolved(incoming, 0, :channel)
    assert Repo.aggregate(Message, :count) == 0
    assert Repo.aggregate(Transcript, :count) == 0
    assert Repo.aggregate(TranscriptMessage, :count) == 0
  end

  test "resolved capture excludes unknown audience identities from persisted history context" do
    config = connector("mattermost")
    person = author("Known participant", "mattermost", "known", config.id)

    incoming =
      Incoming.new(%{
        content: "shared history",
        channel_id: "room",
        provider: :mattermost,
        author_id: "known",
        message_id: "context-message",
        routing_context: %{
          channel_config_id: config.id,
          conversation_type: :room,
          audience: %{
            platform: "mattermost",
            sender: "known",
            recipients: ["unknown"],
            participants: [
              %{identifier: "known", role: :sender},
              %{identifier: "unknown", role: :to}
            ]
          }
        }
      })

    assert Enum.any?(incoming.routing_context.audience.participants, fn participant ->
             participant.identifier == "unknown" and participant.role == :to
           end)

    channels_before = Repo.aggregate(Zaq.Accounts.PersonChannel, :count)
    people_before = Repo.aggregate(Zaq.Accounts.Person, :count)

    assert {:ok, captured} = HistoryIngress.capture_resolved(incoming, person.id, :channel)
    stored = Repo.get!(Message, captured.message_id)

    assert stored.history_context["participants"] == [
             %{"person_id" => person.id, "role" => "sender"}
           ]

    refute Repo.exists?(
             from c in Zaq.Accounts.PersonChannel,
               where:
                 c.platform == "mattermost" and c.channel_identifier == "unknown" and
                   c.channel_config_id == ^config.id
           )

    assert Repo.aggregate(Zaq.Accounts.PersonChannel, :count) == channels_before
    assert Repo.aggregate(Zaq.Accounts.Person, :count) == people_before
  end

  test "confirmation guards distinguish invalid scope, missing receipts and malformed UUIDs" do
    config = connector("mattermost")

    delivery = %{
      confirmation: :confirmed,
      provider: "mattermost",
      kind: :replicated,
      channel_config_id: config.id,
      channel_id: "recipient",
      source_scope: "confirmed",
      message_id: "confirmed-guard",
      content: "confirmed",
      audience: %{platform: "mattermost", sender: "bot", recipients: ["recipient"]}
    }

    assert {:error, :invalid_delivery_scope} =
             HistoryIngress.record_confirmation(%{delivery | provider: nil})

    assert {:error, :invalid_delivery_scope} =
             HistoryIngress.record_confirmation(%{delivery | kind: :other})

    assert {:error, :unconfirmed_delivery} = HistoryIngress.record_confirmation(%{})
    assert {:error, _} = HistoryIngress.associate_confirmation("not-a-uuid")

    assert {:error, :missing_confirmation} =
             HistoryIngress.associate_confirmation("00000000-0000-0000-0000-000000000000")

    assert Repo.aggregate(Message, :count) == 0
    assert Repo.aggregate(Transcript, :count) == 0
    refute_enqueued(worker: HistoryDeliveryWorker)
  end

  test "attachments are persisted as canonical descriptors without nil fields" do
    config = connector("mattermost")
    person = author("Attachment author", "mattermost", "attachment-author", config.id)

    incoming =
      Incoming.new(%{
        content: "with attachments",
        channel_id: "room",
        provider: :mattermost,
        author_id: "attachment-author",
        message_id: "attachment-message",
        attachments: [
          %Record{
            id: "file-1",
            kind: :file,
            name: "report.pdf",
            mime_type: "application/pdf",
            size: 12
          },
          %Record{id: nil, kind: :file, name: "sparse"}
        ],
        routing_context: %{channel_config_id: config.id, conversation_type: :room}
      })

    assert {:ok, captured} = HistoryIngress.capture_resolved(incoming, person.id, :channel)

    assert Repo.get!(Message, captured.message_id).attachments == [
             %{
               "id" => "file-1",
               "kind" => "file",
               "name" => "report.pdf",
               "mime_type" => "application/pdf",
               "size" => 12
             },
             %{"name" => "sparse", "kind" => "file"}
           ]
  end

  test "confirmation rejects malformed assistant UUIDs and missing replicated message coordinates" do
    config = connector("mattermost")

    base = %{
      confirmation: :confirmed,
      provider: "mattermost",
      kind: :replicated,
      channel_config_id: config.id,
      channel_id: "recipient",
      source_scope: "confirmed",
      message_id: "external-confirmation",
      content: "confirmed answer",
      audience: %{platform: "mattermost", sender: "bot", recipients: ["recipient"]}
    }

    assert {:error, :source_conflict} =
             HistoryIngress.record_confirmation(
               Map.put(base, :assistant_message_id, "not-a-uuid")
             )

    assert {:error, :invalid_delivery_scope} =
             HistoryIngress.record_confirmation(Map.delete(base, :message_id))

    assert Repo.aggregate(Message, :count) == 0
    assert Repo.aggregate(Transcript, :count) == 0
    refute_enqueued(worker: HistoryDeliveryWorker)
  end

  test "replicated confirmation reports invalid Facts coordinates and invalid recipient evidence" do
    config = connector("mattermost")
    author("Recipient", "mattermost", "facts-recipient", config.id)

    base = %{
      confirmation: :confirmed,
      provider: "mattermost",
      kind: :replicated,
      channel_config_id: config.id,
      channel_id: "facts-recipient",
      source_scope: "confirmed",
      message_id: "facts-message",
      content: "confirmed answer",
      audience: %{platform: "mattermost", sender: "bot", recipients: ["facts-recipient"]}
    }

    assert {:error, :invalid_history_facts} =
             HistoryIngress.record_confirmation(
               Map.put(base, :conversation_id, String.duplicate("x", 256))
             )

    assert {:error, :invalid_recipient_evidence} =
             HistoryIngress.record_confirmation(%{
               base
               | channel_id: "not-in-audience",
                 message_id: "bad-audience"
             })

    assert Repo.aggregate(Message, :count) == 0
    assert Repo.aggregate(Transcript, :count) == 0
    assert Repo.aggregate(TranscriptMessage, :count) == 0
    refute_enqueued(worker: HistoryDeliveryWorker)
  end

  test "direct confirmation without a persisted execution response is rejected" do
    config = connector("mattermost")

    delivery = %{
      confirmation: :confirmed,
      provider: "mattermost",
      kind: :direct,
      channel_config_id: config.id,
      channel_id: "direct-channel",
      source_scope: "direct",
      message_id: "direct-response",
      user_message_id: "00000000-0000-0000-0000-000000000001",
      assistant_message_id: "00000000-0000-0000-0000-000000000002",
      content: "answer"
    }

    assert {:error, :invalid_delivery_scope} = HistoryIngress.record_confirmation(delivery)
    assert Repo.aggregate(Message, :count) == 0
    refute_enqueued(worker: HistoryDeliveryWorker)
  end

  test "inactive discovered recipients do not own confirmed history" do
    config = connector("mattermost")
    inactive = author("Inactive", "mattermost", "inactive-recipient", config.id)
    active = author("Active", "mattermost", "active-recipient", config.id)
    assert {:ok, _} = People.update_person(inactive, %{status: "inactive"})

    delivery = %{
      confirmation: :confirmed,
      provider: "mattermost",
      kind: :replicated,
      channel_config_id: config.id,
      channel_id: "active-recipient",
      source_scope: "confirmed",
      message_id: "inactive-test-message",
      content: "to active only",
      audience: %{
        platform: "mattermost",
        sender: "bot",
        recipients: ["inactive-recipient", "active-recipient"]
      }
    }

    assert {:ok, %{transcript_ids: targets}} = capture_delivered(delivery)
    refute Map.has_key?(targets, inactive.id)
    assert targets[active.id]
  end
end
