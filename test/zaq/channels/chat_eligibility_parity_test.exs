defmodule Zaq.Channels.ChatEligibilityParityTest do
  use Zaq.DataCase, async: false

  import Zaq.TestSupport.WorkflowExecutionFixtures, only: [run_step: 1]

  alias Jido.Chat
  alias Jido.Chat.{Author, ChannelMeta, Incoming, Mention, ReplyContext}
  alias Zaq.Agent.Tools.Workflow.Condition
  alias Zaq.Channels.JidoChatBridge
  alias Zaq.Engine.Workflows

  defmodule RootAdapter do
    def fetch_message("room", "root", _opts), do: {:ok, %{"user_id" => "bot"}}
    def fetch_message("room", "human-root", _opts), do: {:ok, %{"user_id" => "human"}}
  end

  test "one generic Condition agrees with registered admission for independent and overlapping triggers" do
    use_router()

    fixture =
      Path.expand(
        "../../support/fixtures/workflows/default_chat_response_eligibility.json",
        __DIR__
      )
      |> File.read!()
      |> Jason.decode!()

    assert {:ok, workflow} = Workflows.import_workflow(fixture)
    assert [step] = workflow.nodes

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

    for {label, connector, message, facts, expected} <- examples do
      action = if expected, do: :route_incoming_message, else: :receive_incoming_message

      for subscribed? <- [false, true] do
        process_message(connector, message, subscribed?)
        assert_received {:eligibility_action, ^action}, label
        refute_received {:eligibility_action, _}, label
      end

      facts = Map.merge(%{"is_thread_reply" => false, "bot_identity_configured" => true}, facts)

      assert {:ok, run} =
               Workflows.create_run(workflow, %{
                 "request" => facts,
                 "assigns" => %{"trigger_type" => "manual"},
                 "trace_id" => Ecto.UUID.generate()
               })

      params =
        Map.merge(step.params, %{
          wrapped_module: Condition,
          run_id: run.id,
          step_name: step.name,
          step_index: step.index,
          input: facts
        })

      assert {:ok, %{passed: ^expected}} = run_step(params), label
      assert [%{results: %{"passed" => ^expected}}] = Workflows.list_step_runs(run.id), label
    end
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
      case event.opts[:action] do
        :route_incoming_message ->
          send(self(), {:eligibility_action, :route_incoming_message})
          %{event | response: :ok}

        :receive_incoming_message ->
          send(self(), {:eligibility_action, :receive_incoming_message})
          %{event | response: {:ok, %{message_id: "stored"}}}

        _ ->
          event
      end
    end)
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
