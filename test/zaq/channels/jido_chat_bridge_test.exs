defmodule Zaq.Channels.JidoChatBridgeTest do
  use Zaq.DataCase, async: false
  use ExUnitProperties
  import ExUnit.CaptureLog

  alias ExGram.Adapter.Test, as: ExGramTestAdapter
  alias Jido.Chat
  alias Jido.Chat.Author
  alias Jido.Chat.ChannelMeta
  alias Jido.Chat.Incoming, as: ChatIncoming
  alias Jido.Chat.Media
  alias Jido.Chat.Mention
  alias Jido.Chat.ReplyContext
  alias Jido.Chat.Telegram.Adapter, as: TelegramAdapter
  alias Zaq.Agent.{MCP, ServerManager}
  alias Zaq.Agent.Tools.DataSource.DownloadDocument
  alias Zaq.Channels.Bridge
  alias Zaq.Channels.JidoChatBridge
  alias Zaq.Channels.JidoChatBridge.State
  alias Zaq.Channels.RetrievalChannel
  alias Zaq.Channels.Supervisor
  alias Zaq.ConnectorConfig.Settings
  alias Zaq.Contracts.Record
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Engine.Conversations
  alias Zaq.Engine.IncomingMessageRouter
  alias Zaq.Engine.IncomingMessageRouting
  alias Zaq.Engine.IncomingMessageRoutingRule
  alias Zaq.Engine.Messages.{Incoming, Outgoing}
  alias Zaq.Materialization.Handle
  alias Zaq.Repo
  alias Zaq.SystemConfigFixtures
  alias Zaq.TestSupport.OpenAIStub
  alias Zaq.Types.EncryptedString

  # ── Stub modules ──────────────────────────────────────────────────────

  defmodule UnresolvedIdentityResolver do
    def resolve(_incoming, _opts), do: {:error, :not_found}
    def person_payload(_person), do: raise("unexpected person payload")
  end

  defmodule StubHooks do
    def dispatch_sync(:reply_received, post, _ctx) do
      (Process.whereis(:bridge_test_observer) || self())
      |> then(&send(&1, {:reply_received, post}))

      :ok
    end

    def dispatch_sync(_event, _payload, _ctx), do: :ok
  end

  defmodule FetchMediaAdapter do
    def fetch_media(reference, opts) do
      send(Process.whereis(:bridge_test_observer) || self(), {:fetch_media, reference, opts})
      {:ok, <<0, 1, 2, 3>>}
    end
  end

  defmodule FetchMediaResultAdapter do
    def fetch_media(reference, opts) do
      send(self(), {:fetch_media_result, reference, opts})
      Process.get(:fetch_media_result, {:ok, <<0, 1, 2, 3>>})
    end
  end

  defmodule MediaMaterializationConfig do
    def get(:zaq, :channels, _default, _opts) do
      %{mattermost: %{bridge: JidoChatBridge, adapter: Process.get(:fetch_media_adapter)}}
    end

    def get(:zaq, :message_trace_artifact_max_bytes, default, _opts),
      do: Process.get(:fetch_media_limit, default)

    def get(_app, _key, default, _opts), do: default
  end

  defmodule StubPipeline do
    def run(%Incoming{} = incoming, opts) do
      (Process.whereis(:bridge_test_observer) || self())
      |> then(&send(&1, {:pipeline_run, incoming.content, opts}))

      %Outgoing{
        body: "stub answer",
        channel_id: incoming.channel_id,
        provider: incoming.provider,
        metadata: %{
          answer: "stub answer",
          confidence_score: 0.9,
          latency_ms: 42,
          prompt_tokens: 10,
          completion_tokens: 20,
          total_tokens: 30,
          error: false
        }
      }
    end
  end

  defmodule NilPipeline do
    def dispatch(event), do: %{event | response: nil}
  end

  defmodule OkTuplePipeline do
    def dispatch(event) do
      outgoing = %Outgoing{
        body: "ok",
        channel_id: event.request.channel_id,
        provider: event.request.provider
      }

      %{event | response: {:ok, outgoing}}
    end
  end

  defmodule ErrorTuplePipeline do
    def dispatch(event), do: %{event | response: {:error, :pipeline_failed}}
  end

  defmodule InvalidPipeline do
    def dispatch(event), do: %{event | response: :unexpected}
  end

  defmodule StubRouter do
    def deliver(%Outgoing{} = outgoing) do
      (Process.whereis(:bridge_test_observer) || self())
      |> then(&send(&1, {:router_deliver, outgoing}))

      :ok
    end
  end

  defmodule FailingRouter do
    def deliver(_outgoing), do: {:error, :timeout}
  end

  defmodule StubNodeRouter do
    alias Zaq.Engine.Messages.Outgoing

    def dispatch(event) do
      response =
        case event.opts[:action] do
          :route_incoming_message ->
            StubPipeline.run(event.request, event.opts[:pipeline_opts] || [])

          :run_pipeline ->
            %Outgoing{
              body: "stub from node router",
              channel_id: event.request.channel_id,
              provider: event.request.provider,
              metadata: %{answer: "stub"}
            }

          :deliver_outgoing ->
            :ok

          :receive_incoming_message ->
            {:ok, %{message_id: "stored"}}

          _ ->
            {:error, :unsupported}
        end

      %{event | response: response}
    end
  end

  defmodule PassiveCaptureRouter do
    def dispatch(event) do
      send(self(), {:passive_history_event, event})
      %{event | response: {:ok, %{message_id: "stored"}}}
    end
  end

  defmodule RealRunPipelineNodeRouter do
    def dispatch(event) do
      case event.opts[:action] do
        :route_incoming_message ->
          event
          |> IncomingMessageRouter.route()
          |> dispatch()

        :run_pipeline ->
          Zaq.NodeRouter.dispatch(event, %{
            current_node_fn: fn -> node() end,
            node_list_fn: fn -> [] end
          })

        :deliver_outgoing ->
          %{event | response: :ok}

        _ ->
          %{event | response: {:error, :unsupported}}
      end
    end
  end

  defmodule RealAllActionsNodeRouter do
    def dispatch(event) do
      Zaq.NodeRouter.dispatch(event, %{
        current_node_fn: fn -> node() end,
        node_list_fn: fn -> [] end
      })
    end
  end

  defmodule CapturingNodeRouter do
    alias Zaq.Engine.Messages.Outgoing

    def dispatch(event) do
      response =
        case event.opts[:action] do
          :route_incoming_message ->
            send(self(), {:node_router_route_incoming_event, event})

            routed_event = IncomingMessageRouter.route(event)

            if routed_event.opts[:action] == :run_pipeline do
              send(self(), {:node_router_run_pipeline_event, routed_event})
            end

            %Outgoing{
              body: "captured",
              channel_id: event.request.channel_id,
              provider: event.request.provider,
              metadata: %{answer: "captured"}
            }

          :run_pipeline ->
            send(self(), {:node_router_run_pipeline_event, event})

            %Outgoing{
              body: "captured",
              channel_id: event.request.channel_id,
              provider: event.request.provider,
              metadata: %{answer: "captured"}
            }

          :deliver_outgoing ->
            :ok

          _ ->
            {:error, :unsupported}
        end

      %{event | response: response}
    end

    def fire(event) do
      send(self(), {:node_router_fire_event, event})
      event
    end
  end

  defmodule StubAdapterOutbound do
    def start_typing(channel_id, opts) do
      send(self(), {:start_typing, channel_id, opts})
      :ok
    end

    def add_reaction(channel_id, message_id, emoji, opts) do
      send(self(), {:add_reaction, channel_id, message_id, emoji, opts})
      {:ok, %{}}
    end

    def remove_reaction(channel_id, message_id, emoji, opts) do
      send(self(), {:remove_reaction, channel_id, message_id, emoji, opts})
      :ok
    end
  end

  defmodule StubAdapterNoOutboundFns do
    def listener_child_specs(_bridge_id, _opts), do: {:ok, []}
  end

  defmodule StubAdapterOutboundError do
    def start_typing(_channel_id, _opts), do: {:error, :typing_failed}
    def add_reaction(_channel_id, _message_id, _emoji, _opts), do: {:error, :reaction_failed}
    def remove_reaction(_channel_id, _message_id, _emoji, _opts), do: {:error, :reaction_failed}
  end

  defmodule StubAdapterOutboundUnexpected do
    def start_typing(_channel_id, _opts), do: :unexpected
    def add_reaction(_channel_id, _message_id, _emoji, _opts), do: :unexpected
    def remove_reaction(_channel_id, _message_id, _emoji, _opts), do: :unexpected
  end

  defmodule StubAdapterListenerOpts do
    def listener_child_specs(_bridge_id, opts) do
      send(self(), {:listener_child_specs_opts, opts})
      {:ok, []}
    end
  end

  defmodule StubAdapterIngressEnsure do
    def listener_child_specs(_bridge_id, _opts), do: {:ok, []}

    def ensure_ingress_subscription(bridge_id, opts) do
      send(self(), {:ensure_ingress_subscription, bridge_id, opts})
      {:ok, %{subscription_id: "telegram:webhook:#{bridge_id}"}}
    end
  end

  defmodule StubChatModule do
    def handle_webhook_request(chat, adapter_name, request, opts) do
      (Process.whereis(:bridge_test_observer) || self())
      |> then(&send(&1, {:handle_webhook_request_called, chat, adapter_name, request, opts}))

      {:ok, chat, :noop, %{status: 204, headers: %{"x-webhook" => "ok"}, body: "accepted"}}
    end
  end

  defmodule StubWebhookStateUnexpected do
    def process_webhook_request(_pid, _config, _payload), do: :unexpected
  end

  defmodule StubAdapterTestConnection do
    def send_message(channel_id, message, opts) do
      send(self(), {:adapter_send_message, channel_id, message, opts})
      {:ok, :sent}
    end
  end

  defmodule StubAdapterGetUser do
    alias Jido.Chat.UserInfo

    def get_user("phone-only", _opts),
      do: {:ok, UserInfo.new(%{id: "phone-only", metadata: %{phone: "+15550001"}})}

    def get_user("explicit-empty-name", _opts),
      do: {:ok, UserInfo.new(%{id: "explicit-empty-name", display_name: ""})}

    def get_user(author_id, opts) do
      send(self(), {:adapter_get_user, author_id, opts})

      {:ok,
       %{
         email: "user@example.com",
         display_name: "Display Name",
         username: "profile_user",
         phone: "+15550001"
       }}
    end
  end

  defmodule StubAdapterGetUserFullName do
    def get_user(author_id, opts) do
      send(self(), {:adapter_get_user_full_name, author_id, opts})

      {:ok,
       %{
         email: "user@example.com",
         full_name: "Full Name Only",
         username: "profile_user",
         phone: "+15550002"
       }}
    end
  end

  defmodule StubAdapterThreadPost do
    def send_message(channel_id, text, opts) do
      send(self(), {:adapter_send_message, channel_id, text, opts})
      {:ok, %{external_message_id: "post-123"}}
    end
  end

  defmodule StubAdapterThreadPostWithUpdate do
    def send_message(channel_id, text, opts) do
      send(self(), {:adapter_send_message, channel_id, text, opts})
      {:ok, %{external_message_id: "post-123"}}
    end

    def edit_message(channel_id, message_id, text, opts) do
      send(self(), {:adapter_edit_message, channel_id, message_id, text, opts})
      :ok
    end
  end

  defmodule StubAdapterThreadPostWithUpdateError do
    def send_message(_channel_id, _text, _opts) do
      {:ok, %{external_message_id: "post-123"}}
    end

    def edit_message(_channel_id, _message_id, _text, _opts), do: {:error, :edit_failed}
  end

  defmodule FailingThreadPostAdapter do
    def send_message(_channel_id, _text, _opts), do: {:error, :send_failed}
  end

  defmodule StubOnReplyWorker do
    use Oban.Worker, queue: :default

    @impl Oban.Worker
    def perform(_job), do: :ok
  end

  defmodule InvalidOnReplyWorker do
    def new(_args), do: Oban.Job.new(%{}, queue: :default)
  end

  defmodule ErrorOnReplyWorker do
    def new(_args) do
      %Oban.Job{}
      |> Ecto.Changeset.change()
      |> Ecto.Changeset.add_error(:worker, "invalid worker")
    end
  end

  defmodule StubObanInsertError do
    def insert(%Ecto.Changeset{} = changeset), do: {:error, changeset}
  end

  defmodule StubAdapterCapabilities do
    def capabilities do
      %{
        text: :native,
        image: :unsupported,
        add_reaction: :native,
        open_thread: :fallback,
        start_typing: :native,
        stream: :fallback,
        file: :unsupported
      }
    end
  end

  defmodule StubAdapterCapabilitiesBooleans do
    def capabilities do
      %{"edit_messages" => true, "file" => false, "mode" => "native"}
    end
  end

  defmodule StubAdapterCapabilitiesBoolsAndNil do
    def capabilities do
      %{"typing" => true, "file" => false, "audio" => nil}
    end
  end

  defmodule StubAdapterCapabilitiesNativeOnly do
    def capabilities do
      %{start_typing: :native}
    end
  end

  defmodule StubAdapterCapabilitiesMedia do
    def capabilities, do: %{send_file: :native}
  end

  defmodule StubAdapterCapabilitiesStreaming do
    def capabilities, do: [:streaming]
  end

  defmodule StubAdapterCapabilitiesEdit do
    def capabilities, do: %{edit_messages: :provider_specific}
  end

  defmodule StubAdapterWebhookIngress do
    def listener_child_specs(_bridge_id, _opts), do: {:ok, []}

    def ensure_ingress_subscription(bridge_id, opts) do
      send(self(), {:ensure_ingress_subscription, bridge_id, opts})
      Process.get(:stub_ensure_ingress_subscription_result, {:ok, %{subscription_id: bridge_id}})
    end

    def list_ingress_subscriptions(bridge_id, opts) do
      send(self(), {:list_ingress_subscriptions, bridge_id, opts})
      Process.get(:stub_list_ingress_subscriptions_result, {:ok, []})
    end

    def delete_ingress_subscription(bridge_id, subscription_id, opts) do
      send(self(), {:delete_ingress_subscription, bridge_id, subscription_id, opts})

      Process.get(
        :stub_delete_ingress_subscription_result,
        {:ok, %{subscription_id: subscription_id}}
      )
    end
  end

  defmodule StubSupervisorRuntimeLookup do
    def lookup_runtime(bridge_id) do
      send(self(), {:lookup_runtime_called, bridge_id})
      Process.get(:stub_lookup_runtime_result, {:error, :not_running})
    end

    def lookup_state_pid(bridge_id) do
      send(self(), {:lookup_state_pid_called, bridge_id})
      Process.get(:stub_lookup_state_pid_result, {:error, :not_running})
    end
  end

  defmodule StubStateStatus do
    def record_ingress_status(_pid, status), do: Process.put(:stub_ingress_status, status)
    def ingress_status(_pid), do: Process.get(:stub_ingress_status)
  end

  defmodule StubWebhookStateError do
    def process_webhook_request(_pid, _config, _payload), do: {:error, :webhook_failed}
  end

  defmodule StubWebhookStateRefresh do
    def refresh_config(state_pid, config) do
      send(self(), {:refresh_config_called, state_pid, config})
      {:error, :stale}
    end

    def process_webhook_request(pid, config, payload) do
      send(self(), {:process_webhook_request_called, pid, config, payload})
      {:ok, %{response: %{status: 202}}}
    end
  end

  defmodule StubSupervisorStartError do
    def lookup_state_pid(bridge_id) do
      send(self(), {:lookup_state_pid_called, bridge_id})
      {:error, :not_running}
    end

    def start_runtime(bridge_id, _state_spec, _listeners) do
      send(self(), {:start_runtime_called, bridge_id})
      {:error, :start_failed}
    end
  end

  defmodule StubSupervisorRefreshRestartOk do
    def lookup_state_pid(bridge_id) do
      send(self(), {:lookup_state_pid_called, bridge_id})
      {:ok, self()}
    end

    def start_runtime(bridge_id, _state_spec, _listeners) do
      send(self(), {:start_runtime_called, bridge_id})
      {:ok, self()}
    end

    def stop_bridge_runtime(config, bridge_id) do
      send(self(), {:stop_bridge_runtime_called, config, bridge_id})
      :ok
    end
  end

  defmodule StubSupervisorRefreshRestartNotRunning do
    def lookup_state_pid(bridge_id) do
      send(self(), {:lookup_state_pid_called, bridge_id})
      {:ok, self()}
    end

    def start_runtime(bridge_id, _state_spec, _listeners) do
      send(self(), {:start_runtime_called, bridge_id})
      {:ok, self()}
    end

    def stop_bridge_runtime(config, bridge_id) do
      send(self(), {:stop_bridge_runtime_called, config, bridge_id})
      {:error, :not_running}
    end
  end

  defmodule StubSupervisorRefreshRestartError do
    def lookup_state_pid(bridge_id) do
      send(self(), {:lookup_state_pid_called, bridge_id})
      {:ok, self()}
    end

    def start_runtime(bridge_id, _state_spec, _listeners) do
      send(self(), {:start_runtime_called, bridge_id})
      {:ok, self()}
    end

    def stop_bridge_runtime(config, bridge_id) do
      send(self(), {:stop_bridge_runtime_called, config, bridge_id})
      {:error, :stop_failed}
    end
  end

  defmodule StubAdapterListenerError do
    def listener_child_specs(_bridge_id, _opts), do: {:error, :listener_boot_failed}
  end

  defmodule StubAdapterOpenDmChannel do
    def open_dm_channel(bot_user_id, author_id, opts) do
      send(self(), {:open_dm_channel, bot_user_id, author_id, opts})
      {:ok, %{"id" => "DM_CH_BRIDGE_1"}}
    end
  end

  defmodule StubAdapterOpenDmChannelNoId do
    def open_dm_channel(_bot_user_id, _author_id, _opts) do
      {:ok, %{}}
    end
  end

  defmodule StubListenerAdapter do
    def transform_incoming(%{"type" => "message", "text" => text}) do
      {:ok,
       %ChatIncoming{
         text: text,
         external_room_id: "chan-1",
         external_thread_id: nil,
         external_message_id: "msg-1",
         author: %Author{user_id: "u1", user_name: "alice"},
         was_mentioned: true,
         metadata: %{},
         channel_meta: ChannelMeta.new(%{adapter_name: :mattermost, is_dm: false})
       }}
    end

    def transform_incoming(%{"type" => "thread_reply", "text" => text, "root_id" => root_id}) do
      {:ok,
       %ChatIncoming{
         text: text,
         external_room_id: "chan-1",
         external_thread_id: root_id,
         external_message_id: "reply-1",
         author: %Author{user_id: "u1", user_name: "alice"},
         was_mentioned: false,
         metadata: %{},
         channel_meta: ChannelMeta.new(%{adapter_name: :mattermost, is_dm: false})
       }}
    end

    def transform_incoming(%{"type" => "reaction"}), do: {:error, :unsupported_event}
  end

  defmodule StubThreadRootAdapter do
    def fetch_message(channel_id, message_id, _opts) do
      send(self(), {:fetch_thread_root, channel_id, message_id})

      case Process.get(:thread_root_author_id) do
        {:error, reason} -> {:error, reason}
        author_id -> {:ok, %{"id" => message_id, "user_id" => author_id}}
      end
    end
  end

  defmodule StubSupervisorAlreadyRunning do
    def lookup_state_pid(_bridge_id), do: {:error, :not_running}
    def start_runtime(_bridge_id, _state_spec, _listeners), do: {:error, :already_running}
    def stop_bridge_runtime(_config, _bridge_id), do: :ok
  end

  defmodule StubSupervisorStopError do
    def lookup_state_pid(_bridge_id), do: {:error, :not_running}
    def start_runtime(_bridge_id, _state_spec, _listeners), do: {:ok, self()}
    def stop_bridge_runtime(_config, _bridge_id), do: {:error, :stop_failed}
  end

  defmodule StubAccounts do
    def get_user_by_username(name) when name in ["alice", "Alice"],
      do: %{id: "u1", username: "alice"}

    def get_user_by_username(_), do: nil
  end

  defmodule StubPermissions do
    def list_accessible_role_ids(%{id: "u1"}), do: ["role1", "role2"]
  end

  setup context do
    unless context[:persisted_room_reply_policy] do
      Application.put_env(:zaq, :pipeline_hooks_module, StubHooks)
      Application.put_env(:zaq, :chat_bridge_router_module, StubRouter)
      Application.put_env(:zaq, :chat_bridge_accounts_module, StubAccounts)
      Application.put_env(:zaq, :chat_bridge_permissions_module, StubPermissions)

      Application.put_env(
        :zaq,
        :communication_bridge_identity_resolver,
        UnresolvedIdentityResolver
      )

      Application.put_env(:zaq, :chat_bridge_node_router_module, StubNodeRouter)
      Application.delete_env(:zaq, :chat_bridge_supervisor_module)
      Application.delete_env(:zaq, :chat_bridge_oban_module)
      Application.delete_env(:zaq, :chat_bridge_chat_module)

      on_exit(fn ->
        Application.delete_env(:zaq, :pipeline_hooks_module)
        Application.delete_env(:zaq, :chat_bridge_router_module)
        Application.delete_env(:zaq, :chat_bridge_accounts_module)
        Application.delete_env(:zaq, :chat_bridge_permissions_module)
        Application.delete_env(:zaq, :communication_bridge_identity_resolver)
        Application.delete_env(:zaq, :chat_bridge_node_router_module)
        Application.delete_env(:zaq, :chat_bridge_supervisor_module)
        Application.delete_env(:zaq, :chat_bridge_oban_module)
        Application.delete_env(:zaq, :chat_bridge_chat_module)
      end)

      :ok
    end

    :ok
  end

  # ── to_internal/2 ─────────────────────────────────────────────────────

  describe "to_internal/2" do
    test "maps all fields from a full Chat.Incoming" do
      incoming = %ChatIncoming{
        text: "hello",
        external_room_id: "room1",
        external_thread_id: "thread1",
        external_message_id: "msg1",
        author: %Author{user_id: "u1", user_name: "alice"},
        metadata: %{raw: "data"}
      }

      msg = JidoChatBridge.to_internal(incoming, :mattermost)

      assert msg.content == "hello"
      assert msg.channel_id == "room1"
      assert msg.thread_id == "thread1"
      assert msg.message_id == "msg1"
      assert msg.author_id == "u1"
      assert msg.author_name == "alice"
      assert msg.provider == :mattermost
      assert msg.metadata[:raw] == "data"

      assert msg.metadata["telemetry_dimensions"] == %{
               "channel_id" => "room1",
               "channel_config_id" => "unknown",
               "channel_type" => "mattermost",
               "provider" => "mattermost",
               "retrieval_channel_id" => "unknown"
             }
    end

    test "sets provider from argument" do
      incoming = %ChatIncoming{
        text: "hi",
        external_room_id: "room1",
        external_thread_id: nil,
        external_message_id: nil,
        author: nil,
        metadata: %{}
      }

      msg = JidoChatBridge.to_internal(incoming, :slack)
      assert msg.provider == :slack
    end

    test "maps nil author to nil author fields" do
      incoming = %ChatIncoming{
        text: "hi",
        external_room_id: "room2",
        external_thread_id: nil,
        external_message_id: nil,
        author: nil,
        metadata: %{}
      }

      msg = JidoChatBridge.to_internal(incoming, :mattermost)

      assert is_nil(msg.author_id)
      assert is_nil(msg.author_name)
    end

    test "canonicalizes integer external_message_id without changing the transport payload" do
      incoming = %ChatIncoming{
        text: "hi",
        external_room_id: "room-int",
        external_thread_id: nil,
        external_message_id: 123,
        author: %Author{user_id: "u1", user_name: "alice"},
        metadata: %{}
      }

      msg = JidoChatBridge.to_internal(incoming, :telegram)

      assert incoming.external_message_id == 123
      assert msg.message_id == "123"
    end

    test "normalizes nil metadata to empty map" do
      incoming = %ChatIncoming{
        text: "hi",
        external_room_id: "room3",
        external_thread_id: nil,
        external_message_id: nil,
        author: nil,
        metadata: nil
      }

      msg = JidoChatBridge.to_internal(incoming, :mattermost)

      assert msg.metadata["telemetry_dimensions"] == %{
               "channel_id" => "room3",
               "channel_config_id" => "unknown",
               "channel_type" => "mattermost",
               "provider" => "mattermost",
               "retrieval_channel_id" => "unknown"
             }
    end

    test "maps every media item to a ready lazy Record" do
      incoming = %ChatIncoming{
        text: "see attachments",
        external_room_id: "room-media",
        external_message_id: "message-1",
        media: [
          %Media{
            kind: :image,
            filename: "photo.png",
            media_type: "image/png",
            size_bytes: 4,
            metadata: %{file_id: "file-1"}
          },
          %Media{
            kind: :file,
            filename: "notes.pdf",
            media_type: "application/pdf",
            size_bytes: 8,
            metadata: %{"id" => "file-2"}
          }
        ]
      }

      msg =
        JidoChatBridge.to_internal(incoming, %{provider: :mattermost, id: "channel-config-1"})

      assert [image, document] = msg.attachments

      assert %Record{
               id: "file-1",
               kind: :file,
               name: "photo.png",
               mime_type: "image/png",
               size: 4,
               content: nil,
               materialization_handle: handle
             } = image

      assert is_binary(handle)

      assert Map.delete(image.attributes, "materialization_source") == %{
               "channel_config_id" => "channel-config-1",
               "media_kind" => "image",
               "provider" => "mattermost",
               "source_channel_id" => "room-media",
               "source_id" => "file-1",
               "source_message_id" => "message-1",
               "source_type" => "communication_media"
             }

      assert {:ok, %{locator: locator}} = Handle.verify(handle)

      assert image.attributes["materialization_source"] == %{
               "version" => 1,
               "type" => "communication_media",
               "locator" => locator
             }

      assert document.id == "file-2"
      assert is_binary(document.materialization_handle)
    end

    test "uses empty attachments for non-list media" do
      incoming = %ChatIncoming{text: "no media", external_room_id: "room", media: nil}
      assert %{attachments: []} = JidoChatBridge.to_internal(incoming, :mattermost)
    end

    test "uses fallback media identity without channel configuration" do
      incoming = %ChatIncoming{
        text: "fallback",
        external_room_id: "room",
        external_message_id: nil,
        media: [%Media{kind: :file, filename: nil, media_type: "text/plain"}]
      }

      assert [%Record{id: "message:media:1", name: "attachment-1", attributes: attrs}] =
               JidoChatBridge.to_internal(incoming, %{provider: :mattermost})
               |> Map.get(:attachments)

      assert attrs["provider"] == "mattermost"
      refute Map.has_key?(attrs, "channel_config_id")
      refute Map.has_key?(attrs, "source_message_id")
    end
  end

  describe "incoming media materialization integration" do
    test "materializes a media attachment using the handle generated from the incoming message" do
      # Jido.Exec runs the action in a child process; observe the network boundary here.
      Process.register(self(), :bridge_test_observer)
      original_channels = Application.fetch_env(:zaq, :channels)

      on_exit(fn ->
        case original_channels do
          {:ok, channels} -> Application.put_env(:zaq, :channels, channels)
          :error -> Application.delete_env(:zaq, :channels)
        end
      end)

      channels = Application.get_env(:zaq, :channels, %{})

      mattermost =
        channels
        |> Map.get(:mattermost, %{})
        |> Map.merge(%{bridge: JidoChatBridge, adapter: FetchMediaAdapter})

      Application.put_env(:zaq, :channels, Map.put(channels, :mattermost, mattermost))

      config =
        insert_channel_config(%{
          provider: "mattermost",
          url: "https://mattermost.example",
          token: "secret"
        })

      incoming = %ChatIncoming{
        text: "Please inspect this image",
        external_room_id: "room-123",
        external_thread_id: nil,
        external_message_id: "message-456",
        author: %Author{user_id: "author-789", user_name: "alice"},
        media: [
          %Media{
            kind: :image,
            filename: "diagram.png",
            media_type: "image/png",
            size_bytes: 4,
            metadata: %{file_id: "file-abc"}
          }
        ],
        metadata: %{}
      }

      internal = JidoChatBridge.to_internal(incoming, %{provider: :mattermost, id: config.id})

      assert [attachment] = internal.attachments

      assert %Record{
               id: "file-abc",
               name: "diagram.png",
               mime_type: "image/png",
               size: 4,
               content: nil
             } = attachment

      assert is_binary(attachment.materialization_handle)
      refute_received {:fetch_media, _, _}

      assert Map.delete(attachment.attributes, "materialization_source") == %{
               "provider" => "mattermost",
               "source_id" => "file-abc",
               "channel_config_id" => to_string(config.id),
               "source_author_id" => "author-789",
               "source_channel_id" => "room-123",
               "source_message_id" => "message-456",
               "media_kind" => "image",
               "source_type" => "communication_media"
             }

      assert {:ok, %{type: "communication_media", locator: locator}} =
               Handle.verify(attachment.materialization_handle)

      assert attachment.attributes["materialization_source"]["locator"] == locator

      assert locator["provider"] == "mattermost"
      assert locator["reference"] == "file-abc"
      assert locator["channel_config_id"] == to_string(config.id)
      assert locator["source_author_id"] == "author-789"
      assert locator["source_channel_id"] == "room-123"
      assert locator["source_message_id"] == "message-456"
      assert locator["name"] == "diagram.png"
      assert locator["mime_type"] == "image/png"
      assert locator["size"] == 4
      assert locator["media_kind"] == "image"

      assert {:ok, %{record: materialized}} =
               Jido.Exec.run(
                 DownloadDocument,
                 %{materialization_handle: attachment.materialization_handle},
                 %{actor: %{id: "author-789"}, node_router: RealAllActionsNodeRouter}
               )

      assert_received {:fetch_media, "file-abc", opts}
      assert opts[:url] == "https://mattermost.example"
      assert opts[:token] == "secret"

      assert %Record{
               id: "file-abc",
               name: "diagram.png",
               mime_type: "image/png",
               size: 4,
               content: <<0, 1, 2, 3>>
             } = materialized

      assert materialized.attributes["provider"] == "mattermost"
      assert materialized.attributes["source_id"] == "file-abc"
      assert materialized.attributes["source_type"] == "communication_media"
    end
  end

  describe "communication media materialization" do
    test "uses the JidoChat adapter fetch_media abstraction" do
      put_fetch_media_adapter(FetchMediaAdapter)

      request = %{
        "provider" => "mattermost",
        "reference" => "file-1",
        "name" => "photo.png",
        "mime_type" => "image/png",
        "size" => 4,
        "media_kind" => "image"
      }

      config = %{provider: "mattermost"}

      details = %{
        url: "https://mattermost.example",
        token: "secret",
        config: MediaMaterializationConfig
      }

      on_exit(fn -> Process.delete(:fetch_media_result) end)

      assert {:ok, %{record: %Record{content: <<0, 1, 2, 3>>, mime_type: "image/png"}}} =
               JidoChatBridge.materialize_record(config, request, details)

      assert_received {:fetch_media, "file-1", opts}
      assert opts[:url] == "https://mattermost.example"
      assert opts[:token] == "secret"
    end

    test "rejects malformed adapter results" do
      put_fetch_media_adapter(FetchMediaResultAdapter)

      request = %{
        "reference" => "file-1",
        "name" => "x.txt",
        "mime_type" => "text/plain",
        "size" => 1
      }

      config = %{provider: "mattermost"}

      details = %{
        url: "https://mattermost.example",
        token: "secret",
        config: MediaMaterializationConfig
      }

      for result <- [{:ok, %{}}, {:error, :download_failed}, false] do
        Process.put(:fetch_media_result, result)

        expected =
          case result do
            {:ok, %{}} -> {:error, :invalid_media_content}
            {:error, _} = error -> error
            false -> {:error, :invalid_media_reference}
          end

        assert expected == JidoChatBridge.materialize_record(config, request, details)
      end

      Process.delete(:fetch_media_result)
    end

    test "rejects invalid media request shapes" do
      assert {:error, :invalid_media_request} = JidoChatBridge.materialize_record([], %{}, %{})
      assert {:error, :invalid_media_request} = JidoChatBridge.materialize_record(%{}, [], %{})
      assert {:error, :invalid_media_request} = JidoChatBridge.materialize_record(%{}, %{}, [])
    end

    test "enforces configured media size before calling adapter" do
      put_fetch_media_adapter(FetchMediaResultAdapter)
      put_fetch_media_limit(2)

      config = %{provider: "mattermost"}
      details = %{url: "url", token: "token", config: MediaMaterializationConfig}

      assert {:error, :media_too_large} =
               JidoChatBridge.materialize_record(
                 config,
                 %{"reference" => "x", "size" => 3},
                 details
               )

      assert {:error, :unknown_media_size} =
               JidoChatBridge.materialize_record(config, %{"reference" => "x"}, details)

      assert {:error, :unknown_media_size} =
               JidoChatBridge.materialize_record(
                 config,
                 %{"reference" => "x", "size" => "3"},
                 details
               )

      refute_received {:fetch_media_result, _, _}
    end

    test "uses default limit and filters adapter options" do
      put_fetch_media_adapter(FetchMediaResultAdapter)
      put_fetch_media_limit(0)

      assert {:ok, %{record: %Record{content: <<0, 1, 2, 3>>}}} =
               JidoChatBridge.materialize_record(
                 %{provider: "mattermost"},
                 %{"reference" => "x", "size" => 4},
                 %{"ignored" => "x", url: "url", token: nil, config: MediaMaterializationConfig}
               )

      assert_received {:fetch_media_result, "x", opts}
      assert opts == [url: "url"]
    end
  end

  # ── resolve_roles/1 ───────────────────────────────────────────────────

  describe "resolve_roles/1" do
    test "returns {:ok, nil} when author_name is nil" do
      assert {:ok, nil} == JidoChatBridge.resolve_roles(%{author_name: nil})
    end

    test "returns {:ok, role_ids} for known user" do
      assert {:ok, ["role1", "role2"]} == JidoChatBridge.resolve_roles(%{author_name: "alice"})
    end

    test "returns {:ok, nil} for unknown user" do
      assert {:ok, nil} == JidoChatBridge.resolve_roles(%{author_name: "unknown"})
    end
  end

  # ── handle_from_listener/3 ────────────────────────────────────────────

  describe "handle_from_listener/3" do
    @config %{url: "https://mm.example.com", token: "tok", bot_name: "zaq", bot_user_id: "bot-1"}

    test "historical replies do not notify waiting reply hooks" do
      incoming = %ChatIncoming{
        text: "Old reply",
        external_room_id: "chan-1",
        external_thread_id: "root-post-id",
        external_message_id: "historical-reply",
        author: %Author{user_id: "sme-1", user_name: "alice"},
        metadata: %{history: true}
      }

      assert :ok = JidoChatBridge.handle_from_listener(@config, incoming, [])
      refute_received {:reply_received, _}
      refute_received {:pipeline_run, _, _}
    end

    test "thread reply dispatches :reply_received hook and returns :ok" do
      incoming = %ChatIncoming{
        text: "The answer is 42",
        external_room_id: "chan-1",
        external_thread_id: "root-post-id",
        external_message_id: "reply-post-id",
        author: %Author{user_id: "sme-1", user_name: "alice"},
        metadata: %{}
      }

      assert :ok = JidoChatBridge.handle_from_listener(@config, incoming, [])

      assert_received {:reply_received,
                       %{root_id: "root-post-id", user_id: "sme-1", message: "The answer is 42"}}
    end

    test "non-reply message runs the pipeline through NodeRouter path" do
      incoming = %ChatIncoming{
        text: "What is the capital of France?",
        external_room_id: "chan-1",
        external_thread_id: nil,
        external_message_id: "msg-1",
        author: %Author{user_id: "u1", user_name: "alice"},
        metadata: %{}
      }

      assert :ok = JidoChatBridge.handle_from_listener(@config, incoming, [])
      assert_received {:pipeline_run, "What is the capital of France?", _opts}
      refute_received {:router_deliver, _}
    end

    test "non-reply message with empty external_thread_id runs the pipeline" do
      incoming = %ChatIncoming{
        text: "Another question",
        external_room_id: "chan-1",
        external_thread_id: "",
        external_message_id: "msg-2",
        author: %Author{user_id: "u1", user_name: "alice"},
        metadata: %{}
      }

      JidoChatBridge.handle_from_listener(@config, incoming, [])
      assert_received {:pipeline_run, "Another question", _opts}
    end

    test "non-reply message treats nil pipeline result as :ok" do
      Application.put_env(:zaq, :chat_bridge_node_router_module, NilPipeline)

      on_exit(fn ->
        Application.put_env(:zaq, :chat_bridge_node_router_module, StubNodeRouter)
      end)

      incoming = %ChatIncoming{
        text: "Nil result question",
        external_room_id: "chan-1",
        external_thread_id: nil,
        external_message_id: "msg-nil",
        author: %Author{user_id: "u1", user_name: "alice"},
        metadata: %{}
      }

      assert :ok = JidoChatBridge.handle_from_listener(@config, incoming, [])
      refute_received {:router_deliver, _}
    end

    test "non-reply message accepts {:ok, _} pipeline result" do
      Application.put_env(:zaq, :chat_bridge_node_router_module, OkTuplePipeline)

      on_exit(fn ->
        Application.put_env(:zaq, :chat_bridge_node_router_module, StubNodeRouter)
      end)

      incoming = %ChatIncoming{
        text: "ok tuple result",
        external_room_id: "chan-1",
        external_thread_id: nil,
        external_message_id: "msg-ok-tuple",
        author: %Author{user_id: "u1", user_name: "alice"},
        metadata: %{}
      }

      assert :ok = JidoChatBridge.handle_from_listener(@config, incoming, [])
    end

    test "non-reply message emits failed telemetry/log for pipeline errors and invalid responses" do
      incoming = %ChatIncoming{
        text: "failing question",
        external_room_id: "chan-1",
        external_thread_id: nil,
        external_message_id: "msg-fail",
        author: %Author{user_id: "u1", user_name: "alice"},
        metadata: %{}
      }

      test_pid = self()

      :telemetry.attach_many(
        "jido-chat-bridge-failed-telemetry",
        [[:zaq, :chat_bridge, :message, :failed]],
        fn event, _measurements, metadata, _config ->
          send(test_pid, {:failed_telemetry, event, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach("jido-chat-bridge-failed-telemetry") end)

      Application.put_env(:zaq, :chat_bridge_node_router_module, ErrorTuplePipeline)

      error_log =
        capture_log(fn ->
          assert {:error, :pipeline_failed} =
                   JidoChatBridge.handle_from_listener(@config, incoming, [])
        end)

      assert_received {:failed_telemetry, [:zaq, :chat_bridge, :message, :failed], metadata}
      assert metadata.provider == :mattermost
      assert error_log =~ "Failed to process message"
      assert error_log =~ "channel=chan-1"

      Application.put_env(:zaq, :chat_bridge_node_router_module, InvalidPipeline)

      invalid_log =
        capture_log(fn ->
          assert {:error, {:unexpected_response, :unexpected}} =
                   JidoChatBridge.handle_from_listener(@config, incoming, [])
        end)

      assert_received {:failed_telemetry, [:zaq, :chat_bridge, :message, :failed], invalid_meta}
      assert invalid_meta.provider == :mattermost
      assert invalid_log =~ "Failed to process message"

      Application.put_env(:zaq, :chat_bridge_node_router_module, StubNodeRouter)
    end

    test "thread reply does NOT run the pipeline" do
      incoming = %ChatIncoming{
        text: "SME reply",
        external_room_id: "chan-1",
        external_thread_id: "root-post-id",
        external_message_id: "reply-1",
        author: %Author{user_id: "sme-1", user_name: "alice"},
        metadata: %{}
      }

      JidoChatBridge.handle_from_listener(@config, incoming, [])

      refute_received {:pipeline_run, _, _}
    end

    test "does not depend on Router override for delivery orchestration" do
      Application.put_env(:zaq, :chat_bridge_router_module, FailingRouter)

      on_exit(fn ->
        Application.put_env(:zaq, :chat_bridge_router_module, StubRouter)
      end)

      incoming = %ChatIncoming{
        text: "question",
        external_room_id: "room1",
        external_thread_id: nil,
        external_message_id: "msg1",
        author: %Author{user_id: "u1", user_name: "alice"},
        metadata: %{}
      }

      assert :ok = JidoChatBridge.handle_from_listener(@config, incoming, [])
    end

    test "mcp timeout inside ask/3 fails gracefully and next message recovers" do
      {mcp_child_spec, mcp_endpoint} = mcp_timeout_server(self())
      start_supervised!(mcp_child_spec)

      Application.put_env(:zaq, :chat_bridge_router_module, StubRouter)
      Application.put_env(:zaq, :chat_bridge_node_router_module, RealRunPipelineNodeRouter)

      {child_spec, endpoint} =
        OpenAIStub.server(
          fn conn, body ->
            payload = Jason.decode!(body)

            if body =~ "hello after timeout" do
              {200, streamed_reply(conn.request_path, "recovered", "gpt-4.1-mini")}
            else
              has_tool_output =
                body =~ "function_call_output" or
                  Enum.any?(
                    Map.get(payload, "input", []),
                    &match?(%{"type" => "function_call_output"}, &1)
                  )

              tool_name =
                payload
                |> Map.get("tools", [])
                |> then(fn tools ->
                  Enum.find_value(tools, fn tool ->
                    name = Map.get(tool, "name") || get_in(tool, ["function", "name"])
                    if is_binary(name) and String.starts_with?(name, "mcp__"), do: name
                  end) ||
                    Enum.find_value(tools, fn tool ->
                      name = Map.get(tool, "name") || get_in(tool, ["function", "name"])
                      if is_binary(name), do: name
                    end)
                end)

              if has_tool_output do
                {200, streamed_reply(conn.request_path, "final", "gpt-4.1-mini")}
              else
                {200,
                 tool_call_reply(
                   conn.request_path,
                   tool_name || "mcp__slow_tool",
                   "{}",
                   "gpt-4.1-mini"
                 )}
              end
            end
          end,
          self()
        )

      start_supervised!(child_spec)

      credential =
        SystemConfigFixtures.ai_credential_fixture(%{
          name: "Bridge MCP Timeout Credential #{System.unique_integer([:positive, :monotonic])}",
          provider: "openai",
          endpoint: endpoint,
          api_key: "test-key"
        })

      {:ok, mcp_endpoint_record} =
        MCP.create_mcp_endpoint(%{
          name: "Bridge Timeout MCP #{System.unique_integer([:positive])}",
          type: "remote",
          status: "enabled",
          timeout_ms: 120,
          url: mcp_endpoint <> "/mcp"
        })

      {:ok, configured_agent} =
        Zaq.Agent.create_agent(%{
          name: "Bridge MCP Timeout Agent #{System.unique_integer([:positive])}",
          description: "",
          job: "Use tools when relevant.",
          model: "gpt-4.1-mini",
          credential_id: credential.id,
          strategy: "react",
          enabled_tool_keys: [],
          enabled_mcp_endpoint_ids: [mcp_endpoint_record.id],
          conversation_enabled: true,
          active: true,
          advanced_options: %{"stream" => false}
        })

      on_exit(fn ->
        _ = ServerManager.stop_server(configured_agent)
      end)

      config =
        insert_channel_config(%{
          provider: "mattermost"
        })
        |> Map.put(:provider, :mattermost)

      insert_provider_routing_rule(config, configured_agent)

      incoming = %ChatIncoming{
        text: "trigger mcp timeout",
        external_room_id: "room-mcp-timeout",
        external_thread_id: nil,
        external_message_id: "msg-timeout-#{System.unique_integer([:positive, :monotonic])}",
        author: %Author{user_id: "u-timeout", user_name: "alice"},
        metadata: %{}
      }

      assert :ok = JidoChatBridge.handle_from_listener(config, incoming, [])

      recovery_incoming = %ChatIncoming{
        incoming
        | text: "hello after timeout",
          external_message_id: "msg-ok-#{System.unique_integer([:positive, :monotonic])}"
      }

      assert :ok = JidoChatBridge.handle_from_listener(config, recovery_incoming, [])
    end

    test "persists full tool_calls metadata after a tool-call pipeline run" do
      {mcp_child_spec, mcp_endpoint} = mcp_server(self(), timeout_ms: 0, tool_name: "lookup_tool")
      start_supervised!(mcp_child_spec)

      Application.put_env(:zaq, :chat_bridge_router_module, StubRouter)
      Application.put_env(:zaq, :chat_bridge_conversations_module, Zaq.Engine.Conversations)
      Application.put_env(:zaq, :chat_bridge_node_router_module, RealAllActionsNodeRouter)
      Application.delete_env(:zaq, :pipeline_hooks_module)

      {child_spec, endpoint} =
        OpenAIStub.server(
          fn conn, body ->
            payload = Jason.decode!(body)

            tool_name =
              payload
              |> Map.get("tools", [])
              |> Enum.find_value(fn tool ->
                name = Map.get(tool, "name") || get_in(tool, ["function", "name"])
                if is_binary(name), do: name
              end)

            has_tool_output =
              body =~ "function_call_output" or
                Enum.any?(
                  Map.get(payload, "input", []),
                  &match?(%{"type" => "function_call_output"}, &1)
                )

            if has_tool_output do
              {200, streamed_reply(conn.request_path, "final answer", "gpt-4.1-mini")}
            else
              {200,
               tool_call_reply(
                 conn.request_path,
                 tool_name || "lookup_tool",
                 ~s({"query":"zaq telemetry"}),
                 "gpt-4.1-mini"
               )}
            end
          end,
          self()
        )

      start_supervised!(child_spec)

      credential =
        SystemConfigFixtures.ai_credential_fixture(%{
          name:
            "Bridge Tool Persist Credential #{System.unique_integer([:positive, :monotonic])}",
          provider: "openai",
          endpoint: endpoint,
          api_key: "test-key"
        })

      {:ok, mcp_endpoint_record} =
        MCP.create_mcp_endpoint(%{
          name: "Bridge Persist MCP #{System.unique_integer([:positive])}",
          type: "remote",
          status: "enabled",
          timeout_ms: 500,
          url: mcp_endpoint <> "/mcp"
        })

      {:ok, configured_agent} =
        Zaq.Agent.create_agent(%{
          name: "Bridge Persist Tool Agent #{System.unique_integer([:positive])}",
          description: "",
          job: "Use tools when relevant.",
          model: "gpt-4.1-mini",
          credential_id: credential.id,
          strategy: "react",
          enabled_tool_keys: [],
          enabled_mcp_endpoint_ids: [mcp_endpoint_record.id],
          conversation_enabled: true,
          active: true,
          advanced_options: %{"stream" => false}
        })

      on_exit(fn ->
        _ = ServerManager.stop_server(configured_agent)
      end)

      config =
        insert_channel_config(%{
          provider: "mattermost"
        })
        |> Map.put(:provider, :mattermost)

      insert_provider_routing_rule(config, configured_agent)

      channel_id = "room-tool-persist-#{System.unique_integer([:positive])}"
      message_id = "msg-tool-persist-#{System.unique_integer([:positive, :monotonic])}"

      incoming =
        ChatIncoming.new(%{
          text: "run tool and persist",
          external_room_id: channel_id,
          external_thread_id: nil,
          external_message_id: message_id,
          author: Author.new(%{user_id: "u-persist", user_name: "alice"}),
          metadata: %{}
        })

      assert :ok = JidoChatBridge.handle_from_listener(config, incoming, [])

      assert_receive {:openai_request, "POST", _path1, "", body1}, 5_000
      refute String.contains?(body1, "function_call_output")

      assert_receive {:mcp_request, "tools/call", _tool_payload}, 1_000

      assert_receive {:openai_request, "POST", _path2, "", body2}, 5_000

      payload2 = Jason.decode!(body2)

      assert Enum.any?(
               Map.get(payload2, "input", []),
               &match?(%{"type" => "function_call_output"}, &1)
             )

      assistant_message =
        eventually_value(fn ->
          Conversations.list_conversations(channel_type: "mattermost")
          |> Enum.find(&(&1.channel_user_id == "u-persist"))
          |> case do
            nil ->
              nil

            conv ->
              conv
              |> Conversations.list_messages()
              |> Enum.filter(&(&1.role == "assistant"))
              |> List.last()
          end
        end)

      assert assistant_message
      refute Map.has_key?(assistant_message.metadata, "tool_calls")
      assert is_list(assistant_message.trace)
      refute assistant_message.trace == []

      first_call = Enum.find(assistant_message.trace, &(Map.get(&1, "type") == "tool_call"))
      assert first_call
      assert String.contains?(first_call["name"], "lookup_tool")
      assert first_call["status"] in ["completed", "ok", "error"]
    end

    test "persists tool call trace when incoming external_message_id is integer" do
      {mcp_child_spec, mcp_endpoint} = mcp_server(self(), timeout_ms: 0, tool_name: "lookup_tool")
      start_supervised!(mcp_child_spec)

      Application.put_env(:zaq, :chat_bridge_router_module, StubRouter)
      Application.put_env(:zaq, :chat_bridge_conversations_module, Zaq.Engine.Conversations)
      Application.put_env(:zaq, :chat_bridge_node_router_module, RealAllActionsNodeRouter)
      Application.delete_env(:zaq, :pipeline_hooks_module)

      {child_spec, endpoint} =
        OpenAIStub.server(
          fn conn, body ->
            payload = Jason.decode!(body)

            tool_name =
              payload
              |> Map.get("tools", [])
              |> Enum.find_value(fn tool ->
                name = Map.get(tool, "name") || get_in(tool, ["function", "name"])
                if is_binary(name), do: name
              end)

            has_tool_output =
              body =~ "function_call_output" or
                Enum.any?(
                  Map.get(payload, "input", []),
                  &match?(%{"type" => "function_call_output"}, &1)
                )

            if has_tool_output do
              {200, streamed_reply(conn.request_path, "final answer", "gpt-4.1-mini")}
            else
              {200,
               tool_call_reply(
                 conn.request_path,
                 tool_name || "lookup_tool",
                 ~s({"query":"zaq telemetry"}),
                 "gpt-4.1-mini"
               )}
            end
          end,
          self()
        )

      start_supervised!(child_spec)

      credential =
        SystemConfigFixtures.ai_credential_fixture(%{
          name:
            "Bridge Tool Persist Integer Credential #{System.unique_integer([:positive, :monotonic])}",
          provider: "openai",
          endpoint: endpoint,
          api_key: "test-key"
        })

      {:ok, mcp_endpoint_record} =
        MCP.create_mcp_endpoint(%{
          name: "Bridge Persist Integer MCP #{System.unique_integer([:positive])}",
          type: "remote",
          status: "enabled",
          timeout_ms: 500,
          url: mcp_endpoint <> "/mcp"
        })

      {:ok, configured_agent} =
        Zaq.Agent.create_agent(%{
          name: "Bridge Persist Integer Tool Agent #{System.unique_integer([:positive])}",
          description: "",
          job: "Use tools when relevant.",
          model: "gpt-4.1-mini",
          credential_id: credential.id,
          strategy: "react",
          enabled_tool_keys: [],
          enabled_mcp_endpoint_ids: [mcp_endpoint_record.id],
          conversation_enabled: true,
          active: true,
          advanced_options: %{"stream" => false}
        })

      on_exit(fn ->
        _ = ServerManager.stop_server(configured_agent)
      end)

      config =
        insert_channel_config(%{
          provider: "mattermost"
        })
        |> Map.put(:provider, :mattermost)

      insert_provider_routing_rule(config, configured_agent)

      channel_id = "room-tool-persist-int-#{System.unique_integer([:positive])}"

      incoming =
        ChatIncoming.new(%{
          text: "run tool and persist int",
          external_room_id: channel_id,
          external_thread_id: nil,
          external_message_id: 52,
          author: Author.new(%{user_id: "u-persist-int", user_name: "alice"}),
          metadata: %{"request_id" => ""}
        })

      assert :ok = JidoChatBridge.handle_from_listener(config, incoming, [])

      assert_receive {:openai_request, "POST", _path1, "", _body1}, 5_000
      assert_receive {:mcp_request, "tools/call", _tool_payload}, 1_000
      assert_receive {:openai_request, "POST", _path2, "", body2}, 5_000

      payload2 = Jason.decode!(body2)

      assert Enum.any?(
               Map.get(payload2, "input", []),
               &match?(%{"type" => "function_call_output"}, &1)
             )

      assistant_message =
        eventually_value(fn ->
          Conversations.list_conversations(channel_type: "mattermost")
          |> Enum.find(&(&1.channel_user_id == "u-persist-int"))
          |> case do
            nil ->
              nil

            conv ->
              conv
              |> Conversations.list_messages()
              |> Enum.filter(&(&1.role == "assistant"))
              |> List.last()
          end
        end)

      assert assistant_message
      refute Map.has_key?(assistant_message.metadata, "tool_calls")
      assert is_list(assistant_message.trace)
      refute assistant_message.trace == []
    end

    test "uses NodeRouter dispatch path when bridge modules are defaults" do
      Application.put_env(:zaq, :chat_bridge_router_module, StubRouter)
      Application.put_env(:zaq, :chat_bridge_conversations_module, Zaq.Engine.Conversations)
      Application.put_env(:zaq, :chat_bridge_node_router_module, StubNodeRouter)

      incoming = %ChatIncoming{
        text: "node-router",
        external_room_id: "room1",
        external_thread_id: nil,
        external_message_id: "msg1",
        author: %Author{user_id: "u1", user_name: "alice"},
        metadata: %{}
      }

      assert :ok = JidoChatBridge.handle_from_listener(@config, incoming, [])
    end

    test "run_pipeline event carries normalized actor" do
      :ok = Zaq.System.set_global_default_agent_id(insert_configured_agent(true).id)
      Application.put_env(:zaq, :chat_bridge_router_module, StubRouter)
      Application.put_env(:zaq, :chat_bridge_conversations_module, Zaq.Engine.Conversations)
      Application.put_env(:zaq, :chat_bridge_node_router_module, CapturingNodeRouter)

      Application.put_env(
        :zaq,
        :communication_bridge_identity_resolver,
        UnresolvedIdentityResolver
      )

      incoming = %ChatIncoming{
        text: "who am i",
        external_room_id: "room-actor",
        external_thread_id: nil,
        external_message_id: "msg-actor",
        author: %Author{user_id: "u-actor", user_name: "alice"},
        metadata: %{}
      }

      assert :ok = JidoChatBridge.handle_from_listener(@config, incoming, [])
      assert_received {:node_router_run_pipeline_event, event}

      assert event.actor.id == "u-actor"
      assert event.actor.provider == :mattermost
    end

    test "channel assignment wins over provider and global defaults in NodeRouter dispatch" do
      Application.put_env(:zaq, :chat_bridge_router_module, StubRouter)
      Application.put_env(:zaq, :chat_bridge_conversations_module, Zaq.Engine.Conversations)
      Application.put_env(:zaq, :chat_bridge_node_router_module, CapturingNodeRouter)

      on_exit(fn ->
        :ok = Zaq.System.set_global_default_agent_id(nil)
      end)

      channel_agent = insert_configured_agent(true)
      provider_agent = insert_configured_agent(true)
      global_agent = insert_configured_agent(true)

      config =
        insert_channel_config(%{
          provider: "mattermost"
        })

      insert_provider_routing_rule(config, provider_agent)

      retrieval_channel =
        insert_retrieval_channel(config.id,
          channel_id: "room-selected",
          channel_name: "selected",
          team_id: "team-1",
          team_name: "Team"
        )

      insert_channel_routing_rule(retrieval_channel, channel_agent)

      :ok = Zaq.System.set_global_default_agent_id(global_agent.id)

      incoming = %ChatIncoming{
        text: "route me",
        external_room_id: "room-selected",
        external_thread_id: nil,
        external_message_id: "msg-selected",
        author: %Author{user_id: "u1", user_name: "alice"},
        metadata: %{},
        channel_meta: %{adapter_name: :mattermost, is_dm: false}
      }

      assert :ok = JidoChatBridge.handle_from_listener(config, incoming, [])
      assert_received {:node_router_run_pipeline_event, event}

      selected_id = get_in(event.assigns, ["agent_selection", "agent_id"])
      assert selected_id == channel_agent.id
    end

    test "falls back to provider default when channel assignment agent is inactive" do
      Application.put_env(:zaq, :chat_bridge_router_module, StubRouter)
      Application.put_env(:zaq, :chat_bridge_conversations_module, Zaq.Engine.Conversations)
      Application.put_env(:zaq, :chat_bridge_node_router_module, CapturingNodeRouter)

      on_exit(fn ->
        :ok = Zaq.System.set_global_default_agent_id(nil)
      end)

      inactive_channel_agent = insert_configured_agent(false)
      provider_agent = insert_configured_agent(true)

      config =
        insert_channel_config(%{
          provider: "mattermost"
        })

      insert_provider_routing_rule(config, provider_agent)

      retrieval_channel =
        insert_retrieval_channel(config.id,
          channel_id: "room-fallback",
          channel_name: "fallback",
          team_id: "team-1",
          team_name: "Team"
        )

      insert_channel_routing_rule(retrieval_channel, inactive_channel_agent)

      incoming = %ChatIncoming{
        text: "route fallback",
        external_room_id: "room-fallback",
        external_thread_id: nil,
        external_message_id: "msg-fallback",
        author: %Author{user_id: "u1", user_name: "alice"},
        metadata: %{},
        channel_meta: %{adapter_name: :mattermost, is_dm: false}
      }

      assert :ok = JidoChatBridge.handle_from_listener(config, incoming, [])
      assert_received {:node_router_run_pipeline_event, event}

      selected_id = get_in(event.assigns, ["agent_selection", "agent_id"])
      assert selected_id == provider_agent.id
    end

    test "falls back to provider default when channel assignment is conversation-disabled" do
      Application.put_env(:zaq, :chat_bridge_router_module, StubRouter)
      Application.put_env(:zaq, :chat_bridge_conversations_module, Zaq.Engine.Conversations)
      Application.put_env(:zaq, :chat_bridge_node_router_module, CapturingNodeRouter)

      on_exit(fn ->
        :ok = Zaq.System.set_global_default_agent_id(nil)
      end)

      channel_agent = insert_configured_agent(true, false)
      provider_agent = insert_configured_agent(true)

      config =
        insert_channel_config(%{
          provider: "mattermost"
        })

      insert_provider_routing_rule(config, provider_agent)

      retrieval_channel =
        insert_retrieval_channel(config.id,
          channel_id: "room-conv-disabled",
          channel_name: "conv-disabled",
          team_id: "team-1",
          team_name: "Team"
        )

      insert_channel_routing_rule(retrieval_channel, channel_agent)

      incoming = %ChatIncoming{
        text: "route fallback",
        external_room_id: "room-conv-disabled",
        external_thread_id: nil,
        external_message_id: "msg-conv-disabled",
        author: %Author{user_id: "u1", user_name: "alice"},
        metadata: %{},
        channel_meta: %{adapter_name: :mattermost, is_dm: false}
      }

      assert :ok = JidoChatBridge.handle_from_listener(config, incoming, [])
      assert_received {:node_router_run_pipeline_event, event}

      selected_id = get_in(event.assigns, ["agent_selection", "agent_id"])
      assert selected_id == provider_agent.id
    end

    test "routes to none when no explicit or inherited configured agent is available" do
      Application.put_env(:zaq, :chat_bridge_router_module, StubRouter)
      Application.put_env(:zaq, :chat_bridge_conversations_module, Zaq.Engine.Conversations)
      Application.put_env(:zaq, :chat_bridge_node_router_module, CapturingNodeRouter)

      on_exit(fn ->
        :ok = Zaq.System.set_global_default_agent_id(nil)
      end)

      :ok = Zaq.System.set_global_default_agent_id(nil)

      config =
        insert_channel_config(%{
          provider: "mattermost",
          settings: %{}
        })

      incoming = %ChatIncoming{
        text: "route legacy",
        external_room_id: "room-legacy",
        external_thread_id: nil,
        external_message_id: "msg-legacy",
        author: %Author{user_id: "u1", user_name: "alice"},
        metadata: %{},
        channel_meta: %{adapter_name: :mattermost, is_dm: false}
      }

      assert :ok = JidoChatBridge.handle_from_listener(config, incoming, [])
      assert_received {:node_router_fire_event, event}
      assert get_in(event.assigns, ["incoming_message_routing", "source"]) == "no_matching_rule"
      assert get_in(event.assigns, ["incoming_message_routing", "mode"]) == "none"
      refute_received {:node_router_run_pipeline_event, _}
      refute Map.has_key?(event.assigns || %{}, "agent_selection")
    end

    test "channel assignment populates routing context without agent dispatch in Channels" do
      Application.put_env(:zaq, :chat_bridge_router_module, StubRouter)
      Application.put_env(:zaq, :chat_bridge_conversations_module, Zaq.Engine.Conversations)
      Application.put_env(:zaq, :chat_bridge_node_router_module, CapturingNodeRouter)

      on_exit(fn ->
        :ok = Zaq.System.set_global_default_agent_id(nil)
      end)

      config =
        insert_channel_config(%{
          provider: "mattermost"
        })

      retrieval_channel =
        insert_retrieval_channel(config.id,
          channel_id: "room-none",
          channel_name: "No Agent",
          team_id: "team-1",
          team_name: "Team"
        )

      incoming = %ChatIncoming{
        text: "trigger only",
        external_room_id: "room-none",
        external_thread_id: nil,
        external_message_id: "msg-none",
        author: %Author{user_id: "u1", user_name: "alice"},
        metadata: %{},
        channel_meta: %{adapter_name: :mattermost, is_dm: false}
      }

      assert :ok = JidoChatBridge.handle_from_listener(config, incoming, [])
      assert_received {:node_router_route_incoming_event, event}
      assert event.request.content == "trigger only"
      assert event.name == :incoming_message_routing_requested
      assert event.request.routing_context.channel_config_id == config.id
      assert event.request.routing_context.retrieval_channel_id == retrieval_channel.id
      refute Map.has_key?(event.assigns || %{}, "agent_selection")

      assert_received {:node_router_fire_event, routed_event}
      assert routed_event.request.routing_context.channel_config_id == config.id
      assert routed_event.request.routing_context.retrieval_channel_id == retrieval_channel.id
      refute Map.has_key?(routed_event.assigns || %{}, "agent_selection")
      refute_received {:node_router_run_pipeline_event, _}
    end

    test "uses incoming channel adapter when present, even if unsupported" do
      incoming = %ChatIncoming{
        text: "question",
        external_room_id: "room1",
        external_thread_id: nil,
        external_message_id: "msg1",
        author: %Author{user_id: "u1", user_name: "alice"},
        metadata: %{},
        channel_meta: %{adapter_name: :no_such_adapter, is_dm: false}
      }

      assert :ok = JidoChatBridge.handle_from_listener(@config, incoming, [])
      assert_received {:pipeline_run, "question", _opts}
    end

    test "ignores self-authored messages" do
      incoming = %ChatIncoming{
        text: "bot echo",
        external_room_id: "room1",
        external_thread_id: nil,
        external_message_id: "msg1",
        author: %Author{user_id: "bot-1", user_name: "zaq", is_me: true},
        metadata: %{},
        channel_meta: %{adapter_name: :mattermost, is_dm: false}
      }

      assert :ok = JidoChatBridge.handle_from_listener(@config, incoming, [])
      refute_received {:pipeline_run, _, _}
      refute_received {:router_deliver, _}
    end
  end

  describe "outbound event APIs" do
    setup do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: Zaq.Channels.JidoChatBridge,
          adapter: StubAdapterOutbound,
          ingress_mode: :websocket
        }
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      :ok
    end

    test "send_typing/3 delegates to adapter" do
      assert :ok =
               JidoChatBridge.send_typing("mattermost", "chan-1", %{
                 url: "https://mm.example.com",
                 token: "tok"
               })

      assert_received {:start_typing, "chan-1", opts}
      assert opts[:url] == "https://mm.example.com"
      assert opts[:token] == "tok"
    end

    test "add_reaction/5 delegates to adapter" do
      assert :ok =
               JidoChatBridge.add_reaction("mattermost", "chan-1", "msg-1", "+1", %{
                 url: "https://mm.example.com",
                 token: "tok"
               })

      assert_received {:add_reaction, "chan-1", "msg-1", "+1", opts}
      assert opts[:url] == "https://mm.example.com"
      assert opts[:token] == "tok"
    end

    test "remove_reaction/5 includes optional user_id" do
      assert :ok =
               JidoChatBridge.remove_reaction("mattermost", "chan-1", "msg-1", "+1", %{
                 url: "https://mm.example.com",
                 token: "tok",
                 user_id: "u-1"
               })

      assert_received {:remove_reaction, "chan-1", "msg-1", "+1", opts}
      assert opts[:url] == "https://mm.example.com"
      assert opts[:token] == "tok"
      assert opts[:user_id] == "u-1"
    end

    test "remove_reaction/5 omits user_id when absent" do
      assert :ok =
               JidoChatBridge.remove_reaction("mattermost", "chan-1", "msg-1", "+1", %{
                 url: "https://mm.example.com",
                 token: "tok"
               })

      assert_received {:remove_reaction, "chan-1", "msg-1", "+1", opts}
      refute Keyword.has_key?(opts, :user_id)
    end

    test "provider map overloads delegate to string/atom provider API" do
      provider = %{provider: "mattermost"}

      assert :ok =
               JidoChatBridge.send_typing(provider, "chan-1", %{
                 url: "https://mm.example.com",
                 token: "tok"
               })

      assert :ok =
               JidoChatBridge.add_reaction(provider, "chan-1", "msg-1", "+1", %{
                 url: "https://mm.example.com",
                 token: "tok"
               })

      assert :ok =
               JidoChatBridge.remove_reaction(provider, "chan-1", "msg-1", "+1", %{
                 url: "https://mm.example.com",
                 token: "tok"
               })
    end

    test "send_typing/3 returns unsupported for unknown provider" do
      assert {:error, {:unsupported_provider, "slack"}} =
               JidoChatBridge.send_typing("slack", "chan-1", %{
                 url: "https://slack.example.com",
                 token: "tok"
               })
    end

    test "send_typing/3 returns missing_connection_details without url/token" do
      assert {:error, :missing_connection_details} =
               JidoChatBridge.send_typing("mattermost", "chan-1", %{})
    end

    test "add_reaction/5 returns missing_connection_details without url/token" do
      assert {:error, :missing_connection_details} =
               JidoChatBridge.add_reaction("mattermost", "chan-1", "msg-1", "+1", %{})
    end

    test "remove_reaction/5 returns missing_connection_details without url/token" do
      assert {:error, :missing_connection_details} =
               JidoChatBridge.remove_reaction("mattermost", "chan-1", "msg-1", "+1", %{})
    end

    test "send_typing/3 returns unsupported when adapter has no callback" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{bridge: Zaq.Channels.JidoChatBridge, adapter: StubAdapterNoOutboundFns}
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      assert {:error, :unsupported} =
               JidoChatBridge.send_typing("mattermost", "chan-1", %{
                 url: "https://mm.example.com",
                 token: "tok"
               })
    end

    test "add_reaction/5 returns unsupported when adapter has no callback" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{bridge: Zaq.Channels.JidoChatBridge, adapter: StubAdapterNoOutboundFns}
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      assert {:error, :unsupported} =
               JidoChatBridge.add_reaction("mattermost", "chan-1", "msg-1", "+1", %{
                 url: "https://mm.example.com",
                 token: "tok"
               })
    end

    test "remove_reaction/5 returns unsupported when adapter has no callback" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{bridge: Zaq.Channels.JidoChatBridge, adapter: StubAdapterNoOutboundFns}
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      assert {:error, :unsupported} =
               JidoChatBridge.remove_reaction("mattermost", "chan-1", "msg-1", "+1", %{
                 url: "https://mm.example.com",
                 token: "tok"
               })
    end

    test "outbound APIs preserve adapter errors" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{bridge: Zaq.Channels.JidoChatBridge, adapter: StubAdapterOutboundError}
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      assert {:error, :typing_failed} =
               JidoChatBridge.send_typing("mattermost", "chan-1", %{
                 url: "https://mm.example.com",
                 token: "tok"
               })

      assert {:error, :reaction_failed} =
               JidoChatBridge.add_reaction("mattermost", "chan-1", "msg-1", "+1", %{
                 url: "https://mm.example.com",
                 token: "tok"
               })

      assert {:error, :reaction_failed} =
               JidoChatBridge.remove_reaction("mattermost", "chan-1", "msg-1", "+1", %{
                 url: "https://mm.example.com",
                 token: "tok"
               })
    end

    test "outbound APIs normalize unexpected adapter responses" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{bridge: Zaq.Channels.JidoChatBridge, adapter: StubAdapterOutboundUnexpected}
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      assert {:error, {:unexpected_response, :unexpected}} =
               JidoChatBridge.send_typing("mattermost", "chan-1", %{
                 url: "https://mm.example.com",
                 token: "tok"
               })

      assert {:error, {:unexpected_response, :unexpected}} =
               JidoChatBridge.add_reaction("mattermost", "chan-1", "msg-1", "+1", %{
                 url: "https://mm.example.com",
                 token: "tok"
               })

      assert {:error, {:unexpected_response, :unexpected}} =
               JidoChatBridge.remove_reaction("mattermost", "chan-1", "msg-1", "+1", %{
                 url: "https://mm.example.com",
                 token: "tok"
               })
    end

    test "start_runtime/1 and stop_runtime/1 manage config runtime" do
      previous = Application.get_env(:zaq, :channels, %{})

      on_exit(fn ->
        Application.put_env(:zaq, :channels, previous)
      end)

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: Zaq.Channels.JidoChatBridge,
          adapter: StubAdapterOutbound,
          ingress_mode: :webhook
        }
      })

      config = %{
        id: System.unique_integer([:positive]),
        provider: "mattermost",
        url: "https://mm.example.com",
        token: "tok",
        settings: %{"jido_chat" => %{"bot_name" => "zaq", "bot_user_id" => "bot-1"}}
      }

      assert :ok = JidoChatBridge.start_runtime(config)
      assert :ok = JidoChatBridge.stop_runtime(config)
    end

    test "runtime_specs/3 includes ingress defaults and custom ingress settings" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: Zaq.Channels.JidoChatBridge,
          adapter: StubAdapterListenerOpts,
          ingress_mode: :gateway
        }
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      config = %{
        id: System.unique_integer([:positive]),
        provider: "mattermost",
        url: "https://mm.example.com",
        token: "tok",
        settings: %{
          "jido_chat" => %{
            "bot_name" => "zaq",
            "bot_user_id" => "bot-1",
            "ingress" => %{"source" => "nostrum"}
          }
        }
      }

      {_state_spec, listener_specs} =
        JidoChatBridge.runtime_specs(config, "bridge_ingress_test", channel_ids: ["chan-1"])

      assert listener_specs == []
      assert_received {:listener_child_specs_opts, listener_opts}
      assert listener_opts[:ingress] == %{"mode" => "gateway", "source" => "nostrum"}
      assert listener_opts[:sink_opts][:transport] == :gateway
    end

    test "runtime_specs/3 falls back to default ingress when configured ingress is not a map" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: Zaq.Channels.JidoChatBridge,
          adapter: StubAdapterListenerOpts,
          ingress_mode: :polling
        }
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      config = %{
        id: System.unique_integer([:positive]),
        provider: "mattermost",
        url: "https://mm.example.com",
        token: "tok",
        settings: %{
          "jido_chat" => %{
            "bot_name" => "zaq",
            "bot_user_id" => "bot-1",
            "ingress" => "invalid"
          }
        }
      }

      {_state_spec, _listener_specs} =
        JidoChatBridge.runtime_specs(config, "bridge_ingress_fallback_test",
          channel_ids: ["chan-1"]
        )

      assert_received {:listener_child_specs_opts, listener_opts}
      assert listener_opts[:ingress] == %{"mode" => "polling"}
      assert listener_opts[:sink_opts][:transport] == :polling
    end

    test "runtime_specs/3 returns empty listeners when adapter listener specs fail" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{bridge: Zaq.Channels.JidoChatBridge, adapter: StubAdapterListenerError}
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      config = %{
        id: System.unique_integer([:positive]),
        provider: "mattermost",
        url: "https://mm.example.com",
        token: "tok",
        settings: %{"jido_chat" => %{"bot_name" => "zaq", "bot_user_id" => "bot-1"}}
      }

      {_state_spec, listener_specs} =
        JidoChatBridge.runtime_specs(config, "bridge_listener_error_test", [])

      assert listener_specs == []
    end

    test "runtime_specs/3 uses default channel_ids (:all) when none are active" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: Zaq.Channels.JidoChatBridge,
          adapter: StubAdapterListenerOpts,
          ingress_mode: :websocket
        }
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      config = %{
        id: System.unique_integer([:positive]),
        provider: "mattermost",
        url: "https://mm.example.com",
        token: "tok",
        settings: %{"jido_chat" => %{"bot_name" => "zaq", "bot_user_id" => "bot-1"}}
      }

      {_state_spec, _listener_specs} =
        JidoChatBridge.runtime_specs(config, "bridge_default_channels")

      assert_received {:listener_child_specs_opts, listener_opts}
      assert listener_opts[:channel_ids] == :all
    end

    test "runtime_specs/3 supports atom providers when building state specs" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: Zaq.Channels.JidoChatBridge,
          adapter: StubAdapterListenerOpts,
          ingress_mode: :websocket
        }
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      config = %{
        id: System.unique_integer([:positive]),
        provider: :mattermost,
        url: "https://mm.example.com",
        token: "tok",
        settings: %{"jido_chat" => %{"bot_name" => "zaq", "bot_user_id" => "bot-1"}}
      }

      {state_spec, listener_specs} =
        JidoChatBridge.runtime_specs(config, "bridge_atom_provider_test", channel_ids: ["chan-1"])

      assert state_spec.start ==
               {State, :start_link,
                [
                  [
                    bridge_id: "bridge_atom_provider_test",
                    config: config,
                    provider: :mattermost,
                    handler_opts: %{}
                  ]
                ]}

      assert listener_specs == []
      assert_received {:listener_child_specs_opts, listener_opts}
      assert listener_opts[:sink_opts][:transport] == :websocket
    end

    test "runtime_specs/3 returns nil state spec for unsupported providers" do
      previous = Application.get_env(:zaq, :channels, %{})

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      config = %{
        id: System.unique_integer([:positive]),
        provider: "no-such-provider",
        url: "https://mm.example.com",
        token: "tok",
        settings: %{"jido_chat" => %{"bot_name" => "zaq", "bot_user_id" => "bot-1"}}
      }

      {state_spec, listener_specs} = JidoChatBridge.runtime_specs(config, "bridge-unsupported")

      assert state_spec == nil
      assert listener_specs == []
    end
  end

  describe "subscribe_thread_reply/3 and unsubscribe_thread_reply/3" do
    setup do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: Zaq.Channels.JidoChatBridge,
          adapter: StubListenerAdapter,
          ingress_mode: :webhook
        }
      })

      config = %{
        id: System.unique_integer([:positive]),
        provider: "mattermost",
        url: "https://mm.example.com",
        token: "tok",
        settings: %{"jido_chat" => %{"bot_name" => "zaq", "bot_user_id" => "bot-1"}}
      }

      on_exit(fn ->
        Application.put_env(:zaq, :channels, previous)
      end)

      {:ok, config: config}
    end

    test "subscribe_thread_reply/3 starts dedicated thread runtime and subscribes", %{
      config: config
    } do
      assert :ok = JidoChatBridge.subscribe_thread_reply(config, "chan-1", "thread-1")

      bridge_id = "chan-1_thread-1"
      assert {:ok, state_pid} = Supervisor.lookup_state_pid(bridge_id)

      state = :sys.get_state(state_pid)
      key = JidoChatBridge.thread_key(:mattermost, "chan-1", "thread-1")
      assert MapSet.member?(state.chat.subscriptions, key)

      assert :ok = Supervisor.stop_bridge_runtime(config, bridge_id)
    end

    test "unsubscribe_thread_reply/3 stops thread runtime", %{config: config} do
      assert :ok = JidoChatBridge.subscribe_thread_reply(config, "chan-1", "thread-2")

      bridge_id = "chan-1_thread-2"
      assert {:ok, _} = Supervisor.lookup_state_pid(bridge_id)

      assert :ok = JidoChatBridge.unsubscribe_thread_reply(config, "chan-1", "thread-2")
      assert {:error, :not_running} = Supervisor.lookup_runtime(bridge_id)
    end

    test "unsubscribe_thread_reply/3 returns not_running when not subscribed", %{config: config} do
      assert {:error, :not_running} =
               JidoChatBridge.unsubscribe_thread_reply(config, "chan-1", "no-such-thread")
    end
  end

  describe "send_reply/2 and do_send_reply/2" do
    setup do
      previous = Application.get_env(:zaq, :channels, %{})
      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)
      :ok
    end

    test "send_reply/2 returns error when connection details are missing" do
      outgoing = %Outgoing{
        body: "hello",
        channel_id: "chan-1",
        thread_id: nil,
        provider: :mattermost,
        metadata: %{}
      }

      log =
        capture_log(fn ->
          assert {:error, :missing_connection_details} = JidoChatBridge.send_reply(outgoing, %{})
        end)

      assert log =~ "send_reply called without connection details"
    end

    test "send_reply/2 delegates to do_send_reply/2 with connection details" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{bridge: Zaq.Channels.JidoChatBridge, adapter: StubAdapterThreadPost}
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      outgoing = %Outgoing{
        body: "hello",
        channel_id: "chan-1",
        thread_id: nil,
        provider: :mattermost,
        metadata: %{}
      }

      assert {:ok, %{confirmation: :confirmed, action: :created, message_id: "post-123"}} =
               JidoChatBridge.send_reply(outgoing, %{url: "https://mm.example.com", token: "tok"})
    end

    test "do_send_reply/2 returns unsupported_provider for unknown provider" do
      outgoing = %Outgoing{
        body: "hello",
        channel_id: "chan-1",
        thread_id: nil,
        provider: :no_such_provider,
        metadata: %{}
      }

      assert {:error, {:unsupported_provider, :no_such_provider}} =
               JidoChatBridge.do_send_reply(outgoing, %{
                 url: "https://mm.example.com",
                 token: "tok"
               })
    end

    test "do_send_reply/2 dispatches on_reply metadata successfully" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{bridge: Zaq.Channels.JidoChatBridge, adapter: StubAdapterThreadPost}
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      outgoing = %Outgoing{
        body: "hello",
        channel_id: "chan-1",
        thread_id: nil,
        provider: :mattermost,
        metadata: %{
          "on_reply" => %{
            "module" => Atom.to_string(StubOnReplyWorker),
            "args" => %{"conversation_id" => "conv-1"}
          }
        }
      }

      assert {:ok, %{confirmation: :confirmed, action: :created, message_id: "post-123"}} =
               JidoChatBridge.do_send_reply(outgoing, %{
                 url: "https://mm.example.com",
                 token: "tok"
               })
    end

    test "do_send_reply/2 logs warning path when on_reply insert returns error" do
      previous = Application.get_env(:zaq, :channels, %{})
      previous_oban = Application.get_env(:zaq, :chat_bridge_oban_module)

      Application.put_env(:zaq, :channels, %{
        mattermost: %{bridge: Zaq.Channels.JidoChatBridge, adapter: StubAdapterThreadPost}
      })

      Application.put_env(:zaq, :chat_bridge_oban_module, StubObanInsertError)

      on_exit(fn ->
        Application.put_env(:zaq, :channels, previous)

        if previous_oban do
          Application.put_env(:zaq, :chat_bridge_oban_module, previous_oban)
        else
          Application.delete_env(:zaq, :chat_bridge_oban_module)
        end
      end)

      outgoing = %Outgoing{
        body: "hello",
        channel_id: "chan-1",
        thread_id: nil,
        provider: :mattermost,
        metadata: %{
          "on_reply" => %{
            "module" => Atom.to_string(ErrorOnReplyWorker),
            "args" => %{"conversation_id" => "conv-1"}
          }
        }
      }

      log =
        capture_log(fn ->
          assert {:ok, %{confirmation: :confirmed, action: :created, message_id: "post-123"}} =
                   JidoChatBridge.do_send_reply(outgoing, %{
                     url: "https://mm.example.com",
                     token: "tok"
                   })
        end)

      assert log =~ "failed to enqueue on_reply"
    end

    test "do_send_reply/2 rescue path for invalid on_reply module" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{bridge: Zaq.Channels.JidoChatBridge, adapter: StubAdapterThreadPost}
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      outgoing = %Outgoing{
        body: "hello",
        channel_id: "chan-1",
        thread_id: nil,
        provider: :mattermost,
        metadata: %{
          "on_reply" => %{
            "module" => "Elixir.Zaq.NonExistingWorker",
            "args" => %{"conversation_id" => "conv-1"}
          }
        }
      }

      log =
        capture_log(fn ->
          assert {:ok, %{confirmation: :confirmed, action: :created, message_id: "post-123"}} =
                   JidoChatBridge.do_send_reply(outgoing, %{
                     url: "https://mm.example.com",
                     token: "tok"
                   })
        end)

      assert log =~ "on_reply dispatch failed"
    end

    test "do_send_reply/2 returns adapter post errors" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{bridge: Zaq.Channels.JidoChatBridge, adapter: FailingThreadPostAdapter}
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      outgoing = %Outgoing{
        body: "hello",
        channel_id: "chan-1",
        thread_id: "thread-9",
        provider: :mattermost,
        metadata: %{}
      }

      assert {:error, :send_failed} =
               JidoChatBridge.do_send_reply(outgoing, %{
                 url: "https://mm.example.com",
                 token: "tok"
               })
    end

    test "do_send_reply/2 updates existing message when metadata message_id is present" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: Zaq.Channels.JidoChatBridge,
          adapter: StubAdapterThreadPostWithUpdate
        }
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      outgoing = %Outgoing{
        body: "final",
        channel_id: "chan-1",
        thread_id: "thread-9",
        provider: :mattermost,
        metadata: %{message_id: "msg-1", request_id: "req-1"}
      }

      assert {:ok, %{confirmation: :confirmed, action: :updated, message_id: "msg-1"}} =
               JidoChatBridge.do_send_reply(outgoing, %{
                 url: "https://mm.example.com",
                 token: "tok"
               })

      assert_received {:adapter_edit_message, "chan-1", "msg-1", "final", opts}
      assert opts[:url] == "https://mm.example.com"
      assert opts[:token] == "tok"
      refute Keyword.has_key?(opts, :format)
    end

    test "do_send_reply/2 relays canonical format to create flow" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{bridge: Zaq.Channels.JidoChatBridge, adapter: StubAdapterThreadPost}
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      outgoing = %Outgoing{
        body: "<strong>final</strong>",
        channel_id: "chan-1",
        thread_id: "thread-9",
        provider: :mattermost,
        metadata: %{format: :html}
      }

      assert {:ok, %{confirmation: :confirmed, action: :created, message_id: "post-123"}} =
               JidoChatBridge.do_send_reply(outgoing, %{
                 url: "https://mm.example.com",
                 token: "tok"
               })

      assert_received {:adapter_send_message, "chan-1", "<strong>final</strong>", opts}
      assert opts[:format] == :html
    end

    test "do_send_reply/2 relays canonical format to edit flow" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: Zaq.Channels.JidoChatBridge,
          adapter: StubAdapterThreadPostWithUpdate
        }
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      outgoing = %Outgoing{
        body: "final",
        channel_id: "chan-1",
        thread_id: "thread-9",
        provider: :mattermost,
        metadata: %{message_id: "msg-1", request_id: "req-1", format: :plain_text}
      }

      assert {:ok, %{confirmation: :confirmed, action: :updated, message_id: "msg-1"}} =
               JidoChatBridge.do_send_reply(outgoing, %{
                 url: "https://mm.example.com",
                 token: "tok"
               })

      assert_received {:adapter_edit_message, "chan-1", "msg-1", "final", opts}
      assert opts[:format] == :plain_text
    end

    test "do_send_reply/2 returns adapter edit errors" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: Zaq.Channels.JidoChatBridge,
          adapter: StubAdapterThreadPostWithUpdateError
        }
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      outgoing = %Outgoing{
        body: "final",
        channel_id: "chan-1",
        thread_id: "thread-9",
        provider: :mattermost,
        metadata: %{message_id: "msg-1", request_id: "req-1"}
      }

      assert {:error, :edit_failed} =
               JidoChatBridge.do_send_reply(outgoing, %{
                 url: "https://mm.example.com",
                 token: "tok"
               })
    end

    test "do_send_reply/2 treats nil metadata as a create flow" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{bridge: Zaq.Channels.JidoChatBridge, adapter: StubAdapterThreadPost}
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      outgoing = %Outgoing{
        body: "final",
        channel_id: "chan-1",
        thread_id: nil,
        provider: :mattermost,
        metadata: nil
      }

      assert {:ok, %{confirmation: :confirmed, action: :created, message_id: "post-123"}} =
               JidoChatBridge.do_send_reply(outgoing, %{
                 url: "https://mm.example.com",
                 token: "tok"
               })
    end
  end

  describe "capability_snapshot/1" do
    test "connection UI requires linked-device ingress and native authentication regardless of provider name" do
      previous = Application.get_env(:zaq, :channels, %{})
      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      for provider <- [:whatsapp, :mattermost],
          ingress <- [:linked_device, :websocket, :webhook],
          adapter <- [Jido.Chat.WhatsApp.Adapter, StubAdapterCapabilities] do
        Application.put_env(:zaq, :channels, %{
          provider => %{bridge: JidoChatBridge, adapter: adapter, ingress_mode: ingress}
        })

        assert {:ok, %{resolved: resolved}} =
                 JidoChatBridge.capability_snapshot(%{provider: to_string(provider)})

        assert resolved.connection_ui_on_enable ==
                 (ingress == :linked_device and adapter == Jido.Chat.WhatsApp.Adapter)

        assert resolved.authentication_flow ==
                 if(ingress == :linked_device and adapter == Jido.Chat.WhatsApp.Adapter,
                   do: :linked_device,
                   else: :default
                 )
      end
    end

    test "resolves required capabilities and filters absent keys" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: Zaq.Channels.JidoChatBridge,
          adapter: StubAdapterCapabilities,
          ingress_mode: :gateway
        }
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      assert {:ok, %{resolved: resolved}} =
               JidoChatBridge.capability_snapshot(%{provider: "mattermost"})

      # :mode always returns ingress mode string
      assert resolved[:mode] == "gateway"

      # :text is always present in the normalized public jido_chat capabilities.
      assert resolved[:text] == :native

      # Public capabilities are resolved through Jido.Chat.Capabilities.
      assert resolved[:reactions] == :native
      assert resolved[:threads] == :fallback
      assert resolved[:typing] == :native
      assert resolved[:streaming] == :fallback

      # Unsupported adapter statuses are omitted from resolved and reported by Bridge normalization.
      refute Map.has_key?(resolved, :image)

      # :edit_messages is absent when adapter does not support edit_message/4
      refute Map.has_key?(resolved, :edit_messages)
    end

    test "marks edit_messages as supported when adapter exports edit_message/4" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: Zaq.Channels.JidoChatBridge,
          adapter: StubAdapterThreadPostWithUpdate,
          ingress_mode: :gateway
        }
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      assert {:ok, %{resolved: resolved}} =
               JidoChatBridge.capability_snapshot(%{provider: "mattermost"})

      assert resolved[:edit_messages] == true
    end

    test "omits unsupported public capabilities but keeps ZAQ edit_messages drift" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: Zaq.Channels.JidoChatBridge,
          adapter: StubAdapterCapabilitiesBooleans,
          ingress_mode: :gateway
        }
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      assert {:ok, %{resolved: resolved}} =
               JidoChatBridge.capability_snapshot(%{provider: "mattermost"})

      assert resolved[:edit_messages] == true
      refute Map.has_key?(resolved, :file)
    end

    test "maps send_file capability to all media capabilities" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: JidoChatBridge,
          adapter: StubAdapterCapabilitiesMedia,
          ingress_mode: :gateway
        }
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      assert {:ok, %{resolved: resolved}} =
               JidoChatBridge.capability_snapshot(%{provider: "mattermost"})

      assert resolved[:file] == :native
      assert resolved[:image] == :native
      assert resolved[:audio] == :native
      assert resolved[:video] == :native
    end

    test "normalizes list streaming capabilities to fallback" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: JidoChatBridge,
          adapter: StubAdapterCapabilitiesStreaming,
          ingress_mode: :gateway
        }
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      assert {:ok, %{resolved: resolved}} =
               JidoChatBridge.capability_snapshot(%{provider: "mattermost"})

      assert resolved[:streaming] == :fallback
    end

    test "preserves provider-specific edit capability" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: JidoChatBridge,
          adapter: StubAdapterCapabilitiesEdit,
          ingress_mode: :gateway
        }
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      assert {:ok, %{resolved: resolved}} =
               JidoChatBridge.capability_snapshot(%{provider: "mattermost"})

      assert resolved[:edit_messages] == :provider_specific
    end
  end

  describe "upsert_message/3" do
    test "returns noop when adapter does not support updates" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{bridge: Zaq.Channels.JidoChatBridge, adapter: StubAdapterThreadPost}
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      assert {:ok, %{action: :noop, message_id: nil}} =
               JidoChatBridge.upsert_message(
                 %{provider: "mattermost", provider_atom: :mattermost},
                 %{channel_id: "chan-1", body: "partial", request_id: "req-1"},
                 %{url: "https://mm.example.com", token: "tok"}
               )
    end

    test "updates when message_id is present and adapter supports updates" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: Zaq.Channels.JidoChatBridge,
          adapter: StubAdapterThreadPostWithUpdate
        }
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      assert {:ok, %{action: :updated, message_id: "msg-42"}} =
               JidoChatBridge.upsert_message(
                 %{provider: "mattermost", provider_atom: :mattermost},
                 %{
                   channel_id: "chan-1",
                   body: "partial",
                   request_id: "req-1",
                   message_id: "msg-42"
                 },
                 %{url: "https://mm.example.com", token: "tok"}
               )

      assert_received {:adapter_edit_message, "chan-1", "msg-42", "partial", opts}
      refute Keyword.has_key?(opts, :format)
    end

    test "updates when integer message_id is present and adapter supports updates" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: Zaq.Channels.JidoChatBridge,
          adapter: StubAdapterThreadPostWithUpdate
        }
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      assert {:ok, %{action: :updated, message_id: "52"}} =
               JidoChatBridge.upsert_message(
                 %{provider: "mattermost", provider_atom: :mattermost},
                 %{
                   channel_id: "chan-1",
                   body: "partial",
                   request_id: "req-1",
                   message_id: 52
                 },
                 %{url: "https://mm.example.com", token: "tok"}
               )

      assert_received {:adapter_edit_message, "chan-1", 52, "partial", opts}
      refute Keyword.has_key?(opts, :format)
    end

    test "relays canonical format in upsert create flow" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: Zaq.Channels.JidoChatBridge,
          adapter: StubAdapterThreadPostWithUpdate
        }
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      assert {:ok, %{action: :created, message_id: "post-123"}} =
               JidoChatBridge.upsert_message(
                 %{provider: "mattermost", provider_atom: :mattermost},
                 %{channel_id: "chan-1", thread_id: "thread-1", body: "partial", format: :html},
                 %{url: "https://mm.example.com", token: "tok"}
               )

      assert_received {:adapter_send_message, "chan-1", "partial", opts}
      assert opts[:format] == :html
    end

    test "rejects nonbinary create body" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{bridge: JidoChatBridge, adapter: StubAdapterThreadPostWithUpdate}
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      assert {:error, :invalid_postable} =
               JidoChatBridge.upsert_message(
                 %{provider: "mattermost", provider_atom: :mattermost},
                 %{channel_id: "chan-1", thread_id: "thread-1", body: 123, metadata: %{}},
                 %{url: "url", token: "token"}
               )
    end

    test "creates binary body with nonmap metadata without format option" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{bridge: JidoChatBridge, adapter: StubAdapterThreadPostWithUpdate}
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      assert {:ok, %{action: :created, message_id: "post-123"}} =
               JidoChatBridge.upsert_message(
                 %{provider: "mattermost", provider_atom: :mattermost},
                 %{channel_id: "chan-1", thread_id: "thread-1", body: "body", metadata: :invalid},
                 %{url: "url", token: "token"}
               )

      assert_received {:adapter_send_message, "chan-1", "body", opts}
      refute Keyword.has_key?(opts, :format)
    end

    test "relays canonical format in upsert edit flow" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: Zaq.Channels.JidoChatBridge,
          adapter: StubAdapterThreadPostWithUpdate
        }
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      assert {:ok, %{action: :updated, message_id: "msg-42"}} =
               JidoChatBridge.upsert_message(
                 %{provider: "mattermost", provider_atom: :mattermost},
                 %{
                   channel_id: "chan-1",
                   body: "partial",
                   request_id: "req-1",
                   message_id: "msg-42",
                   format: :plain_text
                 },
                 %{url: "https://mm.example.com", token: "tok"}
               )

      assert_received {:adapter_edit_message, "chan-1", "msg-42", "partial", opts}
      assert opts[:format] == :plain_text
    end

    test "returns missing_provider_atom when provider_atom is absent" do
      assert {:error, :missing_provider_atom} =
               JidoChatBridge.upsert_message(
                 %{provider: "mattermost"},
                 %{channel_id: "chan-1", body: "partial"},
                 %{url: "https://mm.example.com", token: "tok"}
               )
    end

    test "returns missing_connection_details when provider_atom present but connection details absent" do
      assert {:error, :missing_connection_details} =
               JidoChatBridge.upsert_message(
                 %{provider: "mattermost", provider_atom: :mattermost},
                 %{channel_id: "chan-1", body: "partial"},
                 %{}
               )
    end

    test "returns missing_connection_details when connection details are incomplete" do
      assert {:error, :missing_connection_details} =
               JidoChatBridge.upsert_message(
                 %{},
                 %{channel_id: "chan-1", body: "partial"},
                 %{}
               )
    end
  end

  describe "adapter and connectivity" do
    test "adapter_for/1 returns adapter for atom and binary providers" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{bridge: Zaq.Channels.JidoChatBridge, adapter: StubAdapterOutbound}
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      assert {:ok, StubAdapterOutbound} = JidoChatBridge.adapter_for(:mattermost)
      assert {:ok, StubAdapterOutbound} = JidoChatBridge.adapter_for("mattermost")
    end

    test "adapter_for/1 returns unsupported_provider for unknown provider" do
      assert {:error, :unsupported_provider} = JidoChatBridge.adapter_for("does-not-exist")
    end

    test "test_connection/2 returns unsupported_provider for unknown provider" do
      config = %{provider: "does-not-exist", url: "https://mm.example.com", token: "tok"}
      assert {:error, :unsupported_provider} = JidoChatBridge.test_connection(config, "chan-1")
    end

    test "test_connection/2 delegates to adapter send_message" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{bridge: Zaq.Channels.JidoChatBridge, adapter: StubAdapterTestConnection}
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      config = %{provider: "mattermost", url: "https://mm.example.com", token: "tok"}

      assert {:ok, :sent} = JidoChatBridge.test_connection(config, "chan-1")
      assert_received {:adapter_send_message, "chan-1", _message, opts}
      assert opts[:url] == "https://mm.example.com"
      assert opts[:token] == "tok"
    end
  end

  describe "from_listener/3 raw payload path" do
    setup do
      Process.register(self(), :bridge_test_observer)

      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: Zaq.Channels.JidoChatBridge,
          adapter: StubListenerAdapter,
          ingress_mode: :webhook
        }
      })

      config = %{
        id: System.unique_integer([:positive]),
        provider: "mattermost",
        url: "https://mm.example.com",
        token: "tok",
        settings: %{"jido_chat" => %{"bot_name" => "zaq", "bot_user_id" => "bot-1"}}
      }

      bridge_id = "mattermost_from_listener_#{System.unique_integer([:positive])}"

      {state_spec, listener_specs} = JidoChatBridge.runtime_specs(config, bridge_id, [])
      assert {:ok, _runtime} = Supervisor.start_runtime(bridge_id, state_spec, listener_specs)

      on_exit(fn ->
        _ = Supervisor.stop_bridge_runtime(config, bridge_id)
        Application.put_env(:zaq, :channels, previous)
        if Process.whereis(:bridge_test_observer), do: Process.unregister(:bridge_test_observer)
      end)

      {:ok, config: config, bridge_id: bridge_id}
    end

    test "new message payload reaches pipeline", %{config: config, bridge_id: bridge_id} do
      assert :ok =
               JidoChatBridge.from_listener(config, %{"type" => "message", "text" => "hello raw"},
                 bridge_id: bridge_id,
                 transport: :webhook
               )

      # Processing is async (Task.start) — use assert_receive with a timeout
      assert_receive {:pipeline_run, "hello raw", _opts}, 1000
    end

    test "thread reply payload triggers reply hook (subscribed thread)", %{
      config: config,
      bridge_id: bridge_id
    } do
      assert {:ok, state_pid} = Supervisor.lookup_state_pid(bridge_id)
      assert :ok = State.subscribe_thread(state_pid, :mattermost, "chan-1", "root-1")

      assert :ok =
               JidoChatBridge.from_listener(
                 config,
                 %{"type" => "thread_reply", "text" => "reply raw", "root_id" => "root-1"},
                 bridge_id: bridge_id,
                 transport: :webhook
               )

      # Processing is async (Task.start) — use assert_receive with a timeout
      assert_receive {:reply_received, %{root_id: "root-1", message: "reply raw"}}, 1000
      refute_received {:pipeline_run, _, _}
    end

    test "reaction payload is silently dropped (async processing, unsupported events are not propagated)",
         %{
           config: config,
           bridge_id: bridge_id
         } do
      # from_listener/3 is fire-and-forget (Task.start) — unsupported events are
      # handled internally and logged; the caller always gets :ok back.
      assert :ok =
               JidoChatBridge.from_listener(config, %{"type" => "reaction"},
                 bridge_id: bridge_id,
                 transport: :webhook
               )

      refute_receive {:pipeline_run, _, _}, 200
    end

    test "from_listener/3 can auto-start runtime via default bridge id", %{config: config} do
      bridge_id = "#{config.provider}_#{config.id}"
      assert {:error, :not_running} = Supervisor.lookup_runtime(bridge_id)

      assert :ok =
               JidoChatBridge.from_listener(
                 config,
                 %{"type" => "message", "text" => "auto-start"},
                 []
               )

      # Wait for the async task to start the runtime and process the message
      assert_receive {:pipeline_run, "auto-start", _opts}, 1000
      assert {:ok, _runtime} = Supervisor.lookup_runtime(bridge_id)

      assert :ok = JidoChatBridge.stop_runtime(config)
    end
  end

  describe "Telegram normalized reply evidence" do
    @describetag :telegram_reply

    test "mention delivery retains the supplied Chat identity" do
      config = telegram_reply_config("other-bot")
      chat = %{telegram_reply_chat(config) | user_name: "runtime_bot"}
      incoming = %{telegram_reply() | text: "@runtime_bot hello", reply_context: nil}

      key =
        JidoChatBridge.thread_key(:telegram, incoming.external_room_id, incoming.external_room_id)

      Chat.process_message(chat, :telegram, key, incoming, [])

      assert_received {:pipeline_run, "@runtime_bot hello", _opts}
      refute_received {:pipeline_run, _, _}
    end

    test "an unaddressed Telegram room message retains passive history capture" do
      Application.put_env(:zaq, :chat_bridge_node_router_module, PassiveCaptureRouter)
      incoming = telegram_reply()
      config = telegram_reply_config("other-bot")

      process_telegram_reply(incoming, config)

      assert_received {:passive_history_event,
                       %Zaq.Event{request: %Incoming{content: "follow-up question"}} = event}

      assert event.opts[:action] == :receive_incoming_message
      refute_received {:passive_history_event, _}
      refute_received {:pipeline_run, _, _}
    end

    test "an exact reply to the configured bot is eligible without a mention" do
      process_telegram_reply(telegram_reply(), telegram_reply_config())

      assert_received {:pipeline_run, "follow-up question", _opts}
      refute_received {:pipeline_run, _, _}
    end

    test "missing or malformed evidence never adds eligibility" do
      incoming = telegram_reply()

      for invalid <- [nil, "", " ", false, :unknown, 1.5, [], %{}, <<255>>] do
        context = %ReplyContext{
          external_message_id: invalid,
          author: %Author{user_id: invalid, user_name: "zaq"}
        }

        process_telegram_reply(
          %{incoming | external_reply_to_id: invalid, reply_context: context},
          telegram_reply_config(invalid)
        )

        process_telegram_reply(incoming, telegram_reply_config(invalid))

        process_telegram_reply(
          %{incoming | external_reply_to_id: invalid},
          telegram_reply_config()
        )

        context = %{incoming.reply_context | external_message_id: invalid}
        process_telegram_reply(%{incoming | reply_context: context}, telegram_reply_config())

        context = %{
          incoming.reply_context
          | author: %{incoming.reply_context.author | user_id: invalid}
        }

        process_telegram_reply(%{incoming | reply_context: context}, telegram_reply_config())
      end

      for context <- [nil, %{}, %ReplyContext{}, %{incoming.reply_context | author: nil}] do
        process_telegram_reply(%{incoming | reply_context: context}, telegram_reply_config())
      end

      refute_received {:pipeline_run, _, _}
    end

    test "human targets, contradictory targets and unquoted raw evidence do not qualify" do
      incoming = telegram_reply()

      for context <- [
            %{incoming.reply_context | external_message_id: "another-target"},
            %{incoming.reply_context | author: %Author{user_id: "human", user_name: "human"}},
            %{incoming.reply_context | author: %Author{user_id: "unknown", user_name: "zaq"}}
          ] do
        process_telegram_reply(%{incoming | reply_context: context}, telegram_reply_config())
      end

      process_telegram_reply(
        %{
          incoming
          | reply_context: nil,
            raw: %{"reply_to_message" => %{"from" => %{"id" => "bot-1"}}}
        },
        telegram_reply_config()
      )

      refute_received {:pipeline_run, _, _}
    end

    test "missing sender and contradictory provider context cannot activate replies" do
      incoming = telegram_reply()

      process_telegram_reply(%{incoming | author: nil}, telegram_reply_config())

      for provider <- [nil, :discord] do
        incoming = %{incoming | channel_meta: %{incoming.channel_meta | adapter_name: provider}}
        process_telegram_reply(incoming, telegram_reply_config())
      end

      process_telegram_reply(incoming, %{telegram_reply_config() | provider: "discord"})

      refute_received {:pipeline_run, _, _}
    end

    property "integer and string representations preserve verified reply eligibility" do
      check all(
              bot_id <- positive_integer(),
              target_id <- integer(),
              string_bot? <- boolean(),
              string_author? <- boolean(),
              string_target? <- boolean(),
              string_context? <- boolean()
            ) do
        incoming = telegram_reply()

        incoming = %{
          incoming
          | external_reply_to_id: if(string_target?, do: to_string(target_id), else: target_id),
            reply_context: %ReplyContext{
              external_message_id: if(string_context?, do: to_string(target_id), else: target_id),
              author: %Author{
                user_id: if(string_author?, do: to_string(bot_id), else: bot_id),
                user_name: "zaq"
              }
            }
        }

        config = telegram_reply_config(if(string_bot?, do: to_string(bot_id), else: bot_id))
        process_telegram_reply(incoming, config)

        assert_received {:pipeline_run, "follow-up question", _opts}
        refute_received {:pipeline_run, _, _}
      end
    end

    property "different targets and different bot identities never qualify" do
      check all(id <- positive_integer(), difference <- positive_integer()) do
        incoming = telegram_reply()
        context = %{incoming.reply_context | external_message_id: id + difference}

        process_telegram_reply(
          %{incoming | external_reply_to_id: id, reply_context: context},
          telegram_reply_config()
        )

        process_telegram_reply(incoming, telegram_reply_config("other-bot-#{id}"))
        refute_received {:pipeline_run, _, _}
      end
    end
  end

  describe "subscribed Mattermost rooms" do
    test "mentions of other users are captured once after the hook" do
      Application.put_env(:zaq, :chat_bridge_node_router_module, PassiveCaptureRouter)
      config = %{telegram_reply_config() | provider: "mattermost"}

      {:ok, incoming} =
        Chat.Adapter.transform_incoming(Chat.Mattermost.Adapter, %{
          "channel_type" => "O",
          "post" => %{
            "channel_id" => "room",
            "id" => "post",
            "user_id" => "alice",
            "message" => "@other help",
            "props" => %{"mentions" => ["other"]}
          }
        })

      assert incoming.was_mentioned
      process_telegram_reply(incoming, config, subscribed: true)
      assert_receive hook
      assert {:reply_received, %{root_id: nil, user_id: "alice"}} = hook
      assert_received {:passive_history_event, event}
      assert event.opts[:action] == :receive_incoming_message
      refute_received {:passive_history_event, _}
      refute_received {:reply_received, _}
    end
  end

  describe "subscribed DM admission" do
    @describetag :subscribed_dm_regression

    test "subscribed Mattermost DMs keep the hook without responding, while ordinary DMs respond" do
      config = %{telegram_reply_config() | provider: "mattermost"}

      incoming = %{
        telegram_reply()
        | external_thread_id: "watched-thread",
          external_reply_to_id: nil,
          reply_context: nil,
          channel_meta: %ChannelMeta{adapter_name: :mattermost, is_dm: true}
      }

      process_telegram_reply(incoming, config, subscribed: true)

      assert_received {:reply_received,
                       %{root_id: "watched-thread", message: "follow-up question"}}

      refute_received {:reply_received, _}
      refute_received {:pipeline_run, _, _}
      refute_received {:router_deliver, _}

      process_telegram_reply(incoming, config)

      assert_received {:pipeline_run, "follow-up question", _opts}
      refute_received {:pipeline_run, _, _}
      refute_received {:reply_received, _}
    end

    test "subscribed Mattermost DMs capture history once after the hook through both ingress paths" do
      Application.put_env(:zaq, :chat_bridge_node_router_module, PassiveCaptureRouter)
      config = %{telegram_reply_config() | provider: "mattermost"}

      incoming = %{
        telegram_reply()
        | external_thread_id: "watched-thread",
          external_reply_to_id: nil,
          reply_context: nil,
          channel_meta: %ChannelMeta{adapter_name: :mattermost, is_dm: true}
      }

      for ingress <- [:registered, :legacy] do
        case ingress do
          :registered -> process_telegram_reply(incoming, config, subscribed: true)
          :legacy -> assert :ok = JidoChatBridge.handle_from_listener(config, incoming, [])
        end

        assert_receive first
        assert {:reply_received, %{root_id: "watched-thread"}} = first
        assert_receive second

        assert {:passive_history_event,
                %Zaq.Event{request: %Incoming{is_dm: true, thread_id: "watched-thread"}} = event} =
                 second

        assert event.opts[:action] == :receive_incoming_message
        refute_received {:reply_received, _}
        refute_received {:passive_history_event, _}
        refute_received {:pipeline_run, _, _}
        refute_received {:router_deliver, _}
      end
    end
  end

  describe "Telegram reply callback integration" do
    @describetag :telegram_reply

    test "listener admits a structured mention only for the addressed connector" do
      incoming = %{
        telegram_reply()
        | text: "Operations Bot, can you help?",
          was_mentioned: false,
          mentions: [%Mention{user_id: "bot-1"}],
          external_reply_to_id: nil,
          reply_context: nil,
          raw: %{"chat" => %{"id" => "group-1", "type" => "supergroup"}},
          channel_meta: %ChannelMeta{
            adapter_name: :telegram,
            external_room_id: "group-1",
            chat_type: :supergroup,
            is_dm: false
          }
      }

      config_a = put_in(telegram_reply_config(), [:settings, "jido_chat", "bot_name"], nil)
      config_b = put_in(config_a, [:settings, "jido_chat", "bot_user_id"], "bot-2")

      assert :ok = JidoChatBridge.handle_from_listener(config_a, incoming, [])
      assert_received {:pipeline_run, "Operations Bot, can you help?", _opts}
      refute_received {:pipeline_run, _, _}

      Application.put_env(:zaq, :chat_bridge_node_router_module, PassiveCaptureRouter)

      assert :ok = JidoChatBridge.handle_from_listener(config_b, incoming, [])

      assert_received {:passive_history_event,
                       %Zaq.Event{
                         request: %Incoming{
                           content: "Operations Bot, can you help?",
                           routing_context: %{conversation_type: :room}
                         }
                       } = event}

      assert event.opts[:action] == :receive_incoming_message
      refute_received {:passive_history_event, _}
      refute_received {:pipeline_run, _, _}
    end

    @tag :telegram_review
    test "another connector matching two independent patterns invokes its pipeline once" do
      config =
        put_in(telegram_reply_config("other-bot"), [:settings, "jido_chat", "message_patterns"], [
          "follow",
          "question"
        ])

      incoming = telegram_reply()

      process_telegram_reply(incoming, config)
      assert_received {:pipeline_run, "follow-up question", _opts}
      refute_received {:pipeline_run, _, _}

      Application.put_env(:zaq, :chat_bridge_node_router_module, ErrorTuplePipeline)

      assert capture_log(fn ->
               assert {:error, :pipeline_failed} =
                        JidoChatBridge.handle_from_listener(config, incoming, [])
             end) =~ "Failed to process message"
    end

    @tag :telegram_review
    test "plain messages also process overlapping patterns once without reply evidence" do
      config =
        put_in(telegram_reply_config(), [:settings, "jido_chat", "message_patterns"], [
          "follow",
          "question"
        ])

      incoming = %{telegram_reply() | external_reply_to_id: nil, reply_context: nil}

      process_telegram_reply(incoming, config)
      assert_received {:pipeline_run, "follow-up question", _opts}
      refute_received {:pipeline_run, _, _}
    end

    @tag :telegram_review
    test "independent patterns must match and preserve their individual regex semantics" do
      for {patterns, expected?} <- [
            {["deployment", "incident"], false},
            {["(?<topic>follow)", "(?<topic>question)"], true}
          ] do
        config =
          put_in(
            telegram_reply_config("other-bot"),
            [:settings, "jido_chat", "message_patterns"],
            patterns
          )

        process_telegram_reply(telegram_reply(), config)

        if expected? do
          assert_received {:pipeline_run, "follow-up question", _opts}
        end

        refute_received {:pipeline_run, _, _}
      end
    end

    @tag :telegram_review
    test "registered admission preserves the supplied Chat mention identity" do
      config = telegram_reply_config("other-bot")

      chat =
        Chat.new(user_name: "receiver", adapters: %{telegram: TelegramAdapter})
        |> JidoChatBridge.register_handlers(config)

      incoming = %{
        telegram_reply()
        | reply_context: nil,
          external_reply_to_id: nil,
          text: "@zaq follow-up question"
      }

      assert {:ok, chat, _} =
               Chat.process_message(chat, :telegram, "telegram:group-1", incoming, [])

      refute_received {:pipeline_run, _, _}

      incoming = %{
        incoming
        | text: "@receiver follow-up question",
          external_message_id: "reply-2"
      }

      assert {:ok, _, _} = Chat.process_message(chat, :telegram, "telegram:group-1", incoming, [])
      assert_received {:pipeline_run, "@receiver follow-up question", _opts}
      refute_received {:pipeline_run, _, _}
    end

    @tag :telegram_review
    test "overlapping patterns preserve mention, DM and subscribed callback priority for both bots" do
      Application.put_env(:zaq, :chat_bridge_node_router_module, Zaq.NodeRouterMock)

      stub(Zaq.NodeRouterMock, :dispatch, fn event ->
        if event.opts[:action] == :receive_incoming_message do
          PassiveCaptureRouter.dispatch(event)
        else
          StubNodeRouter.dispatch(event)
        end
      end)

      for bot_id <- ["bot-1", "other-bot"] do
        config =
          put_in(telegram_reply_config(bot_id), [:settings, "jido_chat", "message_patterns"], [
            "follow",
            "question"
          ])

        for kind <- [:mention, :dm] do
          incoming = telegram_reply()

          incoming = %{
            incoming
            | was_mentioned: kind == :mention,
              channel_meta: %{incoming.channel_meta | is_dm: kind == :dm}
          }

          process_telegram_reply(incoming, config)
          assert_received {:pipeline_run, "follow-up question", _opts}
          refute_received {:pipeline_run, _, _}
        end

        incoming = %{telegram_reply() | external_thread_id: "topic-17", was_mentioned: true}
        process_telegram_reply(incoming, config, subscribed: true)
        assert_receive first
        assert {:reply_received, %{root_id: "topic-17"}} = first

        if bot_id == "bot-1" do
          assert_received {:pipeline_run, "follow-up question", _opts}
        else
          assert_received {:passive_history_event,
                           %{request: %Incoming{message_id: "reply-1", thread_id: "topic-17"}}}
        end

        refute_received {:reply_received, _}
        refute_received {:passive_history_event, _}
        refute_received {:pipeline_run, _, _}
      end
    end

    @tag :telegram_review
    property "additional matching patterns never multiply processing for either receiving bot" do
      check all(
              extra_patterns <-
                list_of(member_of(["follow", "question", "^follow", "nomatch"]), max_length: 8),
              bot_id <- member_of(["bot-1", "other-bot"]),
              mentioned? <- boolean()
            ) do
        config =
          put_in(telegram_reply_config(bot_id), [:settings, "jido_chat", "message_patterns"], [
            "follow" | extra_patterns
          ])

        incoming = %{telegram_reply() | was_mentioned: mentioned?}
        process_telegram_reply(incoming, config)

        assert_received {:pipeline_run, "follow-up question", _opts}
        refute_received {:pipeline_run, _, _}
      end
    end

    @tag :telegram_review
    test "legacy normalized Telegram admission preserves direct processing failures" do
      Application.put_env(:zaq, :chat_bridge_node_router_module, ErrorTuplePipeline)
      incoming = %{telegram_reply() | was_mentioned: true}

      assert capture_log(fn ->
               assert {:error, :pipeline_failed} =
                        JidoChatBridge.handle_from_listener(telegram_reply_config(), incoming, [])
             end) =~ "Failed to process message"
    end

    @tag :telegram_review
    test "legacy errors and invalid responses propagate through direct and shared incoming routes" do
      config = telegram_reply_config()

      for {pipeline, expected} <- [
            {ErrorTuplePipeline, {:error, :pipeline_failed}},
            {InvalidPipeline, {:error, {:unexpected_response, :unexpected}}}
          ] do
        Application.put_env(:zaq, :chat_bridge_node_router_module, pipeline)

        log =
          capture_log(fn ->
            for topic <- [nil, "topic-17"] do
              incoming = %{telegram_reply() | was_mentioned: true, external_thread_id: topic}
              assert ^expected = JidoChatBridge.handle_from_listener(config, incoming, [])
              assert ^expected = Bridge.route_incoming(JidoChatBridge, config, incoming, [])

              if topic do
                assert_received {:reply_received, %{root_id: "topic-17"}}
                assert_received {:reply_received, %{root_id: "topic-17"}}
              end
            end
          end)

        assert log =~ "Failed to process message"
        assert log =~ "channel=group-1 provider=telegram"
      end
    end

    @tag :telegram_review
    test "legacy successful outgoing, nil and ok tuple responses retain their acknowledgement contract" do
      config = telegram_reply_config()
      incoming = telegram_reply()

      for pipeline <- [StubNodeRouter, NilPipeline, OkTuplePipeline] do
        Application.put_env(:zaq, :chat_bridge_node_router_module, pipeline)
        assert :ok = JidoChatBridge.handle_from_listener(config, incoming, [])
        assert :ok = Bridge.route_incoming(JidoChatBridge, config, incoming, [])

        if pipeline == StubNodeRouter do
          assert_received {:pipeline_run, "follow-up question", _opts}
          assert_received {:pipeline_run, "follow-up question", _opts}
        end

        refute_received {:pipeline_run, _, _}
      end
    end

    @tag :telegram_review
    test "legacy ignored inputs return ok without invoking processing and retain thread hooks" do
      config = telegram_reply_config("other-bot")
      incoming = telegram_reply()

      for topic <- [nil, "topic-17"] do
        message = %{incoming | external_thread_id: topic}
        assert :ok = JidoChatBridge.handle_from_listener(config, message, [])
        assert :ok = Bridge.route_incoming(JidoChatBridge, config, message, [])

        if topic do
          assert_received {:reply_received, %{root_id: "topic-17"}}
          assert_received {:reply_received, %{root_id: "topic-17"}}
        end
      end

      self_message = %{
        incoming
        | author: %{incoming.author | user_id: "bot-1"},
          was_mentioned: true
      }

      assert :ok = JidoChatBridge.handle_from_listener(telegram_reply_config(), self_message, [])

      assert :ok =
               Bridge.route_incoming(JidoChatBridge, telegram_reply_config(), self_message, [])

      refute_received {:pipeline_run, _, _}
    end

    @tag :telegram_review
    test "legacy admission preserves independent normalized mentions, text mentions, DMs and patterns" do
      incoming = telegram_reply()

      incoming = %{
        incoming
        | reply_context: %{
            incoming.reply_context
            | author: %Author{user_id: "human", user_name: "human"}
          }
      }

      config = telegram_reply_config(nil)
      pattern_config = put_in(config, [:settings, "jido_chat", "message_patterns"], ["follow"])

      for {receiving_config, message} <- [
            {config, %{incoming | was_mentioned: true}},
            {config, %{incoming | text: "please @zaq answer"}},
            {config, %{incoming | channel_meta: %{incoming.channel_meta | is_dm: true}}},
            {pattern_config, incoming}
          ] do
        assert :ok = JidoChatBridge.handle_from_listener(receiving_config, message, [])
        content = message.text
        assert_received {:pipeline_run, ^content, _opts}
        refute_received {:pipeline_run, _, _}
      end

      assert :ok =
               JidoChatBridge.handle_from_listener(
                 config,
                 %{incoming | text: "not@zaq or @zaquarium"},
                 []
               )

      refute_received {:pipeline_run, _, _}
    end

    test "a verified forum reply bypasses mention thread suppression" do
      incoming = %{telegram_reply() | external_thread_id: "topic-17", was_mentioned: true}
      process_telegram_reply(incoming, telegram_reply_config())

      assert_received {:pipeline_run, "follow-up question", _opts}
      refute_received {:pipeline_run, _, _}
    end

    test "subscribed hooks execute before a verified reply is processed once" do
      incoming = %{telegram_reply() | external_thread_id: "topic-17", was_mentioned: true}

      config =
        put_in(telegram_reply_config(), [:settings, "jido_chat", "message_patterns"], ["follow"])

      process_telegram_reply(incoming, config, subscribed: true)

      assert_receive first

      assert {:reply_received,
              %{root_id: "topic-17", user_id: "u1", message: "follow-up question"}} = first

      assert_received {:pipeline_run, "follow-up question", _opts}
      refute_received {:pipeline_run, _, _}
    end

    test "subscribed replies to another connector only dispatch the existing hook" do
      incoming = %{telegram_reply() | external_thread_id: "topic-17"}
      process_telegram_reply(incoming, telegram_reply_config("other-bot"), subscribed: true)

      assert_received {:reply_received, %{root_id: "topic-17"}}
      refute_received {:pipeline_run, _, _}
    end

    test "overlapping message patterns and a verified reply process once" do
      config =
        put_in(telegram_reply_config(), [:settings, "jido_chat", "message_patterns"], [
          "follow",
          "question"
        ])

      process_telegram_reply(telegram_reply(), config)

      assert_received {:pipeline_run, "follow-up question", _opts}
      refute_received {:pipeline_run, _, _}
    end

    test "other connectors retain their independent mention and pattern triggers" do
      incoming = %{telegram_reply() | was_mentioned: true}
      process_telegram_reply(incoming, telegram_reply_config("other-bot"))
      assert_received {:pipeline_run, "follow-up question", _opts}
      refute_received {:pipeline_run, _, _}

      config =
        put_in(telegram_reply_config("other-bot"), [:settings, "jido_chat", "message_patterns"], [
          "follow"
        ])

      process_telegram_reply(telegram_reply(), config)
      assert_received {:pipeline_run, "follow-up question", _opts}
      refute_received {:pipeline_run, _, _}
    end

    test "a quoted bot and a separately mentioned bot each process a subscribed reply once" do
      incoming = %{
        telegram_reply()
        | external_thread_id: "topic-17",
          was_mentioned: false,
          mentions: [%Mention{user_id: "bot-2"}]
      }

      config_a =
        put_in(telegram_reply_config(), [:settings, "jido_chat", "message_patterns"], [
          "follow",
          "question"
        ])

      config_b = telegram_reply_config("bot-2")

      for ingress <- [:registered, :listener], config <- [config_a, config_b] do
        case ingress do
          :registered -> process_telegram_reply(incoming, config, subscribed: true)
          :listener -> assert :ok = JidoChatBridge.handle_from_listener(config, incoming, [])
        end

        assert_received {:reply_received, %{root_id: "topic-17"}}
        assert_received {:pipeline_run, "follow-up question", _opts}
        refute_received {:reply_received, _}
        refute_received {:pipeline_run, _, _}
      end
    end

    test "self messages are ignored in every callback even without the adapter is_me flag" do
      for is_me <- [true, false], delivery <- [:message, :mention, :subscribed] do
        incoming = telegram_reply()

        incoming = %{
          incoming
          | author: %Author{user_id: "bot-1", user_name: "zaq", is_me: is_me},
            was_mentioned: delivery != :message
        }

        process_telegram_reply(incoming, telegram_reply_config(),
          subscribed: delivery == :subscribed
        )
      end

      refute_received {:pipeline_run, _, _}
    end

    test "valid normalized Discord reply evidence qualifies through both ingress paths" do
      config = %{telegram_reply_config() | provider: "discord"}

      incoming = %{
        telegram_reply()
        | channel_meta: %ChannelMeta{adapter_name: :discord, is_dm: false}
      }

      for ingress <- [:registered, :listener], thread_id <- [nil, "thread-17"] do
        message = %{incoming | external_thread_id: thread_id}

        case ingress do
          :registered -> process_telegram_reply(message, config, subscribed: thread_id != nil)
          :listener -> assert :ok = JidoChatBridge.handle_from_listener(config, message, [])
        end

        if thread_id do
          assert_receive first
          assert {:reply_received, %{root_id: ^thread_id}} = first
        end

        assert_received {:pipeline_run, "follow-up question", _opts}
        refute_received {:pipeline_run, _, _}
        refute_received {:reply_received, _}
      end
    end

    test "missing or inconsistent Discord reply evidence adds no eligibility" do
      Application.put_env(:zaq, :chat_bridge_node_router_module, PassiveCaptureRouter)
      config = %{telegram_reply_config() | provider: "discord"}
      channel_meta = %ChannelMeta{adapter_name: :discord, is_dm: false}
      incoming = %{telegram_reply() | channel_meta: channel_meta}

      quoted_human = %{
        incoming.reply_context
        | author: %{incoming.reply_context.author | user_id: "human"}
      }

      for ingress <- [:registered, :listener],
          message <- [
            %{incoming | external_reply_to_id: nil, reply_context: nil},
            %{incoming | author: nil},
            %{incoming | reply_context: nil},
            %{incoming | external_reply_to_id: nil},
            %{incoming | external_reply_to_id: "another-message"},
            %{incoming | reply_context: quoted_human},
            %{incoming | channel_meta: %{channel_meta | adapter_name: nil}},
            %{incoming | channel_meta: %{channel_meta | adapter_name: :telegram}}
          ] do
        case ingress do
          :registered -> process_telegram_reply(message, config)
          :listener -> assert :ok = JidoChatBridge.handle_from_listener(config, message, [])
        end

        assert_received {:passive_history_event, %Zaq.Event{opts: opts}}
        assert opts[:action] == :receive_incoming_message
        refute_received {:passive_history_event, _}
        refute_received {:pipeline_run, _, _}
      end
    end

    test "legacy normalized ingress uses the same Telegram eligibility and hooks" do
      incoming = telegram_reply()
      forum_incoming = %{incoming | external_thread_id: "topic-17"}

      assert :ok =
               JidoChatBridge.handle_from_listener(telegram_reply_config(), forum_incoming, [])

      assert_received {:reply_received, %{root_id: "topic-17"}}
      assert_received {:pipeline_run, "follow-up question", _opts}
      refute_received {:pipeline_run, _, _}

      assert :ok =
               JidoChatBridge.handle_from_listener(
                 telegram_reply_config("other-bot"),
                 incoming,
                 []
               )

      assert :ok =
               JidoChatBridge.handle_from_listener(
                 telegram_reply_config("other-bot"),
                 forum_incoming,
                 []
               )

      assert_received {:reply_received, %{root_id: "topic-17"}}
      refute_received {:pipeline_run, _, _}
    end
  end

  describe "Telegram direct replies through real adapter ingress" do
    @describetag :telegram_reply

    setup do
      observer = self()
      Process.register(observer, :bridge_test_observer)
      Application.put_env(:zaq, :chat_bridge_node_router_module, Zaq.NodeRouterMock)

      stub(Zaq.NodeRouterMock, :dispatch, fn
        %Zaq.Event{name: :incoming_message_routing_requested, request: %Incoming{}} = event ->
          assert event.opts[:action] == :route_incoming_message
          send(observer, {:telegram_reply_routed, event})
          %{event | response: :ok}

        %Zaq.Event{opts: opts} = event ->
          assert opts[:action] == :receive_incoming_message
          %{event | response: {:ok, %{message_id: "stored"}}}
      end)

      :ok
    end

    test "two connectors in one group only grant reply eligibility to the quoted bot" do
      first = Map.put(telegram_reply_config(101), :id, 10_101)
      second = Map.put(telegram_reply_config(202), :id, 10_202)
      update = telegram_reply_update()

      for config <- [first, second] do
        assert {:ok, _, _, _} = process_telegram_webhook(config, update)
      end

      assert_received {:telegram_reply_routed, event}
      assert event.request.provider == :telegram
      assert event.request.channel_id == "-1001"
      assert event.request.thread_id == nil
      assert event.request.message_id == "1001"
      assert event.request.author_id == "303"
      assert event.request.author_name == "Alice"
      assert event.request.routing_context.channel_config_id == first.id
      assert event.opts[:pipeline_opts][:role_ids] == ["role1", "role2"]
      refute_received {:telegram_reply_routed, _}
    end

    test "mentioning Bot B in a forum reply to Bot A requests an answer from each bot once" do
      bot_a = Map.put(telegram_reply_config(101), :id, 10_101)

      bot_b =
        telegram_reply_config(202)
        |> put_in([:settings, "jido_chat", "bot_name"], "helper_bot")
        |> Map.put(:id, 10_202)

      reply = telegram_reply_update(%{"message_thread_id" => 17, "text" => "yes"})
      process_telegram_webhook(bot_b, reply)
      refute_received {:telegram_reply_routed, _}

      mention =
        reply
        |> put_in(["message", "message_id"], 1002)
        |> put_in(["message", "text"], "yes @helper_bot")

      for config <- [bot_a, bot_b] do
        process_telegram_webhook(config, mention)
        assert_received {:telegram_reply_routed, %{request: request}}
        assert request.routing_context.channel_config_id == config.id
        assert request.message_id == "1002"
        assert request.thread_id == "17"
        refute_received {:telegram_reply_routed, _}
      end
    end

    @tag :telegram_review
    test "two State connectors process reply and independent overlapping patterns once each" do
      states =
        for {bot_id, config_id} <- [{101, 10_101}, {202, 10_202}] do
          config =
            telegram_reply_config(bot_id)
            |> Map.put(:id, config_id)
            |> put_in([:settings, "jido_chat", "message_patterns"], ["follow", "question"])

          pid =
            start_supervised!(
              Elixir.Supervisor.child_spec(
                {State,
                 bridge_id: "reply_overlap_#{config_id}", config: config, provider: :telegram},
                id: {State, config_id}
              )
            )

          allow(Zaq.NodeRouterMock, self(), pid)
          {config, pid}
        end

      update = telegram_reply_update()

      for {config, pid} <- states do
        assert {:ok, _} = State.process_webhook_request(pid, config, %{"payload" => update})
      end

      assert_received {:telegram_reply_routed, first}
      assert_received {:telegram_reply_routed, second}
      assert first.request.routing_context.channel_config_id == 10_101
      assert second.request.routing_context.channel_config_id == 10_202
      refute_received {:telegram_reply_routed, _}

      for {config, pid} <- states do
        assert {:ok, _} = State.process_webhook_request(pid, config, %{"payload" => update})
      end

      refute_received {:telegram_reply_routed, _}
    end

    @tag :telegram_review
    test "removing the Telegram username does not turn @zaq into a mention" do
      config = telegram_reply_config(202)

      pid =
        start_supervised!({State, bridge_id: "name_refresh", config: config, provider: :telegram})

      allow(Zaq.NodeRouterMock, self(), pid)
      assert :ok = State.subscribe_thread(pid, :telegram, "-1001", "17")
      {_, unnamed} = pop_in(config, [:settings, "jido_chat", "bot_name"])
      assert :ok = State.refresh_config(pid, unnamed)

      for {topic, message_id} <- [{17, 1001}, {nil, 1002}] do
        update =
          telegram_reply_update(%{
            "message_thread_id" => topic,
            "message_id" => message_id,
            "text" => "@zaq help"
          })

        assert {:ok, _} = State.process_webhook_request(pid, unnamed, %{"payload" => update})
        if topic, do: assert_received({:reply_received, %{root_id: "17"}})
        refute_received {:telegram_reply_routed, _}

        assert {:ok, incoming} = TelegramAdapter.transform_incoming(update)
        assert :ok = JidoChatBridge.handle_from_listener(unnamed, incoming, [])
        if topic, do: assert_received({:reply_received, %{root_id: "17"}})
        refute_received {:telegram_reply_routed, _}
      end

      update = telegram_reply_update(%{"message_id" => 1003})
      own_reply = put_in(update, ["message", "reply_to_message", "from", "id"], 202)
      assert {:ok, _} = State.process_webhook_request(pid, unnamed, %{"payload" => own_reply})
      assert_received {:telegram_reply_routed, _}
      refute_received {:telegram_reply_routed, _}
    end

    @tag :telegram_review
    test "State refresh replaces configured reply identity while preserving subscriptions and dedupe" do
      config = telegram_reply_config(101)

      pid =
        start_supervised!(
          {State, bridge_id: "reply_refresh", config: config, provider: :telegram}
        )

      allow(Zaq.NodeRouterMock, self(), pid)
      assert :ok = State.subscribe_thread(pid, :telegram, "-1001", "17")
      update = telegram_reply_update(%{"message_thread_id" => 17})

      assert {:ok, _} = State.process_webhook_request(pid, config, %{"payload" => update})
      assert_received {:reply_received, %{root_id: "17"}}
      assert_received {:telegram_reply_routed, _}

      refreshed_config = telegram_reply_config(202)
      assert :ok = State.refresh_config(pid, refreshed_config)

      assert {:ok, _} =
               State.process_webhook_request(pid, refreshed_config, %{"payload" => update})

      refute_received {:reply_received, _}
      refute_received {:telegram_reply_routed, _}

      old_bot_reply = put_in(update, ["message", "message_id"], 1002)

      assert {:ok, _} =
               State.process_webhook_request(pid, refreshed_config, %{"payload" => old_bot_reply})

      assert_received {:reply_received, %{root_id: "17"}}
      refute_received {:telegram_reply_routed, _}

      new_bot_reply =
        update
        |> put_in(["message", "message_id"], 1003)
        |> put_in(["message", "reply_to_message", "from", "id"], 202)

      assert {:ok, _} =
               State.process_webhook_request(pid, refreshed_config, %{"payload" => new_bot_reply})

      assert_received {:reply_received, %{root_id: "17"}}
      assert_received {:telegram_reply_routed, _}
      refute_received {:telegram_reply_routed, _}
    end

    test "another connector can independently qualify through a mention" do
      first = Map.put(telegram_reply_config(101), :id, 10_101)

      second =
        telegram_reply_config(202)
        |> put_in([:settings, "jido_chat", "bot_name"], "other")
        |> Map.put(:id, 10_202)

      update = telegram_reply_update(%{"text" => "@other follow-up question"})
      process_telegram_webhook(first, update)
      process_telegram_webhook(second, update)

      assert_received {:telegram_reply_routed, first_event}
      assert_received {:telegram_reply_routed, second_event}
      assert first_event.request.routing_context.channel_config_id == first.id
      assert second_event.request.routing_context.channel_config_id == second.id
      refute_received {:telegram_reply_routed, _}
    end

    test "subscribed forum mentions qualify each connector and unmentioned replies isolate the quoted bot" do
      first = Map.put(telegram_reply_config(101), :id, 10_101)
      second = Map.put(telegram_reply_config(202), :id, 10_202)

      states =
        for config <- [first, second] do
          pid =
            start_supervised!(
              Elixir.Supervisor.child_spec(
                {State, bridge_id: "reply_#{config.id}", config: config, provider: :telegram},
                id: {State, config.id}
              )
            )

          allow(Zaq.NodeRouterMock, self(), pid)
          assert :ok = State.subscribe_thread(pid, :telegram, "-1001", "17")
          {config, pid}
        end

      update =
        telegram_reply_update(%{"message_thread_id" => 17, "text" => "@zaq follow-up question"})

      for {config, pid} <- states do
        assert {:ok, _} = State.process_webhook_request(pid, config, %{"payload" => update})

        assert_receive first_observation
        assert {:reply_received, %{root_id: "17", user_id: "303"}} = first_observation
        assert_receive second_observation
        assert {:telegram_reply_routed, event} = second_observation
        assert event.request.thread_id == "17"
        assert event.request.channel_id == "-1001"
        assert event.request.routing_context.channel_config_id == config.id
        refute_received {:telegram_reply_routed, _}
        refute_received {:reply_received, _}
      end

      unmentioned_update =
        telegram_reply_update(%{"message_thread_id" => 17, "message_id" => 1002})

      for {config, pid} <- states do
        assert {:ok, _} =
                 State.process_webhook_request(pid, config, %{"payload" => unmentioned_update})

        assert_receive first_observation
        assert {:reply_received, %{root_id: "17", user_id: "303"}} = first_observation

        if config.id == first.id do
          assert_receive second_observation
          assert {:telegram_reply_routed, event} = second_observation
          assert event.request.thread_id == "17"
          assert event.request.channel_id == "-1001"
          assert event.request.routing_context.channel_config_id == first.id
        end

        refute_received {:telegram_reply_routed, _}
        refute_received {:reply_received, _}
      end

      # State keeps Jido.Chat's existing webhook dedupe within each connector.
      for {config, pid} <- states, duplicate <- [update, unmentioned_update] do
        assert {:ok, _} = State.process_webhook_request(pid, config, %{"payload" => duplicate})
      end

      refute_received {:telegram_reply_routed, _}
      refute_received {:reply_received, _}
    end

    test "group replies route only to the quoted and mentioned bot, with hooks only for subscribers" do
      config = telegram_reply_config(101)
      process_telegram_webhook(config, telegram_reply_update(), subscribed: "telegram:-1001")

      assert_receive first_observation
      assert {:reply_received, %{root_id: nil, user_id: "303"}} = first_observation
      assert_received {:telegram_reply_routed, event}
      assert event.request.thread_id == nil
      refute_received {:telegram_reply_routed, _}
      refute_received {:reply_received, _}

      first = Map.put(config, :id, 10_101)

      second =
        telegram_reply_config(202)
        |> Map.put(:id, 10_202)
        |> put_in([:settings, "jido_chat", "bot_name"], "")

      update = telegram_reply_update(%{"message_id" => 1002, "text" => "@zaq follow-up question"})
      process_telegram_webhook(first, update, subscribed: "telegram:-1001")

      assert_received {:reply_received, %{root_id: nil, user_id: "303"}}
      assert_received {:telegram_reply_routed, routed}
      assert routed.request.routing_context.channel_config_id == first.id
      refute_received {:telegram_reply_routed, _}
      refute_received {:reply_received, _}

      process_telegram_webhook(first, update)
      assert_received {:telegram_reply_routed, unsubscribed_route}
      assert unsubscribed_route.request.routing_context.channel_config_id == first.id
      refute_received {:telegram_reply_routed, _}
      refute_received {:reply_received, _}

      Application.put_env(:zaq, :chat_bridge_node_router_module, PassiveCaptureRouter)
      process_telegram_webhook(second, update, subscribed: "telegram:-1001")
      assert_receive hook
      assert {:reply_received, %{root_id: nil, user_id: "303"}} = hook
      assert_received {:passive_history_event, captured}
      assert captured.opts[:action] == :receive_incoming_message
      assert captured.request.message_id == "1002"
      assert captured.request.routing_context.channel_config_id == second.id
      refute_received {:passive_history_event, _}
      refute_received {:reply_received, _}
      refute_received {:telegram_reply_routed, _}

      process_telegram_webhook(second, update)
      assert_received {:passive_history_event, unsubscribed_capture}
      assert unsubscribed_capture.opts[:action] == :receive_incoming_message
      assert unsubscribed_capture.request.message_id == "1002"
      assert unsubscribed_capture.request.routing_context.channel_config_id == second.id
      refute_received {:passive_history_event, _}
      refute_received {:reply_received, _}
      refute_received {:telegram_reply_routed, _}
    end

    property "a blank bot name preserves verified replies without matching other usernames" do
      check all(name <- string([?\s, ?\t], max_length: 12)) do
        config = put_in(telegram_reply_config(101), [:settings, "jido_chat", "bot_name"], name)
        update = telegram_reply_update(%{"text" => "@other_bot help"})

        process_telegram_webhook(config, update, subscribed: "telegram:-1001")
        assert_received {:reply_received, _}
        assert_received {:telegram_reply_routed, _}
        refute_received {:telegram_reply_routed, _}

        other = put_in(config, [:settings, "jido_chat", "bot_user_id"], 202)
        process_telegram_webhook(other, update, subscribed: "telegram:-1001")
        assert_received {:reply_received, _}
        refute_received {:telegram_reply_routed, _}
      end
    end

    test "human, missing, malformed and forwarded-only target evidence fails closed" do
      update = telegram_reply_update()
      target = update["message"]["reply_to_message"]

      targets = [
        nil,
        Map.delete(target, "message_id"),
        Map.delete(target, "from"),
        %{target | "from" => %{"username" => "zaq", "is_bot" => true}},
        %{target | "from" => %{"id" => 404, "username" => "human"}},
        %{
          "message_id" => 777,
          "forward_origin" => %{"type" => "user", "sender_user" => %{"id" => 101}}
        }
      ]

      for invalid <- [nil, "", " ", false, 1.5, [], %{}] do
        process_telegram_webhook(
          telegram_reply_config(101),
          telegram_reply_update(%{"reply_to_message" => Map.put(target, "message_id", invalid)})
        )

        process_telegram_webhook(
          telegram_reply_config(101),
          telegram_reply_update(%{"reply_to_message" => put_in(target, ["from", "id"], invalid)})
        )

        process_telegram_webhook(telegram_reply_config(invalid), update)
      end

      for target <- targets do
        process_telegram_webhook(
          telegram_reply_config(101),
          telegram_reply_update(%{"reply_to_message" => target})
        )
      end

      for metadata <- [
            %{
              "external_reply" => %{
                "origin" => %{"type" => "user", "sender_user" => %{"id" => 101}}
              }
            },
            %{"forward_origin" => %{"type" => "user", "sender_user" => %{"id" => 101}}}
          ] do
        process_telegram_webhook(
          telegram_reply_config(101),
          telegram_reply_update(Map.put(metadata, "reply_to_message", nil))
        )
      end

      refute_received {:telegram_reply_routed, _}
    end

    test "a real reply without an identified sender is ignored safely" do
      process_telegram_webhook(
        telegram_reply_config(101),
        telegram_reply_update(%{"from" => nil})
      )

      refute_received {:telegram_reply_routed, _}
    end

    test "sender_chat wins over a contradictory placeholder from identity" do
      update =
        telegram_reply_update()
        |> put_in(["message", "reply_to_message", "sender_chat"], %{
          "id" => -9000,
          "title" => "A channel"
        })

      process_telegram_webhook(telegram_reply_config(101), update)
      refute_received {:telegram_reply_routed, _}

      process_telegram_webhook(telegram_reply_config(-9000), update)
      assert_received {:telegram_reply_routed, _}
      refute_received {:telegram_reply_routed, _}
    end

    test "real own-bot messages are filtered, including mention, pattern and subscribed ingress" do
      config =
        put_in(telegram_reply_config(101), [:settings, "jido_chat", "message_patterns"], [
          "follow"
        ])

      for text <- ["follow-up question", "@zaq follow-up question"] do
        update =
          telegram_reply_update(%{
            "text" => text,
            "from" => %{"id" => 101, "username" => "zaq", "is_bot" => true}
          })

        process_telegram_webhook(config, update)
        process_telegram_webhook(config, update, subscribed: "telegram:-1001")
      end

      assert_received {:reply_received, %{user_id: "101"}}
      refute_received {:telegram_reply_routed, _}
    end

    test "raw reply plus multiple matching patterns routes once" do
      config =
        put_in(telegram_reply_config(101), [:settings, "jido_chat", "message_patterns"], [
          "follow",
          "question"
        ])

      process_telegram_webhook(config, telegram_reply_update())

      assert_received {:telegram_reply_routed, _}
      refute_received {:telegram_reply_routed, _}
    end

    test "a real forum mention processes an exact reply without using its target as the topic" do
      update =
        telegram_reply_update(%{
          "message_thread_id" => 17,
          "text" => "@zaq follow-up question"
        })

      process_telegram_webhook(telegram_reply_config(101), update)

      assert_received {:telegram_reply_routed, event}
      assert event.request.thread_id == "17"
      assert event.request.message_id == "1001"
      refute_received {:telegram_reply_routed, _}
    end

    test "a Telegram forum reply qualifies by its quoted author while a keyword alone stays silent" do
      config =
        put_in(telegram_reply_config(101), [:settings, "jido_chat", "message_patterns"], [
          "deploy"
        ])

      reply = telegram_reply_update(%{"message_thread_id" => 17, "text" => "yes"})
      process_telegram_webhook(config, reply)

      assert_received {:telegram_reply_routed,
                       %{request: %Incoming{content: "yes", thread_id: "17"}}}

      refute_received {:telegram_reply_routed, _}

      topic_post =
        telegram_reply_update(%{
          "message_thread_id" => 17,
          "message_id" => 1002,
          "text" => "deploy tomorrow"
        })

      process_telegram_webhook(
        config,
        update_in(topic_post["message"], &Map.delete(&1, "reply_to_message"))
      )

      refute_received {:telegram_reply_routed, _}
    end

    test "unverified replies retain independent mention, pattern and DM eligibility" do
      update = telegram_reply_update()
      human_target = put_in(update, ["message", "reply_to_message", "from", "id"], 404)

      process_telegram_webhook(
        telegram_reply_config(101),
        put_in(human_target, ["message", "text"], "@zaq follow-up question")
      )

      assert_received {:telegram_reply_routed, _}
      refute_received {:telegram_reply_routed, _}

      config =
        put_in(telegram_reply_config(101), [:settings, "jido_chat", "message_patterns"], [
          "follow"
        ])

      process_telegram_webhook(config, human_target)
      assert_received {:telegram_reply_routed, _}
      refute_received {:telegram_reply_routed, _}

      process_telegram_webhook(
        telegram_reply_config(nil),
        put_in(human_target, ["message", "chat"], %{"id" => 303, "type" => "private"})
      )

      assert_received {:telegram_reply_routed, event}
      assert event.request.is_dm
      refute_received {:telegram_reply_routed, _}
    end

    test "delivers a Telegram reply to the original topic using an integer thread ID" do
      start_supervised!(ExGramTestAdapter)
      previous = Application.fetch_env(:jido_chat_telegram, :ex_gram_adapter)

      on_exit(fn ->
        case previous do
          {:ok, adapter} -> Application.put_env(:jido_chat_telegram, :ex_gram_adapter, adapter)
          :error -> Application.delete_env(:jido_chat_telegram, :ex_gram_adapter)
        end
      end)

      Application.put_env(:jido_chat_telegram, :ex_gram_adapter, ExGramTestAdapter)

      ExGramTestAdapter.expect(:send_message, fn body ->
        assert body.message_thread_id == 43
        {:ok, %{message_id: 1002, chat: %{id: -1001, type: "supergroup"}, date: 1_700_000_001}}
      end)

      config = telegram_reply_config("101")
      process_telegram_webhook(config, telegram_reply_update(%{"message_thread_id" => 43}))
      assert_received {:telegram_reply_routed, event}

      outgoing = Outgoing.from_pipeline_result(event.request, %{answer: "Topic answer"})
      assert {:ok, %{confirmation: :confirmed}} = JidoChatBridge.send_reply(outgoing, config)
      ExGramTestAdapter.verify!()
    end

    property "real forum normalization keeps topic and target IDs independent" do
      check all(topic_id <- positive_integer(), distance <- positive_integer()) do
        target_id = topic_id + distance
        update = telegram_reply_update(%{"message_thread_id" => topic_id})
        update = put_in(update, ["message", "reply_to_message", "message_id"], target_id)

        assert {:ok, incoming} = TelegramAdapter.transform_incoming(update)
        assert incoming.external_thread_id == to_string(topic_id)
        assert incoming.external_reply_to_id == target_id
        assert incoming.reply_context.external_message_id == target_id
        assert incoming.reply_context.author.user_id == "101"

        process_telegram_webhook(telegram_reply_config(101), update)
        assert_received {:telegram_reply_routed, event}
        assert event.request.thread_id == to_string(topic_id)
        refute_received {:telegram_reply_routed, _}
      end
    end
  end

  describe "register_handlers/3" do
    test "default handler opts path handles DM and configured channel pattern" do
      config = %{
        id: System.unique_integer([:positive]),
        provider: "mattermost",
        url: "https://mm.example.com",
        token: "tok",
        settings: %{"jido_chat" => %{"message_patterns" => ["deploy"]}}
      }

      chat =
        Chat.new(user_name: "zaq", adapters: %{mattermost: StubListenerAdapter})
        |> JidoChatBridge.register_handlers(config)

      dm_incoming = %ChatIncoming{
        text: "hello from dm",
        external_room_id: "dm-1",
        external_thread_id: nil,
        external_message_id: "dm-msg-1",
        author: %Author{user_id: "u1", user_name: "alice", is_me: false},
        metadata: %{},
        channel_meta: %{adapter_name: :mattermost, is_dm: true}
      }

      assert {:ok, _chat, _events} =
               Chat.process_message(chat, :mattermost, "mattermost:dm-1:dm-1", dm_incoming, [])

      assert_received {:pipeline_run, "hello from dm", _opts}

      channel_incoming = %ChatIncoming{
        text: "deploy now",
        external_room_id: "chan-1",
        external_thread_id: nil,
        external_message_id: "chan-msg-1",
        author: %Author{user_id: "u1", user_name: "alice", is_me: false},
        metadata: %{},
        channel_meta: %{adapter_name: :mattermost, is_dm: false}
      }

      assert {:ok, _chat, _events} =
               Chat.process_message(
                 chat,
                 :mattermost,
                 "mattermost:chan-1:chan-1",
                 channel_incoming,
                 []
               )

      assert_received {:pipeline_run, "deploy now", _opts}
    end

    test "mention events trigger processing for non-DM messages" do
      config = %{
        id: System.unique_integer([:positive]),
        provider: "mattermost",
        url: "https://mm.example.com",
        token: "tok",
        settings: %{"jido_chat" => %{}}
      }

      chat =
        Chat.new(user_name: "zaq", adapters: %{mattermost: StubListenerAdapter})
        |> JidoChatBridge.register_handlers(config)

      mention_incoming = %ChatIncoming{
        text: "@zaq please answer",
        external_room_id: "chan-1",
        external_thread_id: nil,
        external_message_id: "chan-msg-2",
        author: %Author{user_id: "u1", user_name: "alice", is_me: false},
        was_mentioned: true,
        metadata: %{},
        channel_meta: %{adapter_name: :mattermost, is_dm: false}
      }

      assert {:ok, _chat, _events} =
               Chat.process_message(
                 chat,
                 :mattermost,
                 "mattermost:chan-1:chan-1",
                 mention_incoming,
                 []
               )

      assert_received {:pipeline_run, "@zaq please answer", _opts}
    end
  end

  describe "fetch_profile/2" do
    setup do
      previous = Application.get_env(:zaq, :channels, %{})

      on_exit(fn ->
        Application.put_env(:zaq, :channels, previous)
      end)

      :ok
    end

    test "omits unknown UserInfo fields while preserving supplied values" do
      Application.put_env(:zaq, :channels, %{
        mattermost: %{bridge: Zaq.Channels.JidoChatBridge, adapter: StubAdapterGetUser}
      })

      details = %{provider: "mattermost", url: "https://mm.example.com", token: "tok"}

      assert {:ok, profile} = JidoChatBridge.fetch_profile("phone-only", details)
      assert profile == %{"phone" => "+15550001"}

      assert {:ok, profile} = JidoChatBridge.fetch_profile("explicit-empty-name", details)
      assert profile == %{"display_name" => ""}
    end

    test "returns mapped canonical profile when adapter supports get_user/2" do
      Application.put_env(:zaq, :channels, %{
        mattermost: %{bridge: Zaq.Channels.JidoChatBridge, adapter: StubAdapterGetUser}
      })

      assert {:ok, profile} =
               JidoChatBridge.fetch_profile("author-1", %{
                 provider: "mattermost",
                 url: "https://mm.example.com",
                 token: "tok"
               })

      assert profile["email"] == "user@example.com"
      assert profile["display_name"] == "Display Name"
      assert profile["username"] == "profile_user"
      assert profile["phone"] == "+15550001"

      assert_received {:adapter_get_user, "author-1", opts}
      assert opts[:url] == "https://mm.example.com"
      assert opts[:token] == "tok"
    end

    test "falls back to full_name when display_name is absent" do
      Application.put_env(:zaq, :channels, %{
        mattermost: %{bridge: Zaq.Channels.JidoChatBridge, adapter: StubAdapterGetUserFullName}
      })

      assert {:ok, profile} =
               JidoChatBridge.fetch_profile("author-1", %{
                 provider: "mattermost",
                 url: "https://mm.example.com",
                 token: "tok"
               })

      assert profile["display_name"] == "Full Name Only"
      assert_received {:adapter_get_user_full_name, "author-1", _opts}
    end

    test "returns unsupported when adapter does not implement get_user/2" do
      Application.put_env(:zaq, :channels, %{
        mattermost: %{bridge: Zaq.Channels.JidoChatBridge, adapter: StubAdapterNoOutboundFns}
      })

      assert {:error, :unsupported} =
               JidoChatBridge.fetch_profile("author-1", %{
                 provider: "mattermost",
                 url: "https://mm.example.com",
                 token: "tok"
               })
    end

    test "returns unsupported_provider tuple for unknown provider" do
      assert {:error, {:unsupported_provider, "does-not-exist"}} =
               JidoChatBridge.fetch_profile("author-1", %{
                 provider: "does-not-exist",
                 url: "https://mm.example.com",
                 token: "tok"
               })
    end

    test "returns missing_connection_details when required connection fields are absent" do
      assert {:error, :missing_connection_details} = JidoChatBridge.fetch_profile("author-1", %{})
    end
  end

  describe "open_dm_channel/2" do
    setup do
      previous = Application.get_env(:zaq, :channels, %{})
      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)
      :ok
    end

    test "returns missing_connection_details when url/token/bot_user_id are absent" do
      assert {:error, :missing_connection_details} =
               JidoChatBridge.open_dm_channel("user-1", %{})
    end

    test "returns missing_connection_details when bot_user_id is not a binary" do
      assert {:error, :missing_connection_details} =
               JidoChatBridge.open_dm_channel("user-1", %{
                 url: "https://mm.example.com",
                 token: "tok",
                 bot_user_id: nil
               })
    end

    test "returns unsupported when adapter has no open_dm_channel/3" do
      Application.put_env(:zaq, :channels, %{
        mattermost: %{bridge: Zaq.Channels.JidoChatBridge, adapter: StubAdapterNoOutboundFns}
      })

      assert {:error, :unsupported} =
               JidoChatBridge.open_dm_channel("user-1", %{
                 url: "https://mm.example.com",
                 token: "tok",
                 bot_user_id: "bot-1"
               })
    end

    test "returns missing_channel_id when adapter response has no id" do
      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: Zaq.Channels.JidoChatBridge,
          adapter: StubAdapterOpenDmChannelNoId
        }
      })

      assert {:error, :missing_channel_id} =
               JidoChatBridge.open_dm_channel("user-1", %{
                 url: "https://mm.example.com",
                 token: "tok",
                 bot_user_id: "bot-1"
               })
    end

    test "returns {:ok, channel_id} on success" do
      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: Zaq.Channels.JidoChatBridge,
          adapter: StubAdapterOpenDmChannel
        }
      })

      assert {:ok, "DM_CH_BRIDGE_1"} =
               JidoChatBridge.open_dm_channel("user-1", %{
                 url: "https://mm.example.com",
                 token: "tok",
                 bot_user_id: "bot-1",
                 provider: "mattermost"
               })

      assert_received {:open_dm_channel, "bot-1", "user-1", opts}
      assert opts[:url] == "https://mm.example.com"
      assert opts[:token] == "tok"
    end

    test "returns unsupported_provider for unknown provider" do
      assert {:error, {:unsupported_provider, "no-such-provider"}} =
               JidoChatBridge.open_dm_channel("user-1", %{
                 url: "https://mm.example.com",
                 token: "tok",
                 bot_user_id: "bot-1",
                 provider: "no-such-provider"
               })
    end
  end

  describe "to_internal/2 is_dm flag" do
    test "Mattermost conversation type follows explicit adapter event channel type" do
      for {type, expected} <- [
            {"O", :room},
            {"P", :room},
            {"D", :one_to_one},
            {"G", nil},
            {nil, nil}
          ] do
        payload = %{
          "post" => %{
            "id" => "post-1",
            "channel_id" => "room-1",
            "user_id" => "u1",
            "message" => "not a mention"
          },
          "channel_type" => type
        }

        assert {:ok, attrs} = Jido.Chat.Mattermost.Adapter.transform_incoming(payload)
        incoming = ChatIncoming.new(attrs)

        assert JidoChatBridge.to_internal(incoming, :mattermost).routing_context.conversation_type ==
                 expected

        evidence =
          JidoChatBridge.to_internal(incoming, :mattermost).routing_context.sender_membership

        assert evidence ==
                 if(expected == :room,
                   do: %{identity_platform: "mattermost", member_id: "u1"},
                   else: nil
                 )

        forged = %{incoming | author: %{incoming.author | user_id: "another-user"}}

        assert JidoChatBridge.to_internal(forged, :mattermost).routing_context.sender_membership ==
                 nil
      end
    end

    test "Mattermost provider time is normalized from milliseconds at the channel boundary" do
      payload = %{
        "post" => %{
          "id" => "post-time",
          "channel_id" => "room-1",
          "user_id" => "u1",
          "message" => "hello",
          "create_at" => 1_791_000_000_123
        },
        "channel_type" => "O"
      }

      assert {:ok, incoming} = Jido.Chat.Mattermost.Adapter.transform_incoming(payload)
      normalized = JidoChatBridge.to_internal(ChatIncoming.new(incoming), :mattermost)

      assert normalized.routing_context.provider_sent_at ==
               DateTime.from_unix!(1_791_000_000_123, :millisecond)
    end

    test "Telegram private and group kinds follow explicit chat.type, not default is_dm" do
      for {type, expected} <- [
            {"private", :one_to_one},
            {"group", :room},
            {"supergroup", :room},
            {"channel", :room},
            {"mystery", nil}
          ] do
        payload = %{
          "message" => %{
            "message_id" => 42,
            "chat" => %{"id" => 123, "type" => type},
            "from" => %{"id" => 456},
            "text" => "not a mention"
          }
        }

        assert {:ok, incoming} = Jido.Chat.Telegram.Adapter.transform_incoming(payload)

        assert JidoChatBridge.to_internal(incoming, :telegram).routing_context.conversation_type ==
                 expected

        evidence =
          JidoChatBridge.to_internal(incoming, :telegram).routing_context.sender_membership

        assert evidence ==
                 if(expected == :room,
                   do: %{identity_platform: "telegram", member_id: "456"},
                   else: nil
                 )
      end
    end

    test "Discord requires explicit guild evidence; missing guild cannot establish a DM" do
      for {guild_id, expected} <- [{"guild-1", :room}, {nil, nil}] do
        payload = %{
          "id" => "msg-1",
          "channel_id" => "room-1",
          "guild_id" => guild_id,
          "content" => "not a mention",
          "author" => %{"id" => "u1"}
        }

        assert {:ok, incoming} = Jido.Chat.Discord.Adapter.transform_incoming(payload)

        assert JidoChatBridge.to_internal(incoming, :discord).routing_context.conversation_type ==
                 expected

        assert JidoChatBridge.to_internal(incoming, :mattermost).routing_context.conversation_type ==
                 nil
      end
    end

    test "Discord thread kind uses a verified guild and parent channel, not a naked thread id" do
      for {parent, expected} <- [{"parent-room", :room}, {nil, nil}] do
        payload = %{
          "id" => "msg-1",
          "channel_id" => "thread-room",
          "guild_id" => "guild-1",
          "parent_id" => parent,
          "type" => 11,
          "author" => %{"id" => "u1"}
        }

        assert {:ok, incoming} = Jido.Chat.Discord.Adapter.transform_incoming(payload)

        assert JidoChatBridge.to_internal(incoming, :discord).routing_context.conversation_type ==
                 expected
      end
    end

    test "Discord Direct requires matching explicit channel evidence, not message type or absent guild" do
      for {evidence, expected} <- [
            {%{"id" => "room-1", "type" => 1}, :one_to_one},
            {%{"id" => "other", "type" => 1}, nil},
            {%{"id" => "room-1", "type" => 3}, nil},
            {nil, nil}
          ] do
        payload = %{
          "id" => "msg-1",
          "channel_id" => "room-1",
          "type" => 1,
          "channel" => evidence,
          "author" => %{"id" => "u1"}
        }

        assert {:ok, incoming} = Jido.Chat.Discord.Adapter.transform_incoming(payload)

        assert JidoChatBridge.to_internal(incoming, :discord).routing_context.conversation_type ==
                 expected
      end
    end

    test "a normalized type conflicting with the provider event stays unknown" do
      payload = %{
        "post" => %{"id" => "post-1", "channel_id" => "room-1", "user_id" => "u1"},
        "channel_type" => "D"
      }

      assert {:ok, attrs} = Jido.Chat.Mattermost.Adapter.transform_incoming(payload)
      incoming = ChatIncoming.new(attrs)

      conflicting = %{
        incoming
        | channel_meta: %{incoming.channel_meta | is_dm: false, chat_type: :public}
      }

      assert JidoChatBridge.to_internal(conflicting, :mattermost).routing_context.conversation_type ==
               nil

      mismatched_room = %{
        incoming
        | raw: Map.put(incoming.raw, "post", %{"channel_id" => "other-room"})
      }

      assert JidoChatBridge.to_internal(mismatched_room, :mattermost).routing_context.conversation_type ==
               nil
    end

    test "sets is_dm: true when channel_meta.is_dm is true" do
      incoming = %ChatIncoming{
        text: "dm message",
        external_room_id: "dm-room-1",
        external_thread_id: nil,
        external_message_id: "dm-msg-1",
        author: %Author{user_id: "u1", user_name: "alice"},
        metadata: %{},
        raw: %{"channel_type" => "D", "post" => %{"channel_id" => "dm-room-1"}},
        channel_meta: %{
          is_dm: true,
          chat_type: :dm,
          adapter_name: :mattermost,
          external_room_id: "dm-room-1"
        }
      }

      msg = JidoChatBridge.to_internal(incoming, :mattermost)
      assert msg.is_dm == true
      assert msg.routing_context.conversation_type == :one_to_one
    end

    test "sets is_dm: false when channel_meta is nil" do
      incoming = %ChatIncoming{
        text: "non-dm",
        external_room_id: "chan-1",
        external_thread_id: nil,
        external_message_id: "msg-1",
        author: nil,
        metadata: %{}
      }

      msg = JidoChatBridge.to_internal(incoming, :mattermost)
      assert msg.is_dm == false
      assert msg.routing_context.conversation_type == nil
    end

    test "sets is_dm: false when channel_meta.is_dm is false" do
      incoming = %ChatIncoming{
        text: "channel message",
        external_room_id: "chan-1",
        external_thread_id: nil,
        external_message_id: "msg-2",
        author: nil,
        metadata: %{},
        raw: %{"channel_type" => "O", "post" => %{"channel_id" => "chan-1"}},
        channel_meta: %{
          is_dm: false,
          chat_type: :public,
          adapter_name: :mattermost,
          external_room_id: "chan-1"
        }
      }

      msg = JidoChatBridge.to_internal(incoming, :mattermost)
      assert msg.is_dm == false
      assert msg.routing_context.conversation_type == :room
    end

    test "typed ChannelMeta without an explicit room type cannot authorize shared history" do
      incoming = %ChatIncoming{
        text: "default room metadata",
        external_room_id: "room-1",
        external_message_id: "post-1",
        raw: %{"channel_type" => "O", "post" => %{"channel_id" => "room-1"}},
        channel_meta: %ChannelMeta{
          is_dm: false,
          adapter_name: :mattermost,
          external_room_id: "room-1"
        }
      }

      assert JidoChatBridge.to_internal(incoming, :mattermost).routing_context.conversation_type ==
               nil

      with_type = %{incoming | channel_meta: %{incoming.channel_meta | chat_type: :public}}

      assert JidoChatBridge.to_internal(with_type, :mattermost).routing_context.conversation_type ==
               :room
    end

    test "claimed provider or room metadata never overrides the configured bridge scope" do
      base = %ChatIncoming{
        text: "room message",
        external_room_id: "room-1",
        external_message_id: "post-1"
      }

      for metadata <- [
            %{is_dm: true, adapter_name: :slack},
            %{is_dm: true, external_room_id: "room-2"},
            %{is_dm: true, adapter_name: %{"provider" => "mattermost"}},
            %{is_dm: false, adapter_name: :slack, external_room_id: "room-1"}
          ] do
        incoming = %{base | channel_meta: metadata}

        assert JidoChatBridge.to_internal(incoming, %{provider: :mattermost, id: 12})
               |> Map.get(:routing_context)
               |> Map.get(:conversation_type) == nil
      end
    end
  end

  describe "register_handlers/3 skipped paths" do
    @config %{
      provider: "mattermost",
      url: "https://mm.example.com",
      token: "tok",
      settings: %{"jido_chat" => %{"message_patterns" => ["deploy"]}}
    }

    test "verified unaddressed room post captures history but does not request an agent reply" do
      config = Map.merge(@config, %{id: 42, settings: %{}})
      Application.put_env(:zaq, :chat_bridge_node_router_module, PassiveCaptureRouter)

      chat = Chat.new(user_name: "zaq", adapters: %{mattermost: StubThreadRootAdapter})
      chat = JidoChatBridge.register_handlers(chat, config)

      post = %ChatIncoming{
        text: "routine channel update",
        external_room_id: "chan-1",
        external_message_id: "post-1",
        author: %Author{user_id: "u1", user_name: "alice", is_me: false},
        was_mentioned: false,
        metadata: %{},
        raw: %{"channel_type" => "O", "post" => %{"channel_id" => "chan-1"}},
        channel_meta: %{
          adapter_name: :mattermost,
          external_room_id: "chan-1",
          chat_type: :public,
          is_dm: false
        }
      }

      assert {:ok, _chat, _events} =
               Chat.process_message(chat, :mattermost, "mattermost:chan-1", post, [])

      assert_received {:passive_history_event, event}
      assert event.opts[:action] == :receive_incoming_message
      assert event.request.routing_context.conversation_type == :room
      assert event.request.routing_context.channel_config_id == 42
      refute_received {:pipeline_run, _, _}
      refute_received {:passive_history_event, _}
    end

    test "mention event in a thread rooted by another user reaches the pipeline" do
      config =
        @config
        |> put_in([:settings, "jido_chat", "bot_name"], "zaq")
        |> put_in([:settings, "jido_chat", "bot_user_id"], "bot-1")

      chat =
        Chat.new(user_name: "zaq", adapters: %{mattermost: StubThreadRootAdapter})
        |> JidoChatBridge.register_handlers(config)

      mention_reply = %ChatIncoming{
        text: "@zaq thread reply",
        external_room_id: "chan-1",
        external_thread_id: "root-post-id",
        external_message_id: "reply-1",
        author: %Author{user_id: "u1", user_name: "alice", is_me: false},
        was_mentioned: true,
        metadata: %{},
        channel_meta: %{adapter_name: :mattermost, is_dm: false}
      }

      assert {:ok, _chat, _events} =
               Chat.process_message(
                 chat,
                 :mattermost,
                 "mattermost:chan-1:root-post-id",
                 mention_reply,
                 []
               )

      assert_received {:pipeline_run, "@zaq thread reply", _opts}
      refute_received {:fetch_thread_root, _, _}
    end

    test "mentioning somebody else does not address ZAQ in a human-rooted thread" do
      Process.put(:thread_root_author_id, "alice-id")

      config =
        @config
        |> put_in([:settings, "jido_chat", "bot_name"], "zaq")
        |> put_in([:settings, "jido_chat", "bot_user_id"], "bot-1")

      chat =
        Chat.new(user_name: "zaq", adapters: %{mattermost: StubThreadRootAdapter})
        |> JidoChatBridge.register_handlers(config)

      reply = %ChatIncoming{
        text: "@bob can you check?",
        external_room_id: "chan-1",
        external_thread_id: "root-post-id",
        external_message_id: "reply-other-mention",
        author: %Author{user_id: "u1", user_name: "alice", is_me: false},
        was_mentioned: true,
        metadata: %{},
        channel_meta: %{adapter_name: :mattermost, is_dm: false}
      }

      assert {:ok, _chat, _events} =
               Chat.process_message(
                 chat,
                 :mattermost,
                 "mattermost:chan-1:root-post-id",
                 reply,
                 []
               )

      assert_received {:fetch_thread_root, "chan-1", "root-post-id"}
      refute_received {:pipeline_run, _, _}
    end

    test "unmentioned reply in a thread rooted by ZAQ reaches the pipeline" do
      Process.put(:thread_root_author_id, "bot-1")

      config = put_in(@config, [:settings, "jido_chat", "bot_user_id"], "bot-1")

      chat =
        Chat.new(user_name: "zaq", adapters: %{mattermost: StubThreadRootAdapter})
        |> JidoChatBridge.register_handlers(config)

      reply = %ChatIncoming{
        text: "deploy follow-up",
        external_room_id: "chan-1",
        external_thread_id: "root-post-id",
        external_message_id: "reply-bot-root",
        author: %Author{user_id: "u1", user_name: "alice", is_me: false},
        was_mentioned: false,
        metadata: %{},
        channel_meta: %{adapter_name: :mattermost, is_dm: false}
      }

      assert {:ok, _chat, _events} =
               Chat.process_message(
                 chat,
                 :mattermost,
                 "mattermost:chan-1:root-post-id",
                 reply,
                 []
               )

      assert_received {:fetch_thread_root, "chan-1", "root-post-id"}
      assert_received {:pipeline_run, "deploy follow-up", _opts}
      refute_received {:pipeline_run, "deploy follow-up", _opts}
    end

    test "subscribed thread rooted by ZAQ keeps the hook and reaches the pipeline once" do
      Process.put(:thread_root_author_id, "bot-1")

      config = put_in(@config, [:settings, "jido_chat", "bot_user_id"], "bot-1")

      chat =
        Chat.new(user_name: "zaq", adapters: %{mattermost: StubThreadRootAdapter})
        |> JidoChatBridge.register_handlers(config)
        |> Chat.subscribe("mattermost:chan-1:root-post-id")

      reply = %ChatIncoming{
        text: "subscribed follow-up",
        external_room_id: "chan-1",
        external_thread_id: "root-post-id",
        external_message_id: "reply-subscribed-root",
        author: %Author{user_id: "u1", user_name: "alice", is_me: false},
        was_mentioned: false,
        metadata: %{},
        channel_meta: %{adapter_name: :mattermost, is_dm: false}
      }

      assert {:ok, _chat, _events} =
               Chat.process_message(
                 chat,
                 :mattermost,
                 "mattermost:chan-1:root-post-id",
                 reply,
                 []
               )

      assert_received {:reply_received,
                       %{root_id: "root-post-id", message: "subscribed follow-up"}}

      assert_received {:pipeline_run, "subscribed follow-up", _opts}
      refute_received {:pipeline_run, "subscribed follow-up", _opts}
    end

    test "unmentioned reply in a thread rooted by another user is ignored" do
      Process.put(:thread_root_author_id, "alice-id")
      channels = Application.fetch_env!(:zaq, :channels)
      on_exit(fn -> Application.put_env(:zaq, :channels, channels) end)

      Application.put_env(:zaq, :channels, %{
        mattermost: %{bridge: JidoChatBridge, adapter: StubThreadRootAdapter},
        discord: %{bridge: JidoChatBridge, adapter: StubThreadRootAdapter}
      })

      config = put_in(@config, [:settings, "jido_chat", "bot_user_id"], "bot-1")

      chat =
        Chat.new(user_name: "zaq", adapters: %{mattermost: StubThreadRootAdapter})
        |> JidoChatBridge.register_handlers(config)

      reply = %ChatIncoming{
        text: "conversation continues",
        external_room_id: "chan-1",
        external_thread_id: "root-post-id",
        external_message_id: "reply-human-root",
        author: %Author{user_id: "u1", user_name: "alice", is_me: false},
        was_mentioned: false,
        metadata: %{},
        channel_meta: %{adapter_name: :mattermost, is_dm: false}
      }

      assert {:ok, _chat, _events} =
               Chat.process_message(
                 chat,
                 :mattermost,
                 "mattermost:chan-1:root-post-id",
                 reply,
                 []
               )

      assert_received {:fetch_thread_root, "chan-1", "root-post-id"}
      refute_received {:pipeline_run, _, _}

      Application.put_env(:zaq, :chat_bridge_node_router_module, PassiveCaptureRouter)

      actions =
        for provider <- [:mattermost, :discord],
            ingress <- [:registered, :registered_subscribed, :legacy] do
          config = %{config | provider: Atom.to_string(provider)}

          chat =
            Chat.new(user_name: "zaq", adapters: %{provider => StubThreadRootAdapter})
            |> JidoChatBridge.register_handlers(config)

          thread_id = "#{provider}:chan-1:root-post-id"

          matching_reply = %{
            reply
            | text: "deploy tomorrow",
              external_message_id: "reply-deploy",
              channel_meta: %{reply.channel_meta | adapter_name: provider}
          }

          case ingress do
            :registered ->
              Chat.process_message(chat, provider, thread_id, matching_reply, [])

            :registered_subscribed ->
              subscribed_chat = Chat.subscribe(chat, thread_id)
              Chat.process_message(subscribed_chat, provider, thread_id, matching_reply, [])

            :legacy ->
              JidoChatBridge.handle_from_listener(config, matching_reply, [])
          end

          assert_received {:fetch_thread_root, "chan-1", "root-post-id"}

          if ingress != :registered do
            assert_received {:reply_received,
                             %{root_id: "root-post-id", message: "deploy tomorrow"}}
          end

          refute_received {:reply_received, _}

          assert_received {:passive_history_event,
                           %Zaq.Event{request: %Incoming{message_id: "reply-deploy"}} = event}

          refute_received {:passive_history_event, _}
          {{provider, ingress}, event.opts[:action]}
        end

      assert Enum.reject(actions, fn {_delivery, action} ->
               action == :receive_incoming_message
             end) == []
    end

    test "thread root lookup failure fails closed while DM handling stays unchanged" do
      Process.put(:thread_root_author_id, {:error, :not_found})

      config = put_in(@config, [:settings, "jido_chat", "bot_user_id"], "bot-1")

      chat =
        Chat.new(user_name: "zaq", adapters: %{mattermost: StubThreadRootAdapter})
        |> JidoChatBridge.register_handlers(config)

      channel_reply = %ChatIncoming{
        text: "unknown channel root",
        external_room_id: "chan-1",
        external_thread_id: "missing-root",
        external_message_id: "reply-missing-root",
        author: %Author{user_id: "u1", user_name: "alice", is_me: false},
        was_mentioned: false,
        metadata: %{},
        channel_meta: %{adapter_name: :mattermost, is_dm: false}
      }

      assert {:ok, chat, _events} =
               Chat.process_message(
                 chat,
                 :mattermost,
                 "mattermost:chan-1:missing-root",
                 channel_reply,
                 []
               )

      refute_received {:pipeline_run, _, _}

      dm_reply = %{
        channel_reply
        | text: "DM reply",
          external_room_id: "dm-1",
          external_message_id: "dm-reply",
          channel_meta: %{adapter_name: :mattermost, is_dm: true}
      }

      assert {:ok, _chat, _events} =
               Chat.process_message(
                 chat,
                 :mattermost,
                 "mattermost:dm-1:missing-root",
                 dm_reply,
                 []
               )

      assert_received {:pipeline_run, "DM reply", _opts}
    end

    test "channel pattern matching a DM message is silently skipped" do
      # DM eligibility and a matching channel pattern share one admission decision.
      chat =
        Chat.new(user_name: "zaq", adapters: %{mattermost: StubListenerAdapter})
        |> JidoChatBridge.register_handlers(@config)

      dm_with_pattern = %ChatIncoming{
        text: "deploy from dm",
        external_room_id: "dm-1",
        external_thread_id: nil,
        external_message_id: "dm-deploy-1",
        author: %Author{user_id: "u1", user_name: "alice", is_me: false},
        was_mentioned: false,
        metadata: %{},
        channel_meta: %{adapter_name: :mattermost, is_dm: true}
      }

      assert {:ok, _chat, _events} =
               Chat.process_message(
                 chat,
                 :mattermost,
                 "mattermost:dm-1:dm-1",
                 dm_with_pattern,
                 []
               )

      # The independent pattern match must not add a second pipeline invocation.
      assert_received {:pipeline_run, "deploy from dm", _opts}
      refute_received {:pipeline_run, _, _}
    end
  end

  describe "sync runtime policy" do
    setup do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: Zaq.Channels.JidoChatBridge,
          adapter: StubAdapterListenerOpts,
          ingress_mode: :websocket
        }
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)
    end

    test "sync_runtime/2 refreshes state without restart for handler-only changes" do
      config =
        insert_channel_config(%{settings: %{"jido_chat" => %{"message_patterns" => ["deploy"]}}})

      bridge_id = "#{config.provider}_#{config.id}"

      on_exit(fn ->
        _ = JidoChatBridge.stop_runtime(config)
      end)

      assert :ok = JidoChatBridge.start_runtime(config)
      assert_received {:listener_child_specs_opts, listener_opts}
      assert listener_opts[:channel_ids] == :all

      assert {:ok, old_state_pid} = Supervisor.lookup_state_pid(bridge_id)

      updated =
        config
        |> ChannelConfig.changeset(%{
          settings: %{"jido_chat" => %{"message_patterns" => ["incident"]}}
        })
        |> Repo.update!()

      assert :ok = JidoChatBridge.sync_runtime(config, updated)
      assert {:ok, new_state_pid} = Supervisor.lookup_state_pid(bridge_id)
      assert new_state_pid == old_state_pid
      refute_received {:listener_child_specs_opts, _}

      state = :sys.get_state(new_state_pid)
      assert state.config.settings["jido_chat"]["message_patterns"] == ["incident"]
    end

    test "sync_runtime/2 fully restarts runtime for startup-bound changes" do
      config = insert_channel_config(%{})
      bridge_id = "#{config.provider}_#{config.id}"

      on_exit(fn ->
        _ = JidoChatBridge.stop_runtime(config)
      end)

      assert :ok = JidoChatBridge.start_runtime(config)
      assert_received {:listener_child_specs_opts, initial_opts}
      assert initial_opts[:url] == config.url
      assert {:ok, old_state_pid} = Supervisor.lookup_state_pid(bridge_id)

      updated =
        config
        |> ChannelConfig.changeset(%{url: "https://mattermost.updated.local"})
        |> Repo.update!()

      assert :ok = JidoChatBridge.sync_runtime(config, updated)
      assert_received {:listener_child_specs_opts, updated_opts}
      assert updated_opts[:url] == "https://mattermost.updated.local"

      assert {:ok, new_state_pid} = Supervisor.lookup_state_pid(bridge_id)
      refute new_state_pid == old_state_pid
    end

    test "sync_runtime/2 restarts listeners when persisted ingress options change" do
      config =
        insert_channel_config(%{
          settings: %{
            "jido_chat" => %{
              "ingress" => %{"sync_history" => false, "sync_full_history" => false}
            }
          }
        })

      bridge_id = "#{config.provider}_#{config.id}"
      on_exit(fn -> JidoChatBridge.stop_runtime(config) end)
      assert :ok = JidoChatBridge.start_runtime(config)
      assert_received {:listener_child_specs_opts, initial}
      assert initial[:ingress]["sync_history"] == false
      assert {:ok, original_pid} = Supervisor.lookup_state_pid(bridge_id)

      settings = put_in(config.settings, ["jido_chat", "ingress", "sync_history"], true)
      updated = config |> ChannelConfig.changeset(%{settings: settings}) |> Repo.update!()
      assert :ok = JidoChatBridge.sync_runtime(config, updated)
      assert_received {:listener_child_specs_opts, after_opts}
      assert after_opts[:ingress]["sync_history"] == true
      assert after_opts[:ingress]["sync_full_history"] == false
      assert {:ok, replacement_pid} = Supervisor.lookup_state_pid(bridge_id)
      refute original_pid == replacement_pid
    end

    test "sync_provider_runtime/1 reloads listener channel ids" do
      config = insert_channel_config(%{})
      bridge_id = "#{config.provider}_#{config.id}"

      insert_retrieval_channel(config.id,
        channel_id: "chan-1",
        channel_name: "General",
        team_id: "team-1",
        team_name: "Platform"
      )

      on_exit(fn ->
        _ = JidoChatBridge.stop_runtime(config)
      end)

      assert :ok = JidoChatBridge.start_runtime(config)
      assert_received {:listener_child_specs_opts, initial_opts}
      assert initial_opts[:channel_ids] == ["chan-1"]
      assert {:ok, old_state_pid} = Supervisor.lookup_state_pid(bridge_id)

      insert_retrieval_channel(config.id,
        channel_id: "chan-2",
        channel_name: "Operations",
        team_id: "team-1",
        team_name: "Platform"
      )

      assert :ok = JidoChatBridge.sync_provider_runtime(config)
      assert_received {:listener_child_specs_opts, updated_opts}
      assert Enum.sort(updated_opts[:channel_ids]) == ["chan-1", "chan-2"]

      assert {:ok, new_state_pid} = Supervisor.lookup_state_pid(bridge_id)
      refute new_state_pid == old_state_pid
    end

    test "sync_runtime/2 returns :ok for disabled-to-disabled changes" do
      before_config = %{provider: "mattermost", enabled: false}
      after_config = %{provider: "mattermost", enabled: false}

      assert :ok = JidoChatBridge.sync_runtime(before_config, after_config)
    end

    test "sync_runtime/2 starts runtime for disabled-to-enabled changes" do
      config = insert_channel_config(%{})

      on_exit(fn ->
        _ = JidoChatBridge.stop_runtime(config)
      end)

      assert :ok = JidoChatBridge.sync_runtime(%{enabled: false}, config)
      assert_received {:listener_child_specs_opts, opts}
      assert opts[:url] == config.url
      assert {:ok, _state_pid} = Supervisor.lookup_state_pid("#{config.provider}_#{config.id}")
    end

    test "sync_runtime/2 starts runtime for nil-to-enabled changes" do
      config = insert_channel_config(%{})

      on_exit(fn ->
        _ = JidoChatBridge.stop_runtime(config)
      end)

      assert :ok = JidoChatBridge.sync_runtime(nil, config)
      assert_received {:listener_child_specs_opts, opts}
      assert opts[:url] == config.url
      assert {:ok, _state_pid} = Supervisor.lookup_state_pid("#{config.provider}_#{config.id}")
    end

    test "sync_runtime/2 ensures webhook ingress with decrypted token on create path" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: Zaq.Channels.JidoChatBridge,
          adapter: StubAdapterIngressEnsure,
          ingress_mode: :webhook
        }
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      {:ok, encrypted} = EncryptedString.encrypt("plain-token")

      config =
        insert_channel_config(%{
          token: encrypted,
          settings: %{"jido_chat" => %{"ingress" => %{"mode" => "webhook"}}}
        })

      on_exit(fn ->
        _ = JidoChatBridge.stop_runtime(config)
      end)

      assert :ok = JidoChatBridge.sync_runtime(nil, config)
      assert_received {:ensure_ingress_subscription, _, opts}
      assert opts[:token] == "plain-token"
      assert get_in(opts, [:bridge_config, :credentials, :token]) == "plain-token"
    end

    test "sync_runtime/2 returns :ok for nil-to-disabled changes" do
      assert :ok = JidoChatBridge.sync_runtime(nil, %{provider: "mattermost", enabled: false})
    end

    test "sync_runtime/2 stops runtime for enabled-to-disabled changes" do
      config = insert_channel_config(%{})
      bridge_id = "#{config.provider}_#{config.id}"

      on_exit(fn ->
        _ = JidoChatBridge.stop_runtime(config)
      end)

      assert :ok = JidoChatBridge.start_runtime(config)
      assert {:ok, _state_pid} = Supervisor.lookup_state_pid(bridge_id)

      disabled = config |> ChannelConfig.changeset(%{enabled: false}) |> Repo.update!()

      assert :ok = JidoChatBridge.sync_runtime(config, disabled)
      assert {:error, :not_running} = Supervisor.lookup_runtime(bridge_id)
    end

    test "sync_runtime/2 returns :ok when enabled config fingerprints do not change" do
      config = insert_channel_config(%{})
      assert :ok = JidoChatBridge.sync_runtime(config, config)
    end

    test "sync_provider_runtime/1 stops runtime for disabled configs" do
      config = insert_channel_config(%{})
      bridge_id = "#{config.provider}_#{config.id}"

      on_exit(fn ->
        _ = JidoChatBridge.stop_runtime(config)
      end)

      assert :ok = JidoChatBridge.start_runtime(config)
      assert {:ok, _state_pid} = Supervisor.lookup_state_pid(bridge_id)

      disabled = config |> ChannelConfig.changeset(%{enabled: false}) |> Repo.update!()

      assert :ok = JidoChatBridge.sync_provider_runtime(disabled)
      assert {:error, :not_running} = Supervisor.lookup_runtime(bridge_id)
    end

    test "sync_runtime/2 refreshes by starting runtime when no runtime exists yet" do
      config =
        insert_channel_config(%{
          settings: %{"jido_chat" => %{"message_patterns" => ["deploy"], "ingress" => "invalid"}}
        })

      updated =
        config
        |> ChannelConfig.changeset(%{
          settings: %{
            "jido_chat" => %{"message_patterns" => ["incident"], "ingress" => "invalid"}
          }
        })
        |> Repo.update!()

      on_exit(fn ->
        _ = JidoChatBridge.stop_runtime(updated)
      end)

      assert :ok = JidoChatBridge.sync_runtime(config, updated)
      assert_received {:listener_child_specs_opts, opts}
      assert opts[:ingress] == %{"mode" => "websocket"}
      assert {:ok, _state_pid} = Supervisor.lookup_state_pid("#{updated.provider}_#{updated.id}")
    end
  end

  describe "runtime_update_enabled_enabled/2" do
    setup do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: Zaq.Channels.JidoChatBridge,
          adapter: StubAdapterListenerOpts,
          ingress_mode: :websocket
        }
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)
    end

    test "restarts runtime when startup/listener fingerprint changes" do
      config = insert_channel_config(%{})
      bridge_id = "#{config.provider}_#{config.id}"

      on_exit(fn ->
        _ = JidoChatBridge.stop_runtime(config)
      end)

      assert :ok = JidoChatBridge.start_runtime(config)
      assert_received {:listener_child_specs_opts, initial_opts}
      assert initial_opts[:url] == config.url
      assert {:ok, old_state_pid} = Supervisor.lookup_state_pid(bridge_id)

      updated =
        config
        |> ChannelConfig.changeset(%{url: "https://mattermost.updated.local"})
        |> Repo.update!()

      assert :ok = JidoChatBridge.runtime_update_enabled_enabled(config, updated)
      assert_received {:listener_child_specs_opts, updated_opts}
      assert updated_opts[:url] == "https://mattermost.updated.local"

      assert {:ok, new_state_pid} = Supervisor.lookup_state_pid(bridge_id)
      refute new_state_pid == old_state_pid
    end

    test "refreshes runtime when only refresh fingerprint changes" do
      config =
        insert_channel_config(%{settings: %{"jido_chat" => %{"message_patterns" => ["deploy"]}}})

      bridge_id = "#{config.provider}_#{config.id}"

      on_exit(fn ->
        _ = JidoChatBridge.stop_runtime(config)
      end)

      assert :ok = JidoChatBridge.start_runtime(config)
      assert_received {:listener_child_specs_opts, _initial_opts}
      assert {:ok, old_state_pid} = Supervisor.lookup_state_pid(bridge_id)

      updated =
        config
        |> ChannelConfig.changeset(%{
          settings: %{"jido_chat" => %{"message_patterns" => ["incident"]}}
        })
        |> Repo.update!()

      assert :ok = JidoChatBridge.runtime_update_enabled_enabled(config, updated)
      assert {:ok, new_state_pid} = Supervisor.lookup_state_pid(bridge_id)
      assert new_state_pid == old_state_pid

      state = :sys.get_state(new_state_pid)
      assert state.config.settings["jido_chat"]["message_patterns"] == ["incident"]
    end

    test "returns :ok when neither restart nor refresh is required" do
      config = insert_channel_config(%{})
      bridge_id = "#{config.provider}_#{config.id}"

      on_exit(fn ->
        _ = JidoChatBridge.stop_runtime(config)
      end)

      assert :ok = JidoChatBridge.start_runtime(config)
      assert_received {:listener_child_specs_opts, _initial_opts}
      assert {:ok, old_state_pid} = Supervisor.lookup_state_pid(bridge_id)

      assert :ok = JidoChatBridge.runtime_update_enabled_enabled(config, config)
      refute_received {:listener_child_specs_opts, _}
      assert {:ok, new_state_pid} = Supervisor.lookup_state_pid(bridge_id)
      assert new_state_pid == old_state_pid
    end
  end

  describe "sync_runtime/2 webhook teardown and ingress ensure" do
    setup do
      previous_channels = Application.get_env(:zaq, :channels, %{})
      previous_supervisor = Application.get_env(:zaq, :chat_bridge_supervisor_module)

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: Zaq.Channels.JidoChatBridge,
          adapter: StubAdapterWebhookIngress,
          ingress_mode: :webhook
        }
      })

      on_exit(fn ->
        Application.put_env(:zaq, :channels, previous_channels)

        if previous_supervisor do
          Application.put_env(:zaq, :chat_bridge_supervisor_module, previous_supervisor)
        else
          Application.delete_env(:zaq, :chat_bridge_supervisor_module)
        end

        for key <- [
              :stub_delete_ingress_subscription_result,
              :stub_ensure_ingress_subscription_result,
              :stub_list_ingress_subscriptions_result
            ] do
          Process.delete(key)
        end
      end)
    end

    test "original runtime sync retries webhook cleanup after failure" do
      config =
        insert_channel_config(%{
          enabled: true,
          settings: %{"jido_chat" => %{"ingress" => %{"mode" => "webhook"}}}
        })

      user = Zaq.AccountsFixtures.super_admin_fixture(%{must_change_password: false})
      Process.put(:stub_list_ingress_subscriptions_result, {:ok, [%{subscription_id: "sub-1"}]})
      Process.put(:stub_delete_ingress_subscription_result, {:error, :delete_failed})

      event =
        Zaq.Event.new(
          %{
            before_config: ChannelConfig.to_runtime_config(config),
            after_config: ChannelConfig.to_runtime_config(%{config | enabled: false})
          },
          :channels,
          actor: %{user_id: user.id},
          opts: [action: :sync_channel_runtime, confidential: true]
        )

      assert {:error, {:ingress_teardown_failed, :delete_failed}} =
               Zaq.NodeRouter.dispatch(event).response

      assert {:error, {:ingress_teardown_failed, :delete_failed}} =
               Zaq.NodeRouter.dispatch(event).response

      Process.put(:stub_delete_ingress_subscription_result, {:ok, %{deleted: "sub-1"}})
      assert :ok = Zaq.NodeRouter.dispatch(event).response
    end

    test "returns ingress_teardown_failed when stop succeeds but webhook deletion fails" do
      config =
        insert_channel_config(%{
          settings: %{"jido_chat" => %{"ingress" => %{"mode" => "webhook"}}}
        })

      bridge_id = "#{config.provider}_#{config.id}"

      on_exit(fn ->
        _ = JidoChatBridge.stop_runtime(config)
      end)

      assert :ok = JidoChatBridge.start_runtime(config)
      assert {:ok, _state_pid} = Supervisor.lookup_state_pid(bridge_id)

      Process.put(:stub_list_ingress_subscriptions_result, {:ok, [%{subscription_id: "sub-1"}]})
      Process.put(:stub_delete_ingress_subscription_result, {:error, :delete_failed})

      disabled = config |> ChannelConfig.changeset(%{enabled: false}) |> Repo.update!()

      assert {:error, {:ingress_teardown_failed, :delete_failed}} =
               JidoChatBridge.sync_runtime(config, disabled)

      assert {:error, :not_running} = Supervisor.lookup_runtime(bridge_id)
    end

    test "returns stop_runtime error when stop fails even if teardown fails" do
      previous_supervisor = Application.get_env(:zaq, :chat_bridge_supervisor_module)

      Application.put_env(:zaq, :chat_bridge_supervisor_module, StubSupervisorStopError)

      on_exit(fn ->
        if previous_supervisor do
          Application.put_env(:zaq, :chat_bridge_supervisor_module, previous_supervisor)
        else
          Application.delete_env(:zaq, :chat_bridge_supervisor_module)
        end
      end)

      config =
        insert_channel_config(%{
          settings: %{"jido_chat" => %{"ingress" => %{"mode" => "webhook"}}}
        })

      disabled = config |> ChannelConfig.changeset(%{enabled: false}) |> Repo.update!()

      Process.put(:stub_delete_ingress_subscription_result, {:error, :delete_failed})

      assert {:error, :stop_failed} = JidoChatBridge.sync_runtime(config, disabled)
      assert_received {:list_ingress_subscriptions, _, _}
      refute_received {:delete_ingress_subscription, _, _, _}
      assert Process.get(:stub_delete_ingress_subscription_result) == {:error, :delete_failed}
    end

    test "wraps ensure_ingress_subscription failure on enable path" do
      config =
        insert_channel_config(%{
          settings: %{"jido_chat" => %{"ingress" => %{"mode" => "webhook"}}}
        })

      Process.put(:stub_ensure_ingress_subscription_result, {:error, :boom})

      assert {:error, {:ingress_ensure_failed, :boom}} = JidoChatBridge.sync_runtime(nil, config)
    end

    test "preserves listing errors during teardown and does not delete" do
      config =
        insert_channel_config(%{
          settings: %{"jido_chat" => %{"ingress" => %{"mode" => "webhook"}}}
        })

      Process.put(:stub_list_ingress_subscriptions_result, {:error, :timeout})

      assert {:error, :timeout} = JidoChatBridge.delete_ingress_subscription(config, %{})
      assert_received {:list_ingress_subscriptions, _, _}
      refute_received {:delete_ingress_subscription, _, _, _}
    end
  end

  describe "channel_ingress_status/1" do
    test "returns unsupported status for unknown ingress mode" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: Zaq.Channels.JidoChatBridge,
          adapter: StubAdapterListenerOpts,
          ingress_mode: :custom_mode
        }
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      assert {:ok, %{status: :unsupported, mode: "custom_mode", summary: summary}} =
               JidoChatBridge.channel_ingress_status(%{provider: "mattermost"})

      assert summary == "Ingress mode is not supported"
    end

    test "listener mode returns upstream lookup error" do
      previous_channels = Application.get_env(:zaq, :channels, %{})
      previous_supervisor = Application.get_env(:zaq, :chat_bridge_supervisor_module)

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: Zaq.Channels.JidoChatBridge,
          adapter: StubAdapterListenerOpts,
          ingress_mode: :websocket
        }
      })

      Application.put_env(:zaq, :chat_bridge_supervisor_module, StubSupervisorRuntimeLookup)
      Process.put(:stub_lookup_runtime_result, {:error, :db_down})

      on_exit(fn ->
        Application.put_env(:zaq, :channels, previous_channels)

        if previous_supervisor do
          Application.put_env(:zaq, :chat_bridge_supervisor_module, previous_supervisor)
        else
          Application.delete_env(:zaq, :chat_bridge_supervisor_module)
        end

        Process.delete(:stub_lookup_runtime_result)
      end)

      assert {:error, :db_down} =
               JidoChatBridge.channel_ingress_status(%{
                 provider: "mattermost",
                 url: "https://mattermost.example.com",
                 token: "plain-token"
               })
    end

    test "listener mode reports pending when runtime is alive without success signal" do
      previous_channels = Application.get_env(:zaq, :channels, %{})
      previous_supervisor = Application.get_env(:zaq, :chat_bridge_supervisor_module)

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: Zaq.Channels.JidoChatBridge,
          adapter: StubAdapterListenerOpts,
          ingress_mode: :websocket
        }
      })

      Application.put_env(:zaq, :chat_bridge_supervisor_module, StubSupervisorRuntimeLookup)

      dead_listener =
        spawn(fn ->
          receive do
            :never -> :ok
          end
        end)

      Process.exit(dead_listener, :kill)
      refute Process.alive?(dead_listener)

      Process.put(
        :stub_lookup_runtime_result,
        {:ok, %{listener_pids: [dead_listener], state_pid: self()}}
      )

      on_exit(fn ->
        Application.put_env(:zaq, :channels, previous_channels)

        if previous_supervisor do
          Application.put_env(:zaq, :chat_bridge_supervisor_module, previous_supervisor)
        else
          Application.delete_env(:zaq, :chat_bridge_supervisor_module)
        end

        Process.delete(:stub_lookup_runtime_result)
      end)

      assert {:ok, %{status: :pending, details: details}} =
               JidoChatBridge.channel_ingress_status(%{
                 provider: "mattermost",
                 url: "https://mattermost.example.com",
                 token: "plain-token"
               })

      assert details.state_alive == true
      assert details.listeners_alive == 0
    end

    test "listener mode reports ok when listener authentication is ok" do
      previous_channels = Application.get_env(:zaq, :channels, %{})
      previous_supervisor = Application.get_env(:zaq, :chat_bridge_supervisor_module)

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: Zaq.Channels.JidoChatBridge,
          adapter: StubAdapterListenerOpts,
          ingress_mode: :websocket
        }
      })

      Application.put_env(:zaq, :chat_bridge_supervisor_module, StubSupervisorRuntimeLookup)

      listener =
        spawn(fn ->
          receive do
            {:auth_status, from, ref} -> send(from, {ref, :ok})
          end
        end)

      Process.put(
        :stub_lookup_runtime_result,
        {:ok, %{listener_pids: [listener], state_pid: self()}}
      )

      on_exit(fn ->
        if Process.alive?(listener), do: Process.exit(listener, :kill)
        Application.put_env(:zaq, :channels, previous_channels)

        if previous_supervisor do
          Application.put_env(:zaq, :chat_bridge_supervisor_module, previous_supervisor)
        else
          Application.delete_env(:zaq, :chat_bridge_supervisor_module)
        end

        Process.delete(:stub_lookup_runtime_result)
      end)

      assert {:ok, %{status: :ok, summary: "Ingress listener authenticated"}} =
               JidoChatBridge.channel_ingress_status(%{
                 provider: "mattermost",
                 url: "https://mattermost.example.com",
                 token: "plain-token"
               })
    end

    test "listener mode surfaces recorded listener crash error" do
      previous_channels = Application.get_env(:zaq, :channels, %{})
      previous_supervisor = Application.get_env(:zaq, :chat_bridge_supervisor_module)
      previous_bridge_env = Application.get_env(:zaq, Zaq.Channels.JidoChatBridge)

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: Zaq.Channels.JidoChatBridge,
          adapter: StubAdapterListenerOpts,
          ingress_mode: :websocket
        }
      })

      Application.put_env(:zaq, :chat_bridge_supervisor_module, StubSupervisorRuntimeLookup)
      Application.put_env(:zaq, Zaq.Channels.JidoChatBridge, state_module: StubStateStatus)

      config = %{
        id: 42,
        provider: "mattermost",
        url: "https://mattermost.example.com",
        token: "plain-token"
      }

      bridge_id = "mattermost_42"

      Process.put(
        :stub_lookup_runtime_result,
        {:ok, %{listener_pids: [self()], state_pid: self()}}
      )

      Process.put(:stub_lookup_state_pid_result, {:ok, self()})

      Process.put(:stub_ingress_status, %{
        status: :error,
        summary: "Ingress listener connection failed",
        reason: :unauthorized
      })

      on_exit(fn ->
        Application.put_env(:zaq, :channels, previous_channels)

        if previous_bridge_env do
          Application.put_env(:zaq, Zaq.Channels.JidoChatBridge, previous_bridge_env)
        else
          Application.delete_env(:zaq, Zaq.Channels.JidoChatBridge)
        end

        if previous_supervisor do
          Application.put_env(:zaq, :chat_bridge_supervisor_module, previous_supervisor)
        else
          Application.delete_env(:zaq, :chat_bridge_supervisor_module)
        end

        Process.delete(:stub_lookup_runtime_result)
        Process.delete(:stub_lookup_state_pid_result)
        Process.delete(:stub_ingress_status)
      end)

      assert {:ok, %{status: :error, reason: :unauthorized, details: %{bridge_id: ^bridge_id}}} =
               JidoChatBridge.channel_ingress_status(config)
    end

    test "listener status supports string errors and wraps scalar details" do
      previous_channels = Application.get_env(:zaq, :channels, %{})
      previous_supervisor = Application.get_env(:zaq, :chat_bridge_supervisor_module)
      previous_bridge = Application.get_env(:zaq, Zaq.Channels.JidoChatBridge)

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: JidoChatBridge,
          adapter: StubAdapterListenerOpts,
          ingress_mode: :websocket
        }
      })

      Application.put_env(:zaq, :chat_bridge_supervisor_module, StubSupervisorRuntimeLookup)
      Application.put_env(:zaq, Zaq.Channels.JidoChatBridge, state_module: StubStateStatus)
      Process.put(:stub_lookup_runtime_result, {:ok, %{listener_pids: [], state_pid: self()}})
      Process.put(:stub_ingress_status, %{"status" => "error", "details" => :unauthorized})

      on_exit(fn ->
        Application.put_env(:zaq, :channels, previous_channels)
        restore_supervisor(previous_supervisor)

        if previous_bridge,
          do: Application.put_env(:zaq, Zaq.Channels.JidoChatBridge, previous_bridge),
          else: Application.delete_env(:zaq, Zaq.Channels.JidoChatBridge)

        Process.delete(:stub_lookup_runtime_result)
        Process.delete(:stub_ingress_status)
      end)

      assert {:ok,
              %{
                "status" => "error",
                "details" => :unauthorized,
                details: %{bridge_id: "mattermost_1"}
              }} =
               JidoChatBridge.channel_ingress_status(%{provider: "mattermost", id: 1})

      Process.put(:stub_ingress_status, %{status: :error, details: :unauthorized})

      assert {:ok,
              %{status: :error, details: %{details: :unauthorized, bridge_id: "mattermost_1"}}} =
               JidoChatBridge.channel_ingress_status(%{provider: "mattermost", id: 1})
    end

    test "listener status preserves non-error recorded status" do
      previous_channels = Application.get_env(:zaq, :channels, %{})
      previous_supervisor = Application.get_env(:zaq, :chat_bridge_supervisor_module)
      previous_bridge = Application.get_env(:zaq, Zaq.Channels.JidoChatBridge)

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: JidoChatBridge,
          adapter: StubAdapterListenerOpts,
          ingress_mode: :websocket
        }
      })

      Application.put_env(:zaq, :chat_bridge_supervisor_module, StubSupervisorRuntimeLookup)
      Application.put_env(:zaq, Zaq.Channels.JidoChatBridge, state_module: StubStateStatus)
      Process.put(:stub_lookup_runtime_result, {:ok, %{listener_pids: [], state_pid: self()}})
      Process.put(:stub_ingress_status, %{status: :connected, details: %{connected_at: 1}})

      on_exit(fn ->
        Application.put_env(:zaq, :channels, previous_channels)
        restore_supervisor(previous_supervisor)

        if previous_bridge,
          do: Application.put_env(:zaq, Zaq.Channels.JidoChatBridge, previous_bridge),
          else: Application.delete_env(:zaq, Zaq.Channels.JidoChatBridge)

        Process.delete(:stub_lookup_runtime_result)
        Process.delete(:stub_ingress_status)
      end)

      assert {:ok, %{status: :connected, details: %{connected_at: 1, bridge_id: "mattermost_1"}}} =
               JidoChatBridge.channel_ingress_status(%{provider: "mattermost", id: 1})
    end

    test "listener status reports runtime not alive without state or listeners" do
      previous_channels = Application.get_env(:zaq, :channels, %{})
      previous_supervisor = Application.get_env(:zaq, :chat_bridge_supervisor_module)

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: JidoChatBridge,
          adapter: StubAdapterListenerOpts,
          ingress_mode: :websocket
        }
      })

      Application.put_env(:zaq, :chat_bridge_supervisor_module, StubSupervisorRuntimeLookup)
      Process.put(:stub_lookup_runtime_result, {:ok, %{listener_pids: [], state_pid: nil}})

      on_exit(fn ->
        Application.put_env(:zaq, :channels, previous_channels)
        restore_supervisor(previous_supervisor)
        Process.delete(:stub_lookup_runtime_result)
      end)

      assert {:ok,
              %{status: :error, reason: :runtime_not_alive, details: %{bridge_id: "mattermost_1"}}} =
               JidoChatBridge.channel_ingress_status(%{provider: "mattermost", id: 1})
    end

    test "webhook status returns warning when no subscriptions" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: Zaq.Channels.JidoChatBridge,
          adapter: StubAdapterWebhookIngress,
          ingress_mode: :webhook
        }
      })

      Process.put(:stub_list_ingress_subscriptions_result, {:ok, []})

      on_exit(fn ->
        Application.put_env(:zaq, :channels, previous)
        Process.delete(:stub_list_ingress_subscriptions_result)
      end)

      assert {:ok, %{status: :warning, reason: :not_configured, details: %{count: 0}}} =
               JidoChatBridge.channel_ingress_status(%{
                 provider: "mattermost",
                 url: "https://mattermost.example.com",
                 token: "plain-token"
               })
    end

    test "webhook status returns ok with one subscription unchanged" do
      previous = Application.get_env(:zaq, :channels, %{})
      subscriptions = [%{subscription_id: "sub-1", target_url: "https://target"}]

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: JidoChatBridge,
          adapter: StubAdapterWebhookIngress,
          ingress_mode: :webhook
        }
      })

      Process.put(:stub_list_ingress_subscriptions_result, {:ok, subscriptions})

      on_exit(fn ->
        Application.put_env(:zaq, :channels, previous)
        Process.delete(:stub_list_ingress_subscriptions_result)
      end)

      assert {:ok, %{status: :ok, details: %{subscriptions: ^subscriptions, count: 1}}} =
               JidoChatBridge.channel_ingress_status(%{
                 provider: "mattermost",
                 url: "url",
                 token: "token"
               })
    end

    test "webhook status returns unsupported when listing unsupported" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: Zaq.Channels.JidoChatBridge,
          adapter: StubAdapterWebhookIngress,
          ingress_mode: :webhook
        }
      })

      Process.put(:stub_list_ingress_subscriptions_result, {:error, :unsupported})

      on_exit(fn ->
        Application.put_env(:zaq, :channels, previous)
        Process.delete(:stub_list_ingress_subscriptions_result)
      end)

      assert {:ok, %{status: :unsupported}} =
               JidoChatBridge.channel_ingress_status(%{
                 provider: "mattermost",
                 url: "https://mattermost.example.com",
                 token: "plain-token"
               })
    end

    test "webhook status surfaces listing error" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: Zaq.Channels.JidoChatBridge,
          adapter: StubAdapterWebhookIngress,
          ingress_mode: :webhook
        }
      })

      Process.put(:stub_list_ingress_subscriptions_result, {:error, :timeout})

      on_exit(fn ->
        Application.put_env(:zaq, :channels, previous)
        Process.delete(:stub_list_ingress_subscriptions_result)
      end)

      assert {:ok, %{status: :error, reason: :timeout}} =
               JidoChatBridge.channel_ingress_status(%{
                 provider: "mattermost",
                 url: "https://mattermost.example.com",
                 token: "plain-token"
               })
    end

    test "webhook status handles unexpected listing payload" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: Zaq.Channels.JidoChatBridge,
          adapter: StubAdapterWebhookIngress,
          ingress_mode: :webhook
        }
      })

      Process.put(:stub_list_ingress_subscriptions_result, :unexpected)

      on_exit(fn ->
        Application.put_env(:zaq, :channels, previous)
        Process.delete(:stub_list_ingress_subscriptions_result)
      end)

      assert {:ok, %{status: :error, reason: {:unexpected_result, :unexpected}}} =
               JidoChatBridge.channel_ingress_status(%{
                 provider: "mattermost",
                 url: "https://mattermost.example.com",
                 token: "plain-token"
               })
    end
  end

  describe "ingress subscription APIs" do
    setup do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: Zaq.Channels.JidoChatBridge,
          adapter: StubAdapterWebhookIngress,
          ingress_mode: :webhook
        }
      })

      on_exit(fn ->
        Application.put_env(:zaq, :channels, previous)

        for key <- [
              :stub_delete_ingress_subscription_result,
              :stub_ensure_ingress_subscription_result,
              :stub_list_ingress_subscriptions_result
            ] do
          Process.delete(key)
        end
      end)
    end

    test "list_ingress_subscriptions/2 delegates with computed opts" do
      previous_base_url = Zaq.System.get_global_base_url()
      :ok = Zaq.System.set_global_base_url("https://zaq.example/base/")

      on_exit(fn -> :ok = Zaq.System.set_global_base_url(previous_base_url) end)

      config =
        insert_channel_config(%{
          token: "plain-token",
          settings: %{"jido_chat" => %{"ingress" => %{"mode" => "webhook"}}}
        })

      Process.put(:stub_list_ingress_subscriptions_result, {:ok, [%{subscription_id: "sub-1"}]})

      assert {:ok, [%{subscription_id: "sub-1"}]} =
               JidoChatBridge.list_ingress_subscriptions(config, %{})

      assert_received {:list_ingress_subscriptions, bridge_id, opts}
      assert bridge_id == "#{config.provider}_#{config.id}"
      assert opts[:token] == "plain-token"
      assert opts[:bridge_config][:credentials][:token] == "plain-token"

      assert opts[:target_url] ==
               "https://zaq.example/base/channels/webhook/conversation/mattermost/#{config.id}"
    end

    test "delete_ingress_subscription/2 uses explicit subscription_id" do
      config =
        insert_channel_config(%{
          settings: %{"jido_chat" => %{"ingress" => %{"mode" => "webhook"}}}
        })

      Process.put(:stub_delete_ingress_subscription_result, {:ok, %{deleted: "sub-1"}})

      assert {:ok, %{deleted: "sub-1"}} =
               JidoChatBridge.delete_ingress_subscription(config, %{"subscription_id" => "sub-1"})

      assert_received {:delete_ingress_subscription, bridge_id, "sub-1", _opts}
      assert bridge_id == "#{config.provider}_#{config.id}"
      refute_received {:list_ingress_subscriptions, _, _}
    end

    test "delete_ingress_subscription/2 derives subscription_id from first listed subscription" do
      config =
        insert_channel_config(%{
          settings: %{"jido_chat" => %{"ingress" => %{"mode" => "webhook"}}}
        })

      Process.put(
        :stub_list_ingress_subscriptions_result,
        {:ok, [%{subscription_id: "sub-from-list"}]}
      )

      Process.put(:stub_delete_ingress_subscription_result, {:ok, %{deleted: "sub-from-list"}})

      assert {:ok, %{deleted: "sub-from-list"}} =
               JidoChatBridge.delete_ingress_subscription(config, %{})

      assert_received {:list_ingress_subscriptions, bridge_id, _opts}
      assert_received {:delete_ingress_subscription, ^bridge_id, "sub-from-list", _opts}
    end

    test "delete_ingress_subscription/2 is idempotent when list is empty/invalid" do
      config =
        insert_channel_config(%{
          settings: %{"jido_chat" => %{"ingress" => %{"mode" => "webhook"}}}
        })

      Process.put(:stub_list_ingress_subscriptions_result, {:ok, []})

      assert {:ok, %{type: :ingress_webhook, deleted: false, reason: :missing_subscription_id}} =
               JidoChatBridge.delete_ingress_subscription(config, %{})

      assert_received {:list_ingress_subscriptions, _bridge_id, _opts}
    end
  end

  describe "webhook target URL and capability coercion" do
    test "ingress opts uses global base URL when target_url absent" do
      previous = Application.get_env(:zaq, :channels, %{})
      previous_base_url = Zaq.System.get_global_base_url()

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: Zaq.Channels.JidoChatBridge,
          adapter: StubAdapterWebhookIngress,
          ingress_mode: :webhook
        }
      })

      :ok = Zaq.System.set_global_base_url("https://zaq.example/")

      on_exit(fn ->
        Application.put_env(:zaq, :channels, previous)
        :ok = Zaq.System.set_global_base_url(previous_base_url)
      end)

      config =
        insert_channel_config(%{
          token: "plain-token",
          settings: %{"jido_chat" => %{"ingress" => %{"mode" => "webhook"}}}
        })

      Process.put(:stub_list_ingress_subscriptions_result, {:ok, []})

      assert {:ok, []} = JidoChatBridge.list_ingress_subscriptions(config, %{})
      assert_received {:list_ingress_subscriptions, _bridge_id, opts}

      assert opts[:target_url] ==
               "https://zaq.example/channels/webhook/conversation/mattermost/#{config.id}"
    end

    test "capability_snapshot resolves public capabilities from adapter matrix" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: Zaq.Channels.JidoChatBridge,
          adapter: StubAdapterCapabilitiesNativeOnly,
          ingress_mode: :gateway
        }
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      assert {:ok, %{resolved: resolved}} =
               JidoChatBridge.capability_snapshot(%{provider: "mattermost"})

      assert resolved[:typing] == :native
      refute Map.has_key?(resolved, :file)
      refute Map.has_key?(resolved, :audio)
    end
  end

  describe "start_runtime/1 and stop_runtime/1 error normalization" do
    test "start_runtime/1 refreshes existing runtime instead of failing when already running" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{
          bridge: Zaq.Channels.JidoChatBridge,
          adapter: StubAdapterListenerOpts,
          ingress_mode: :websocket
        }
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      config = insert_channel_config(%{})

      on_exit(fn ->
        _ = JidoChatBridge.stop_runtime(config)
      end)

      assert :ok = JidoChatBridge.start_runtime(config)
      assert_received {:listener_child_specs_opts, _opts}

      assert :ok = JidoChatBridge.start_runtime(%{config | token: "updated-token"})
      refute_received {:listener_child_specs_opts, _opts}

      {:ok, state_pid} = Supervisor.lookup_state_pid("#{config.provider}_#{config.id}")
      state = :sys.get_state(state_pid)
      assert state.config.token == "updated-token"
    end

    test "start_runtime/1 normalizes already_running races to :ok" do
      previous_channels = Application.get_env(:zaq, :channels, %{})
      previous = Application.get_env(:zaq, :chat_bridge_supervisor_module)

      Application.put_env(:zaq, :channels, %{
        mattermost: %{bridge: Zaq.Channels.JidoChatBridge, adapter: StubAdapterListenerOpts}
      })

      Application.put_env(:zaq, :chat_bridge_supervisor_module, StubSupervisorAlreadyRunning)

      on_exit(fn ->
        Application.put_env(:zaq, :channels, previous_channels)

        if previous do
          Application.put_env(:zaq, :chat_bridge_supervisor_module, previous)
        else
          Application.delete_env(:zaq, :chat_bridge_supervisor_module)
        end
      end)

      config = %{
        id: System.unique_integer([:positive]),
        provider: "mattermost",
        url: "https://mm.example.com",
        token: "tok",
        settings: %{"jido_chat" => %{"bot_name" => "zaq", "bot_user_id" => "bot-1"}}
      }

      assert :ok = JidoChatBridge.start_runtime(config)
    end

    test "start_runtime/1 returns forwarded errors" do
      previous = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{bridge: Zaq.Channels.JidoChatBridge, adapter: StubAdapterListenerError}
      })

      on_exit(fn -> Application.put_env(:zaq, :channels, previous) end)

      config = %{
        id: System.unique_integer([:positive]),
        provider: "mattermost",
        url: "https://mm.example.com",
        token: "tok",
        settings: %{"jido_chat" => %{"bot_name" => "zaq", "bot_user_id" => "bot-1"}}
      }

      assert {:error, :listener_boot_failed} = JidoChatBridge.start_runtime(config)
    end

    test "stop_runtime/1 returns :ok when runtime is not running" do
      config = %{
        id: System.unique_integer([:positive]),
        provider: "mattermost",
        url: "https://mm.example.com",
        token: "tok",
        settings: %{"jido_chat" => %{"bot_name" => "zaq", "bot_user_id" => "bot-1"}}
      }

      assert :ok = JidoChatBridge.stop_runtime(config)
    end

    test "stop_runtime/1 propagates unexpected stop errors" do
      previous = Application.get_env(:zaq, :chat_bridge_supervisor_module)

      Application.put_env(:zaq, :chat_bridge_supervisor_module, StubSupervisorStopError)

      on_exit(fn ->
        if previous do
          Application.put_env(:zaq, :chat_bridge_supervisor_module, previous)
        else
          Application.delete_env(:zaq, :chat_bridge_supervisor_module)
        end
      end)

      config = %{
        id: System.unique_integer([:positive]),
        provider: "mattermost",
        url: "https://mm.example.com",
        token: "tok",
        settings: %{"jido_chat" => %{"bot_name" => "zaq", "bot_user_id" => "bot-1"}}
      }

      assert {:error, :stop_failed} = JidoChatBridge.stop_runtime(config)
    end
  end

  describe "provider atom resolution" do
    test "from_listener/3 returns missing_provider_atom for unsupported providers" do
      incoming = %{"type" => "message", "text" => "hello"}

      assert {:error, :missing_provider_atom} =
               JidoChatBridge.from_listener(%{provider: "no-such-provider"}, incoming, [])
    end

    test "provider_atom_from_config/1 returns missing_provider_atom for unknown binary providers" do
      assert {:error, :missing_provider_atom} =
               JidoChatBridge.provider_atom_from_config(%{provider: "no-such-provider"})
    end

    test "provider_atom_from_config/1 returns missing_provider_atom for non-binary providers" do
      assert {:error, :missing_provider_atom} =
               JidoChatBridge.provider_atom_from_config(%{provider: 123})
    end
  end

  describe "handle_webhook/2" do
    test "routes conversation webhook through chat request pipeline" do
      Process.register(self(), :bridge_test_observer)

      previous_channels = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{bridge: Zaq.Channels.JidoChatBridge, adapter: StubAdapterListenerOpts}
      })

      Application.put_env(:zaq, :chat_bridge_chat_module, StubChatModule)

      on_exit(fn ->
        if Process.whereis(:bridge_test_observer), do: Process.unregister(:bridge_test_observer)
        Application.put_env(:zaq, :channels, previous_channels)
        Application.delete_env(:zaq, :chat_bridge_chat_module)
      end)

      config = %{
        id: System.unique_integer([:positive]),
        provider: "mattermost",
        url: "https://mm.example.com",
        token: "tok",
        settings: %{"jido_chat" => %{"bot_name" => "zaq", "bot_user_id" => "bot-1"}}
      }

      payload = %{
        "method" => "POST",
        "path" => "/channels/webhook/conversation/mattermost",
        "headers" => %{"x-test" => "1"},
        "payload" => %{"event" => "message"},
        "query" => %{"challenge" => "abc"},
        "raw" => "{}"
      }

      assert {:ok, %{handled: true, provider: "mattermost", webhook_response: webhook_response}} =
               JidoChatBridge.handle_webhook(config, payload)

      assert webhook_response == %{status: 204, headers: %{"x-webhook" => "ok"}, body: "accepted"}

      assert_received {:handle_webhook_request_called, _chat, :mattermost, request, _opts}
      assert request.payload == %{"event" => "message"}
      assert request.query == %{"challenge" => "abc"}
      assert request.raw == "{}"
    end

    test "normalizes unexpected webhook state results" do
      Process.register(self(), :bridge_test_observer)

      previous_channels = Application.get_env(:zaq, :channels, %{})
      previous_bridge_cfg = Application.get_env(:zaq, Zaq.Channels.JidoChatBridge, [])

      Application.put_env(:zaq, :channels, %{
        mattermost: %{bridge: Zaq.Channels.JidoChatBridge, adapter: StubAdapterListenerOpts}
      })

      Application.put_env(:zaq, Zaq.Channels.JidoChatBridge,
        state_module: StubWebhookStateUnexpected
      )

      on_exit(fn ->
        if Process.whereis(:bridge_test_observer), do: Process.unregister(:bridge_test_observer)
        Application.put_env(:zaq, :channels, previous_channels)
        Application.put_env(:zaq, Zaq.Channels.JidoChatBridge, previous_bridge_cfg)
      end)

      config = %{
        id: System.unique_integer([:positive]),
        provider: "mattermost",
        url: "https://mm.example.com",
        token: "tok",
        settings: %{"jido_chat" => %{"bot_name" => "zaq", "bot_user_id" => "bot-1"}}
      }

      payload = %{
        "method" => "POST",
        "path" => "/channels/webhook/conversation/mattermost",
        "headers" => %{"x-test" => "1"},
        "payload" => %{"event" => "message"}
      }

      assert {:error, {:unexpected_webhook_result, :unexpected}} =
               JidoChatBridge.handle_webhook(config, payload)
    end

    test "propagates runtime startup errors" do
      previous_channels = Application.get_env(:zaq, :channels, %{})
      previous_bridge_cfg = Application.get_env(:zaq, Zaq.Channels.JidoChatBridge, [])
      previous_supervisor = Application.get_env(:zaq, :chat_bridge_supervisor_module)

      Application.put_env(:zaq, :channels, %{
        mattermost: %{bridge: Zaq.Channels.JidoChatBridge, adapter: StubAdapterListenerOpts}
      })

      Application.put_env(:zaq, Zaq.Channels.JidoChatBridge, state_module: StubWebhookStateError)

      Application.put_env(:zaq, :chat_bridge_supervisor_module, StubSupervisorStartError)

      on_exit(fn ->
        Application.put_env(:zaq, :channels, previous_channels)
        Application.put_env(:zaq, Zaq.Channels.JidoChatBridge, previous_bridge_cfg)
        restore_supervisor(previous_supervisor)
      end)

      config = %{
        id: System.unique_integer([:positive]),
        provider: "mattermost",
        url: "https://mm.example.com",
        token: "tok",
        settings: %{"jido_chat" => %{"bot_name" => "zaq", "bot_user_id" => "bot-1"}}
      }

      payload = %{"payload" => %{"event" => "message"}}

      assert {:error, :start_failed} = JidoChatBridge.handle_webhook(config, payload)
      assert_received {:lookup_state_pid_called, _}
      assert_received {:start_runtime_called, _}
    end

    test "restarts runtime when refresh_config fails and start succeeds" do
      previous_channels = Application.get_env(:zaq, :channels, %{})
      previous_bridge_cfg = Application.get_env(:zaq, Zaq.Channels.JidoChatBridge, [])
      previous_supervisor = Application.get_env(:zaq, :chat_bridge_supervisor_module)

      Application.put_env(:zaq, :channels, %{
        mattermost: %{bridge: Zaq.Channels.JidoChatBridge, adapter: StubAdapterListenerOpts}
      })

      Application.put_env(:zaq, Zaq.Channels.JidoChatBridge,
        state_module: StubWebhookStateRefresh
      )

      Application.put_env(:zaq, :chat_bridge_supervisor_module, StubSupervisorRefreshRestartOk)

      on_exit(fn ->
        Application.put_env(:zaq, :channels, previous_channels)
        Application.put_env(:zaq, Zaq.Channels.JidoChatBridge, previous_bridge_cfg)
        restore_supervisor(previous_supervisor)
      end)

      config = %{
        id: System.unique_integer([:positive]),
        provider: "mattermost",
        url: "https://mm.example.com",
        token: "tok",
        settings: %{"jido_chat" => %{"bot_name" => "zaq", "bot_user_id" => "bot-1"}}
      }

      payload = %{"payload" => %{"event" => "message"}}

      assert {:ok, %{handled: true, provider: "mattermost", webhook_response: webhook_response}} =
               JidoChatBridge.handle_webhook(config, payload)

      assert is_map(webhook_response)
      assert webhook_response.status in [200, 202]
      assert_received {:lookup_state_pid_called, _}
      assert_received {:refresh_config_called, _, _}
      assert_received {:start_runtime_called, _}
      assert_received {:process_webhook_request_called, _, _, _}
    end

    test "restarts runtime when stop_bridge_runtime reports not_running" do
      previous_channels = Application.get_env(:zaq, :channels, %{})
      previous_bridge_cfg = Application.get_env(:zaq, Zaq.Channels.JidoChatBridge, [])
      previous_supervisor = Application.get_env(:zaq, :chat_bridge_supervisor_module)

      Application.put_env(:zaq, :channels, %{
        mattermost: %{bridge: Zaq.Channels.JidoChatBridge, adapter: StubAdapterListenerOpts}
      })

      Application.put_env(:zaq, Zaq.Channels.JidoChatBridge,
        state_module: StubWebhookStateRefresh
      )

      Application.put_env(
        :zaq,
        :chat_bridge_supervisor_module,
        StubSupervisorRefreshRestartNotRunning
      )

      on_exit(fn ->
        Application.put_env(:zaq, :channels, previous_channels)
        Application.put_env(:zaq, Zaq.Channels.JidoChatBridge, previous_bridge_cfg)
        restore_supervisor(previous_supervisor)
      end)

      config = %{
        id: System.unique_integer([:positive]),
        provider: "mattermost",
        url: "https://mm.example.com",
        token: "tok",
        settings: %{"jido_chat" => %{"bot_name" => "zaq", "bot_user_id" => "bot-1"}}
      }

      payload = %{"payload" => %{"event" => "message"}}

      assert {:ok, %{handled: true, provider: "mattermost", webhook_response: webhook_response}} =
               JidoChatBridge.handle_webhook(config, payload)

      assert is_map(webhook_response)
      assert webhook_response.status in [200, 202]
      assert_received {:lookup_state_pid_called, _}
      assert_received {:refresh_config_called, _, _}
      assert_received {:stop_bridge_runtime_called, _, _}
      assert_received {:start_runtime_called, _}
      assert_received {:process_webhook_request_called, _, _, _}
    end

    test "propagates unexpected restart errors" do
      previous_channels = Application.get_env(:zaq, :channels, %{})
      previous_bridge_cfg = Application.get_env(:zaq, Zaq.Channels.JidoChatBridge, [])
      previous_supervisor = Application.get_env(:zaq, :chat_bridge_supervisor_module)

      Application.put_env(:zaq, :channels, %{
        mattermost: %{bridge: Zaq.Channels.JidoChatBridge, adapter: StubAdapterListenerOpts}
      })

      Application.put_env(:zaq, Zaq.Channels.JidoChatBridge,
        state_module: StubWebhookStateRefresh
      )

      Application.put_env(:zaq, :chat_bridge_supervisor_module, StubSupervisorRefreshRestartError)

      on_exit(fn ->
        Application.put_env(:zaq, :channels, previous_channels)
        Application.put_env(:zaq, Zaq.Channels.JidoChatBridge, previous_bridge_cfg)
        restore_supervisor(previous_supervisor)
      end)

      config = %{
        id: System.unique_integer([:positive]),
        provider: "mattermost",
        url: "https://mm.example.com",
        token: "tok",
        settings: %{"jido_chat" => %{"bot_name" => "zaq", "bot_user_id" => "bot-1"}}
      }

      payload = %{"payload" => %{"event" => "message"}}

      assert {:error, :stop_failed} = JidoChatBridge.handle_webhook(config, payload)
      assert_received {:lookup_state_pid_called, _}
      assert_received {:refresh_config_called, _, _}
      assert_received {:stop_bridge_runtime_called, _, _}
    end
  end

  describe "webhook payload normalization helpers" do
    test "webhook_request_from_payload/2 decodes binary query strings" do
      request =
        JidoChatBridge.webhook_request_from_payload(%{"query" => "a=1&b=two"}, :mattermost)

      assert request.query == %{"a" => "1", "b" => "two"}
    end

    test "webhook_request_from_payload/2 defaults query to empty map for unsupported input" do
      request = JidoChatBridge.webhook_request_from_payload(%{"query" => 123}, :mattermost)
      assert request.query == %{}

      request = JidoChatBridge.webhook_request_from_payload(%{"query" => nil}, :mattermost)
      assert request.query == %{}
    end

    test "normalize_webhook_response_payload/1 defaults invalid input" do
      assert JidoChatBridge.normalize_webhook_response_payload(:invalid) ==
               %{status: 200, headers: %{}, body: ""}

      assert JidoChatBridge.normalize_webhook_response_payload(nil) ==
               %{status: 200, headers: %{}, body: ""}
    end
  end

  defp insert_channel_config(attrs) do
    defaults = %{
      name: "Mattermost Config #{System.unique_integer([:positive])}",
      provider: "mattermost",
      kind: "retrieval",
      url: "https://mattermost.example.com",
      token: "test-token",
      enabled: true,
      settings: %{}
    }

    %ChannelConfig{}
    |> ChannelConfig.changeset(Map.merge(defaults, attrs))
    |> Repo.insert!()
  end

  defp insert_retrieval_channel(config_id, attrs) do
    defaults = %{channel_config_id: config_id, active: true}

    attrs = Map.new(attrs)

    %RetrievalChannel{}
    |> RetrievalChannel.changeset(Map.merge(defaults, attrs))
    |> Repo.insert!()
  end

  defp insert_provider_routing_rule(config, agent) do
    {:ok, rule} =
      IncomingMessageRouting.upsert_rule(%{channel_config_id: config.id}, %{
        routing_mode: :agent,
        configured_agent_id: agent.id
      })

    rule
  end

  defp insert_channel_routing_rule(channel, agent) do
    Repo.insert!(%IncomingMessageRoutingRule{
      channel_config_id: channel.channel_config_id,
      retrieval_channel_id: channel.id,
      routing_mode: :agent,
      configured_agent_id: agent.id
    })
  end

  defp insert_configured_agent(active, conversation_enabled \\ true) do
    unique = System.unique_integer([:positive, :monotonic])

    credential =
      SystemConfigFixtures.ai_credential_fixture(%{
        name: "Bridge Credential #{unique}",
        provider: "openai",
        endpoint: "https://api.openai.com/v1"
      })

    {:ok, agent} =
      Zaq.Agent.create_agent(%{
        name: "Bridge Agent #{unique}",
        description: "",
        job: "Route bridge traffic",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: conversation_enabled,
        active: active,
        advanced_options: %{}
      })

    agent
  end

  defp restore_supervisor(nil), do: Application.delete_env(:zaq, :chat_bridge_supervisor_module)

  defp restore_supervisor(value),
    do: Application.put_env(:zaq, :chat_bridge_supervisor_module, value)

  defp streamed_reply("/v1/chat/completions", text, model) do
    chunk =
      Jason.encode!(%{
        "id" => "chatcmpl-test",
        "object" => "chat.completion.chunk",
        "model" => model,
        "choices" => [%{"index" => 0, "delta" => %{"content" => text}, "finish_reason" => nil}]
      })

    done_chunk =
      Jason.encode!(%{
        "id" => "chatcmpl-test",
        "object" => "chat.completion.chunk",
        "model" => model,
        "choices" => [%{"index" => 0, "delta" => %{}, "finish_reason" => "stop"}],
        "usage" => %{"prompt_tokens" => 5, "completion_tokens" => 1, "total_tokens" => 6}
      })

    "data: #{chunk}\n\ndata: #{done_chunk}\n\ndata: [DONE]\n\n"
  end

  defp streamed_reply(_path, text, model) do
    delta_event = Jason.encode!(%{"delta" => text})

    completed_event =
      Jason.encode!(%{
        "response" => %{
          "id" => "resp_test",
          "model" => model,
          "usage" => %{"input_tokens" => 5, "output_tokens" => 1, "total_tokens" => 6}
        }
      })

    [
      "event: response.output_text.delta\n",
      "data: #{delta_event}\n\n",
      "event: response.completed\n",
      "data: #{completed_event}\n\n"
    ]
    |> IO.iodata_to_binary()
  end

  defp tool_call_reply("/v1/chat/completions", _tool_name, _arguments_json, model) do
    done_chunk =
      Jason.encode!(%{
        "id" => "chatcmpl-tool",
        "object" => "chat.completion.chunk",
        "model" => model,
        "choices" => [%{"index" => 0, "delta" => %{}, "finish_reason" => "tool_calls"}]
      })

    "data: #{done_chunk}\n\ndata: [DONE]\n\n"
  end

  defp tool_call_reply(_path, tool_name, arguments_json, model) do
    output_item =
      Jason.encode!(%{
        "item" => %{
          "type" => "function_call",
          "call_id" => "call_timeout_1",
          "name" => tool_name,
          "arguments" => arguments_json
        }
      })

    completed_event =
      Jason.encode!(%{
        "response" => %{
          "id" => "resp_tool_1",
          "model" => model,
          "status" => "completed",
          "output" => [
            %{
              "type" => "function_call",
              "id" => "call_timeout_1",
              "name" => tool_name,
              "arguments" => arguments_json
            }
          ],
          "usage" => %{"input_tokens" => 5, "output_tokens" => 1, "total_tokens" => 6}
        }
      })

    [
      "event: response.output_item.added\n",
      "data: #{output_item}\n\n",
      "event: response.completed\n",
      "data: #{completed_event}\n\n"
    ]
    |> IO.iodata_to_binary()
  end

  defp eventually_value(fun, retries \\ 80)

  defp eventually_value(fun, retries) when retries > 0 do
    case fun.() do
      nil ->
        Process.sleep(25)
        eventually_value(fun, retries - 1)

      value ->
        value
    end
  end

  defp eventually_value(_fun, 0), do: nil

  defp mcp_timeout_server(test_pid) do
    mcp_server(test_pid, timeout_ms: 300, tool_name: "slow_tool", server_name: "mcp-timeout")
  end

  defp telegram_reply_config(bot_id \\ "bot-1") do
    %{
      provider: "telegram",
      url: "https://api.telegram.org",
      token: "tok",
      settings: %{"jido_chat" => %{"bot_name" => "zaq", "bot_user_id" => bot_id}}
    }
  end

  defp telegram_reply do
    %ChatIncoming{
      text: "follow-up question",
      external_room_id: "group-1",
      external_message_id: "reply-1",
      external_reply_to_id: "target-1",
      reply_context: %ReplyContext{
        external_message_id: "target-1",
        author: %Author{user_id: "bot-1", user_name: "zaq"}
      },
      author: %Author{user_id: "u1", user_name: "alice", is_me: false},
      channel_meta: %ChannelMeta{adapter_name: :telegram, is_dm: false}
    }
  end

  defp process_telegram_reply(incoming, config, opts \\ []) do
    provider = JidoChatBridge.provider_to_atom(config.provider)
    chat = telegram_reply_chat(config)

    key =
      JidoChatBridge.thread_key(
        provider,
        incoming.external_room_id,
        incoming.external_thread_id || incoming.external_room_id
      )

    chat = if opts[:subscribed], do: Chat.subscribe(chat, key), else: chat

    Chat.process_message(
      chat,
      provider,
      key,
      incoming,
      []
    )
  end

  defp telegram_reply_chat(config) do
    provider = JidoChatBridge.provider_to_atom(config.provider)
    {:ok, adapter} = JidoChatBridge.adapter_for(provider)

    Chat.new(
      user_name: Settings.jido_chat_bot_name(config) || "zaq",
      adapters: %{provider => adapter}
    )
    |> JidoChatBridge.register_handlers(config)
  end

  defp process_telegram_webhook(config, update, opts \\ []) do
    chat = telegram_reply_chat(config)
    chat = if opts[:subscribed], do: Chat.subscribe(chat, opts[:subscribed]), else: chat
    request = JidoChatBridge.webhook_request_from_payload(%{"payload" => update}, :telegram)

    result =
      Chat.handle_webhook_request(chat, :telegram, request,
        adapters: %{telegram: TelegramAdapter}
      )

    assert {:ok, %Chat{}, _incoming, _response} = result
    result
  end

  defp telegram_reply_update(message_overrides \\ %{}) do
    message = %{
      "message_id" => 1001,
      "date" => 1_700_000_000,
      "chat" => %{"id" => -1001, "type" => "supergroup", "title" => "Shared group"},
      "from" => %{"id" => 303, "username" => "alice", "first_name" => "Alice"},
      "text" => "follow-up question",
      "reply_to_message" => %{
        "message_id" => 777,
        "from" => %{"id" => 101, "username" => "zaq", "is_bot" => true},
        "text" => "Earlier bot answer"
      }
    }

    %{"update_id" => 1, "message" => Map.merge(message, message_overrides)}
  end

  defp mcp_server(test_pid, opts) do
    port = free_port()

    timeout_ms = Keyword.get(opts, :timeout_ms, 0)
    tool_name = Keyword.get(opts, :tool_name, "tool")
    server_name = Keyword.get(opts, :server_name, "mcp-test")

    child_spec =
      {Bandit,
       plug:
         {__MODULE__.MCPTimeoutPlug,
          %{
            test_pid: test_pid,
            timeout_ms: timeout_ms,
            tool_name: tool_name,
            server_name: server_name
          }},
       scheme: :http,
       port: port}

    {child_spec, "http://127.0.0.1:#{port}"}
  end

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)
    port
  end

  defp put_fetch_media_adapter(adapter) do
    Process.put(:fetch_media_adapter, adapter)
    on_exit(fn -> Process.delete(:fetch_media_adapter) end)
  end

  defp put_fetch_media_limit(limit) do
    Process.put(:fetch_media_limit, limit)
    on_exit(fn -> Process.delete(:fetch_media_limit) end)
  end

  defmodule MCPTimeoutPlug do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn)
      payload = if body == "", do: %{}, else: Jason.decode!(body)
      method = payload["method"]
      id = payload["id"]

      send(opts.test_pid, {:mcp_request, method, payload})

      response =
        case method do
          "initialize" ->
            %{
              jsonrpc: "2.0",
              id: id,
              result: %{
                protocolVersion: "2024-11-05",
                serverInfo: %{name: opts.server_name, version: "1.0.0"},
                capabilities: %{tools: %{listChanged: false}}
              }
            }

          "tools/list" ->
            %{
              jsonrpc: "2.0",
              id: id,
              result: %{
                tools: [
                  %{
                    name: opts.tool_name,
                    description: "slow",
                    inputSchema: %{type: "object", properties: %{}, additionalProperties: false}
                  }
                ]
              }
            }

          "tools/call" ->
            Process.sleep(opts.timeout_ms)

            %{
              jsonrpc: "2.0",
              id: id,
              result: %{content: [%{type: "text", text: "slow done"}], isError: false}
            }

          _ ->
            %{jsonrpc: "2.0", id: id, result: %{}}
        end

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(response))
    end
  end

  defmodule ReplyPolicyRouter do
    def dispatch(event) do
      send(Process.whereis(__MODULE__), {:policy_event, event.opts[:action], event.request})

      response =
        if event.opts[:action] == :receive_incoming_message,
          do: {:ok, %{message_id: "stored"}},
          else: :ok

      %{event | response: response}
    end
  end

  describe "persisted room reply policies" do
    @describetag :persisted_room_reply_policy
    setup do
      Process.register(self(), ReplyPolicyRouter)
      previous = Application.fetch_env(:zaq, :chat_bridge_node_router_module)
      Application.put_env(:zaq, :chat_bridge_node_router_module, ReplyPolicyRouter)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:zaq, :chat_bridge_node_router_module, value)
          :error -> Application.delete_env(:zaq, :chat_bridge_node_router_module)
        end
      end)

      :ok
    end

    test "two persisted Telegram connectors apply independent room reply policies" do
      strict = reply_policy_connector("mention_required")
      normal = reply_policy_connector("default")
      assert {:ok, _, _} = process_reply_policy_message(strict, reply_policy_incoming())
      assert_received {:policy_event, :receive_incoming_message, _}
      refute_received {:policy_event, :route_incoming_message, _}
      assert {:ok, _, _} = process_reply_policy_message(normal, reply_policy_incoming())
      assert_received {:policy_event, :route_incoming_message, _}
    end

    test "mentions and direct messages retain normal admission while self and history messages do not reply" do
      strict = reply_policy_connector("mention_required")

      for message <- [
            reply_policy_incoming() |> Map.put(:was_mentioned, true),
            put_in(reply_policy_incoming().channel_meta.is_dm, true)
          ] do
        assert {:ok, _, _} = process_reply_policy_message(strict, message)
        assert_receive {:policy_event, :route_incoming_message, _}
      end

      for message <- [
            put_in(reply_policy_incoming().author.is_me, true),
            %{reply_policy_incoming() | metadata: %{history: true}}
          ] do
        assert {:ok, _, _} = process_reply_policy_message(strict, message)
        refute_received {:policy_event, :route_incoming_message, _}
        refute_received {:policy_event, :run_pipeline, _}
      end
    end

    test "saving only the reply policy refreshes the live State and its handlers" do
      config = reply_policy_connector("mention_required") |> Map.put(:enabled, true)
      assert :ok = JidoChatBridge.start_runtime(config)
      on_exit(fn -> JidoChatBridge.stop_runtime(config) end)
      bridge_id = JidoChatBridge.runtime_bridge_id(config)
      assert {:ok, pid} = Supervisor.lookup_state_pid(bridge_id)
      assert :ok = State.process_listener_payload(pid, config, reply_policy_payload(), [])
      assert_receive {:policy_event, :receive_incoming_message, _}
      refute_received {:policy_event, :route_incoming_message, _}

      after_config =
        config
        |> ChannelConfig.changeset(%{
          settings: %{
            "jido_chat" => %{"room_reply_policy" => "default", "message_patterns" => ["deploy"]}
          }
        })
        |> Repo.update!()

      assert :ok = JidoChatBridge.sync_runtime(config, after_config)
      assert {:ok, ^pid} = Supervisor.lookup_state_pid(bridge_id)
      assert :ok = State.process_listener_payload(pid, after_config, reply_policy_payload(), [])
      assert_receive {:policy_event, :route_incoming_message, _}
    end
  end

  defp reply_policy_connector(policy) do
    %ChannelConfig{}
    |> ChannelConfig.changeset(%{
      name: Ecto.UUID.generate(),
      provider: "telegram",
      kind: "retrieval",
      enabled: false,
      url: "https://example.com",
      token: "test-token",
      settings: %{
        "jido_chat" => %{"room_reply_policy" => policy, "message_patterns" => ["deploy"]}
      }
    })
    |> Repo.insert!()
  end

  defp process_reply_policy_message(config, message) do
    chat =
      Chat.new(adapters: %{telegram: Jido.Chat.Telegram.Adapter})
      |> JidoChatBridge.register_handlers(config)

    Chat.process_message(chat, :telegram, "room", message, [])
  end

  defp reply_policy_incoming do
    %Chat.Incoming{
      text: "deploy now",
      external_room_id: "room",
      external_message_id: Ecto.UUID.generate(),
      author: %Jido.Chat.Author{user_id: "17", user_name: nil, is_me: false},
      was_mentioned: false,
      channel_meta: %{
        adapter_name: :telegram,
        external_room_id: "room",
        chat_type: :group,
        is_dm: false
      }
    }
  end

  defp reply_policy_payload do
    %{
      "message" => %{
        "message_id" => System.unique_integer([:positive]),
        "text" => "deploy now",
        "chat" => %{"id" => -100, "type" => "supergroup"},
        "from" => %{"id" => 17, "first_name" => "Author"}
      }
    }
  end
end
