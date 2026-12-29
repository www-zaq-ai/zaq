defmodule Zaq.Channels.ChatEligibilityParityTest do
  use Zaq.DataCase, async: false

  alias Jido.Chat
  alias Jido.Chat.{Author, ChannelMeta, Incoming, Mention, ReplyContext}
  alias Zaq.Channels.JidoChatBridge
  alias Zaq.Engine.IncomingMessageRouting
  alias Zaq.Engine.Workflows.WorkflowRun
  alias Zaq.TestSupport.RoutingTimeoutConfig

  defmodule RootAdapter do
    def fetch_message("room", "root", _opts), do: {:ok, %{"user_id" => "bot"}}
    def fetch_message("room", "human-root", _opts), do: {:ok, %{"user_id" => "human"}}
    def fetch_message("room", "unavailable", _opts), do: {:error, :not_found}
  end

  test "registered ingress follows the seeded eligibility policy for independent and overlapping triggers" do
    use_router()
    initial_runs = Repo.aggregate(WorkflowRun, :count)

    bot = %Author{user_id: "bot", user_name: "configured_bot"}
    quoted = %ReplyContext{external_message_id: "quoted", author: bot}
    thread = %{external_thread_id: "human-root"}
    reply = %{external_reply_to_id: "quoted", reply_context: quoted}
    mention = %{mentions: [%Mention{user_id: "bot"}]}
    report = %{was_mentioned: true}

    examples = [
      {"DM", :dm, %{}, %{"is_dm" => true}, true},
      {"explicit mention in another user's thread", :bot, Map.merge(thread, mention),
       %{"is_thread_reply" => true, "explicit_bot_mention" => true}, true},
      {"verified reply in another user's thread", :bot, Map.merge(thread, reply),
       %{"is_thread_reply" => true, "verified_reply_to_bot" => true}, true},
      {"unmentioned reply under the bot's root", :bot, %{external_thread_id: "root"},
       %{"is_thread_reply" => true, "bot_authored_thread_root" => true}, true},
      {"non-thread pattern", :bot, %{text: "deploy now"}, %{"configured_pattern_match" => true},
       true},
      {"non-thread adapter mention", :bot, report, %{"adapter_reported_mention" => true}, true},
      {"thread adapter mention with no bot identity", :no_bot, Map.merge(thread, report),
       %{
         "is_thread_reply" => true,
         "adapter_reported_mention" => true,
         "bot_identity_configured" => false
       }, true},
      {"thread adapter mention with known bot identity", :bot, Map.merge(thread, report),
       %{"is_thread_reply" => true, "adapter_reported_mention" => true}, false},
      {"thread pattern alone", :bot, Map.put(thread, :text, "deploy now"),
       %{"is_thread_reply" => true, "configured_pattern_match" => true}, false},
      {"quoted bot with mismatched target", :bot,
       Map.merge(thread, %{reply | external_reply_to_id: "other"}), %{"is_thread_reply" => true},
       false},
      {"overlapping pattern, mention and reply", :bot,
       reply |> Map.merge(mention) |> Map.put(:text, "deploy now"),
       %{
         "configured_pattern_match" => true,
         "explicit_bot_mention" => true,
         "verified_reply_to_bot" => true
       }, true},
      {"unaddressed room", :bot, %{}, %{}, false}
    ]

    for {label, connector, message, facts, expected} <- examples,
        subscribed? <- [false, true] do
      process_message(connector, message, subscribed?)
      assert_received {:resolved_route, actual_facts, resolution}, label
      assert Map.take(actual_facts, Map.keys(facts)) == facts, label
      assert resolution.mode == if(expected, do: :none, else: :silent), label
      refute_received {:resolved_route, _, _}, label
    end

    assert Repo.aggregate(WorkflowRun, :count) == initial_runs
  end

  test "registered ingress projects distinct reply, mention, and thread-root evidence" do
    use_router()

    stub(Zaq.NodeRouterMock, :dispatch, fn event ->
      assert_chat_ingress(event)
      send(self(), {:facts, Zaq.Engine.Messages.Incoming.routing_facts(event.request)})
      %{event | response: :ok}
    end)

    message = %{
      external_thread_id: "human-root",
      external_reply_to_id: "quoted",
      reply_context: %ReplyContext{
        external_message_id: "quoted",
        author: %Author{user_id: "bot", user_name: "configured_bot"}
      },
      was_mentioned: true
    }

    for subscribed? <- [false, true] do
      process_message(:bot, message, subscribed?)

      assert_received {:facts,
                       %{
                         "is_dm" => false,
                         "is_thread_reply" => true,
                         "verified_reply_to_bot" => true,
                         "explicit_bot_mention" => false,
                         "adapter_reported_mention" => true,
                         "bot_identity_configured" => true
                       }}

      refute_received {:facts, _}
    end

    process_message(:bot, %{external_thread_id: "human-root"}, false)

    assert_received {:facts,
                     %{"bot_authored_thread_root" => false, "verified_reply_to_bot" => false}}

    process_message(
      :bot,
      %{message | external_thread_id: "unavailable", external_reply_to_id: "other"},
      false
    )

    assert_received {:facts, facts}
    refute Map.has_key?(facts, "bot_authored_thread_root")
    refute Map.has_key?(facts, "verified_reply_to_bot")

    process_message(:no_bot, %{external_thread_id: "root", was_mentioned: true}, false)

    assert_received {:facts,
                     %{
                       "bot_identity_configured" => false,
                       "explicit_bot_mention" => false,
                       "adapter_reported_mention" => true
                     }}
  end

  defp use_router do
    previous = Application.fetch_env(:zaq, :chat_bridge_node_router_module)
    Application.put_env(:zaq, :chat_bridge_node_router_module, Zaq.NodeRouterMock)

    on_exit(fn ->
      case previous do
        {:ok, router} -> Application.put_env(:zaq, :chat_bridge_node_router_module, router)
        :error -> Application.delete_env(:zaq, :chat_bridge_node_router_module)
      end
    end)

    stub(Zaq.NodeRouterMock, :dispatch, fn event ->
      assert_chat_ingress(event)

      opts = Keyword.put(event.opts, :config, RoutingTimeoutConfig)

      facts = Zaq.Engine.Messages.Incoming.routing_facts(event.request)
      resolution = IncomingMessageRouting.resolve(event.request, opts)
      send(self(), {:resolved_route, facts, resolution})
      %{event | response: :ok}
    end)
  end

  defp assert_chat_ingress(event) do
    assert event.opts[:action] == :route_incoming_message
    assert event.opts[:chat_eligibility]
    assert event.opts[:confidential]
  end

  defp process_message(connector, message, subscribed?) do
    bot_id = if connector == :no_bot, do: nil, else: "bot"

    config = %{
      provider: "mattermost",
      settings: %{"jido_chat" => %{"bot_user_id" => bot_id, "message_patterns" => ["deploy"]}}
    }

    incoming =
      struct!(
        %Incoming{
          text: "hello",
          external_room_id: "room",
          external_message_id: "message",
          author: %Author{user_id: "human", user_name: "alice"},
          channel_meta: %ChannelMeta{adapter_name: :mattermost, is_dm: connector == :dm}
        },
        message
      )

    key = JidoChatBridge.thread_key(:mattermost, "room", incoming.external_thread_id || "room")

    chat =
      Chat.new(adapters: %{mattermost: RootAdapter})
      |> JidoChatBridge.register_handlers(config)

    chat = if subscribed?, do: Chat.subscribe(chat, key), else: chat
    assert {:ok, _, _} = Chat.process_message(chat, :mattermost, key, incoming, [])
  end
end
