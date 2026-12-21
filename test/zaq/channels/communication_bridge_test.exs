defmodule Zaq.Channels.CommunicationBridgeTest do
  use Zaq.DataCase, async: false

  alias Zaq.Channels.{AgentRouting, Bridge, CommunicationBridge, EmailBridge}
  alias Zaq.ConnectorConfig.FileSettings
  alias Zaq.Contracts.Record
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Engine.Messages.{Incoming, Outgoing}
  alias Zaq.Repo

  defmodule StubBridge do
    def send_reply(_outgoing, _details), do: :ok

    def send_typing(_config, channel_id, details) do
      send(self(), {:send_typing, channel_id, details})
      :ok
    end

    def materialize_record(config, request, details) do
      send(self(), {:materialize_record, config, request, details})
      {:ok, %{record: %Record{id: request.reference, kind: :file, content: "media-bytes"}}}
    end

    def sync_provider_runtime(config) do
      send(self(), {:sync_provider_runtime, config.provider, config.enabled})
      :ok
    end

    def add_reaction(_config, channel_id, message_id, emoji, details) do
      send(self(), {:add_reaction, channel_id, message_id, emoji, details})
      :ok
    end

    def remove_reaction(_config, channel_id, message_id, emoji, details) do
      send(self(), {:remove_reaction, channel_id, message_id, emoji, details})
      :ok
    end

    def subscribe_thread_reply(_config, channel_id, thread_id) do
      send(self(), {:subscribe_thread_reply, channel_id, thread_id})
      :ok
    end

    def unsubscribe_thread_reply(_config, channel_id, thread_id) do
      send(self(), {:unsubscribe_thread_reply, channel_id, thread_id})
      :ok
    end

    def open_dm_channel(author_id, details) do
      send(self(), {:open_dm_channel, author_id, details})
      {:ok, "dm-chan-1"}
    end

    def fetch_profile(author_id, details) do
      send(self(), {:fetch_profile, author_id, details})
      {:ok, %{id: author_id, username: "alice"}}
    end

    def list_mailboxes(config, details) do
      send(self(), {:list_mailboxes, config, details})
      {:ok, ["INBOX", "Archive"]}
    end

    def test_connection(config, channel_id) do
      send(self(), {:test_connection, config, channel_id})
      {:ok, %{id: channel_id}}
    end

    def start_runtime(config) do
      send(self(), {:start_runtime, config.provider, config.enabled})
      :ok
    end

    def stop_runtime(config) do
      send(self(), {:stop_runtime, config.provider, config.enabled})
      :ok
    end

    def sync_runtime(before_config, after_config) do
      send(self(), {:sync_runtime, before_config, after_config})
      :ok
    end

    def handle_webhook(config, payload) do
      send(self(), {:handle_webhook, config, payload})
      {:ok, %{processed: true}}
    end
  end

  defmodule StubBridgeWithoutTyping do
    def send_reply(_outgoing, _details), do: :ok
  end

  defmodule StubBridgeWithoutRuntime do
    def send_reply(_outgoing, _details), do: :ok
  end

  defmodule StubBridgeFallbackRuntime do
    def send_reply(_outgoing, _details), do: :ok

    def start_runtime(config) do
      send(self(), {:fallback_start_runtime, config.provider, config.enabled})
      :ok
    end

    def stop_runtime(config) do
      send(self(), {:fallback_stop_runtime, config.provider, config.enabled})
      :ok
    end
  end

  defmodule StubBridgeWithoutTestConnection do
    def send_reply(_outgoing, _details), do: :ok
  end

  defmodule StubBridgeWithoutWebhook do
    def send_reply(_outgoing, _details), do: :ok
  end

  defmodule StubBridgeIngress do
    def send_reply(_outgoing, _details), do: :ok

    def ensure_ingress_subscription(config, params) do
      send(self(), {:ensure_ingress_subscription, config, params})
      {:ok, %{status: :ensured, params: params}}
    end

    def list_ingress_subscriptions(config, params) do
      send(self(), {:list_ingress_subscriptions, config, params})
      {:ok, [%{id: "sub-1"}]}
    end

    def delete_ingress_subscription(config, params) do
      send(self(), {:delete_ingress_subscription, config, params})

      {:ok, %{deleted: true, id: params["id"] || params[:id]}}
    end
  end

  defmodule StubBridgeWithoutIngress do
    def send_reply(_outgoing, _details), do: :ok
  end

  defmodule StubBridgeIngressError do
    def send_reply(_outgoing, _details), do: :ok

    def ensure_ingress_subscription(_config, _params), do: {:error, :provider_down}
  end

  defmodule StubNodeRouter do
    alias Zaq.Engine.Messages.Outgoing

    def dispatch(event) do
      send(self(), {:node_router_dispatch, event})

      response =
        case Keyword.get(event.opts[:pipeline_opts] || [], :node_router_response) do
          :nil_response -> nil
          nil -> %Outgoing{body: "ok", provider: :mattermost, channel_id: "c1"}
          configured -> configured
        end

      %{event | response: response}
    end

    def fire(event) do
      send(self(), {:node_router_fire, event})
      event
    end
  end

  defmodule HistoryNodeRouter do
    def dispatch(event) do
      send(self(), {:history_dispatch, event})
      %{event | response: {:ok, %{message_id: "stored"}}}
    end
  end

  defmodule StubAgent do
    def get_conversation_enabled_agent(1), do: {:error, :agent_not_found}
    def get_conversation_enabled_agent(2), do: {:error, :inactive_agent}
    def get_conversation_enabled_agent(3), do: {:ok, %{id: 3}}
    def get_conversation_enabled_agent(_), do: {:error, :agent_not_found}
  end

  defmodule StubPipeline do
    def run(msg, opts) do
      send(self(), {:stub_pipeline_run, msg, opts})
      {:ok, msg}
    end
  end

  defmodule StubIdentityResolver do
    def resolve(_incoming, _opts),
      do: {:ok, %{id: 42, full_name: "Ada Lovelace", team_ids: [7, 9]}}

    def person_payload(person) do
      %{
        id: person.id,
        full_name: person.full_name,
        team_ids: person.team_ids
      }
    end
  end

  defmodule StubIdentityResolverError do
    def resolve(_incoming, _opts), do: {:error, :not_found}
    def person_payload(_person), do: raise("unexpected person_payload call")
  end

  # The wrapper is identical for every case and reads per-test process state.
  # Keep it for this synchronous module instead of recompiling it 70 times.
  setup_all do
    original_bridge_path = Path.expand("../../../lib/zaq/channels/bridge.ex", __DIR__)
    original_bridge_source = File.read!(original_bridge_path)

    bridge_base_source =
      String.replace(original_bridge_source, "Zaq.Channels.Bridge", "Zaq.Channels.BridgeBase")

    :code.purge(Zaq.Channels.Bridge)
    :code.delete(Zaq.Channels.Bridge)

    Code.compiler_options(ignore_module_conflict: true)

    Code.compile_string(bridge_base_source)

    Code.compile_string("""
    defmodule Zaq.Channels.Bridge do
      defdelegate route_incoming(bridge_module, config, payload, sink_opts),
        to: Zaq.Channels.BridgeBase

      defdelegate before_incoming(config, payload, sink_opts, bridge_module),
        to: Zaq.Channels.BridgeBase

      defdelegate after_incoming(config, payload, sink_opts, result, bridge_module),
        to: Zaq.Channels.BridgeBase

      defdelegate ack_from_event_response(response), to: Zaq.Channels.BridgeBase
      defdelegate bridge_for(provider), to: Zaq.Channels.BridgeBase
      defdelegate bridge_for(provider, opts), to: Zaq.Channels.BridgeBase
      defdelegate provider_to_bridge_key(provider), to: Zaq.Channels.BridgeBase
      defdelegate resolve_bridge(provider), to: Zaq.Channels.BridgeBase
      defdelegate resolve_bridge(provider, opts), to: Zaq.Channels.BridgeBase
      defdelegate fetch_connection_details(provider), to: Zaq.Channels.BridgeBase
      defdelegate fetch_connection_details_for_config(config), to: Zaq.Channels.BridgeBase
      defdelegate fetch_channel_config_by_id(id), to: Zaq.Channels.BridgeBase
      defdelegate fetch_channel_config(provider, config_id), to: Zaq.Channels.BridgeBase
      defdelegate fetch_any_channel_config(provider), to: Zaq.Channels.BridgeBase
      defdelegate dispatch_provider_runtime_sync(bridge, config), to: Zaq.Channels.BridgeBase
      defdelegate dispatch_provider_runtime_sync(bridge, target, opts), to: Zaq.Channels.BridgeBase
      defdelegate capability_snapshot(provider), to: Zaq.Channels.BridgeBase
      defdelegate capability_snapshot(provider, request), to: Zaq.Channels.BridgeBase
      defdelegate sync_config_runtime(before_config, after_config), to: Zaq.Channels.BridgeBase
      defdelegate sync_provider_runtime(provider), to: Zaq.Channels.BridgeBase
      defdelegate sync_provider_runtime(target, opts), to: Zaq.Channels.BridgeBase
      defdelegate required_capabilities(kind), to: Zaq.Channels.BridgeBase
      defdelegate capability_meta(kind), to: Zaq.Channels.BridgeBase

      def fetch_channel_config(provider) do
        case Process.get(:bridge_fetch_channel_config_override) do
          nil -> Zaq.Channels.BridgeBase.fetch_channel_config(provider)
          result -> result
        end
      end
    end
    """)

    Code.compiler_options(ignore_module_conflict: false)

    on_exit(fn ->
      :code.purge(Zaq.Channels.Bridge)
      :code.delete(Zaq.Channels.Bridge)
      :code.purge(Zaq.Channels.BridgeBase)
      :code.delete(Zaq.Channels.BridgeBase)

      Code.compiler_options(ignore_module_conflict: true)
      Code.compile_file(original_bridge_path)
      Code.compiler_options(ignore_module_conflict: false)
    end)

    :ok
  end

  setup do
    original_channels = Application.get_env(:zaq, :channels)

    Application.put_env(:zaq, :channels, %{
      mattermost: %{bridge: StubBridge},
      email: %{bridge: StubBridge}
    })

    on_exit(fn ->
      if original_channels do
        Application.put_env(:zaq, :channels, original_channels)
      else
        Application.delete_env(:zaq, :channels)
      end
    end)

    :ok
  end

  defp insert_config(provider, attrs \\ %{}) do
    unique = System.unique_integer([:positive])

    base = %{
      name: "cfg-#{provider}-#{unique}",
      provider: to_string(provider),
      kind: "retrieval",
      url: "https://#{provider}.example.com",
      token: "tok-#{unique}",
      enabled: true
    }

    %ChannelConfig{}
    |> ChannelConfig.changeset(Map.merge(base, attrs))
    |> Repo.insert!()
  end

  defp imap_settings do
    %{"imap" => %{"selected_mailboxes" => ["INBOX"]}}
  end

  describe "communication capability metadata" do
    test "projects typed SMTP declarations through the shared communication owner" do
      assert {:ok, raw} = EmailBridge.capability_snapshot(%{provider: "email:smtp"})

      envelope = %{
        kind: :communication,
        required: [:text, :file],
        resolved: raw.resolved,
        unsupported: [:file],
        labels: %{file: "Files"}
      }

      assert {:ok, normalized} = CommunicationBridge.normalize_capability_snapshot(raw, envelope)
      assert Map.drop(normalized, [:file_delivery]) == envelope
      assert normalized.file_delivery.limits.max_encoded_message_bytes.type == :integer
      assert normalized.file_delivery.limits.max_encoded_message_bytes.unit == :bytes

      assert normalized.file_delivery.limits.max_encoded_message_bytes.validation == %{
               greater_than: 0
             }

      assert normalized.file_delivery.limits.max_attachments_per_message.unit == :count
      refute FileSettings.supported?(normalized, :file)
    end

    test "uses the existing snapshot contract without additional file callbacks" do
      assert Code.ensure_loaded?(Bridge)
      assert {:ok, callbacks} = Code.Typespec.fetch_callbacks(Bridge)
      refute List.keymember?(callbacks, {:file_delivery_capabilities, 1}, 0)

      for bridge <- [Bridge, Zaq.Channels.EmailBridge, Zaq.Channels.JidoChatBridge] do
        assert Code.ensure_loaded?(bridge)
        refute function_exported?(bridge, :file_delivery_capabilities, 1)
      end
    end

    test "normalizes explicit metadata without changing delivery support or accepting policy" do
      snapshot = %{kind: :communication, resolved: %{text: :native}, unsupported: [:file]}

      definition = %{
        type: :integer,
        unit: :bytes,
        value: 1000,
        configurable: true,
        required: false
      }

      raw = %{
        file_delivery: %{
          transfer_mode: :unresolved,
          supports_attachment_edits: false,
          limits: %{max_attachment_bytes: Map.put(definition, :failure_policy, :abort)},
          failure_policy: :abort,
          token: "not capability metadata"
        }
      }

      assert {:ok, normalized} = CommunicationBridge.normalize_capability_snapshot(raw, snapshot)
      assert normalized.resolved == snapshot.resolved
      assert normalized.unsupported == [:file]

      assert normalized.file_delivery == %{
               transfer_mode: :unresolved,
               supports_attachment_edits: false,
               limits: %{max_attachment_bytes: definition}
             }

      assert FileSettings.limit(normalized, :max_attachment_bytes) == definition

      refute Map.has_key?(normalized.file_delivery, :failure_policy)
      refute Map.has_key?(normalized.file_delivery, :token)
    end

    test "rejects each missing file capability field" do
      snapshot = %{kind: :communication, resolved: %{file: :native}}

      definition = %{
        type: :integer,
        unit: :count,
        value: :unresolved,
        configurable: true,
        required: false
      }

      metadata = %{
        transfer_mode: :send_with_attachments,
        supports_attachment_edits: false,
        limits: %{max_attachments_per_message: definition}
      }

      for field <- [:type, :unit, :value, :configurable, :required] do
        incomplete =
          put_in(metadata.limits.max_attachments_per_message, Map.delete(definition, field))

        assert {:error, :invalid_file_delivery_capabilities} =
                 CommunicationBridge.normalize_capability_snapshot(
                   %{file_delivery: incomplete},
                   snapshot
                 )
      end

      for field <- [:limits, :transfer_mode, :supports_attachment_edits] do
        assert {:error, :invalid_file_delivery_capabilities} =
                 CommunicationBridge.normalize_capability_snapshot(
                   %{file_delivery: Map.delete(metadata, field)},
                   snapshot
                 )
      end
    end

    test "preserves absent metadata and rejects malformed metadata and other channel kinds" do
      snapshot = %{kind: :communication, resolved: %{file: :native}}
      assert {:ok, ^snapshot} = CommunicationBridge.normalize_capability_snapshot(%{}, snapshot)

      invalid_value = %{
        transfer_mode: :unresolved,
        supports_attachment_edits: false,
        limits: %{
          max_attachment_bytes: %{
            type: :integer,
            unit: :bytes,
            configurable: false,
            required: false,
            value: 0
          }
        }
      }

      for metadata <- [nil, "invalid", invalid_value] do
        assert {:error, :invalid_file_delivery_capabilities} =
                 CommunicationBridge.normalize_capability_snapshot(
                   %{file_delivery: metadata},
                   snapshot
                 )
      end

      assert {:error, :unsupported} =
               CommunicationBridge.normalize_capability_snapshot(%{}, %{kind: :data_source})
    end
  end

  describe "provider normalization and bridge resolution" do
    test "maps provider atom and string to same bridge" do
      assert Bridge.bridge_for(:mattermost) == StubBridge
      assert Bridge.bridge_for("mattermost") == StubBridge
    end

    test "maps email transport providers to :email bridge" do
      assert Bridge.provider_to_bridge_key("email:smtp") == :email
      assert Bridge.provider_to_bridge_key("email:imap") == :email
      assert Bridge.provider_to_bridge_key(:"email:smtp") == :email
      assert Bridge.provider_to_bridge_key(:"email:imap") == :email
      assert Bridge.bridge_for("email:smtp") == StubBridge
      assert Bridge.bridge_for("email:imap") == StubBridge
    end

    test "returns missing bridge errors for unknown provider" do
      assert Bridge.bridge_for("definitely_missing_provider") == nil

      assert {:error, {:no_bridge, "definitely_missing_provider"}} =
               Bridge.resolve_bridge("definitely_missing_provider")
    end
  end

  describe "record materialization" do
    setup do
      insert_config(:mattermost)
      :ok
    end

    test "routes a verified materialization payload back to the source bridge" do
      request = %{provider: "mattermost", reference: "media-1"}

      assert {:ok, %{record: %Record{content: "media-bytes"}}} =
               CommunicationBridge.materialize_record(request, materialization_verified: true)

      assert_received {:materialize_record, %{provider: "mattermost"}, ^request, details}
      assert details.url == "https://mattermost.example.com"
    end

    test "uses signed channel_config_id when present" do
      exact = ChannelConfig.get_by_provider("mattermost")
      request = %{provider: "mattermost", reference: "media-1", channel_config_id: exact.id}

      assert {:ok, %{record: %Record{content: "media-bytes"}}} =
               CommunicationBridge.materialize_record(request, materialization_verified: true)

      assert_received {:materialize_record, config, ^request, details}
      assert config.id == exact.id
      assert details.url == exact.url
    end

    test "rejects disabled exact configs" do
      config = insert_config("email:imap", %{enabled: false, settings: imap_settings()})
      request = %{provider: "email:imap", reference: "media-1", channel_config_id: config.id}

      assert {:error, :channel_disabled} =
               CommunicationBridge.materialize_record(request, materialization_verified: true)
    end

    test "rejects exact config provider mismatches" do
      config = insert_config("slack")
      request = %{provider: "mattermost", reference: "media-1", channel_config_id: config.id}

      assert {:error, :invalid_email_attachment_provider} =
               CommunicationBridge.materialize_record(request, materialization_verified: true)
    end

    test "rejects unverified materialization payloads" do
      request = %{provider: "mattermost", reference: "media-1"}

      assert {:error, :unverified_materialization_request} =
               CommunicationBridge.materialize_record(request)
    end
  end

  describe "runtime delegation" do
    test "sync_provider_runtime delegates to bridge callback" do
      insert_config(:mattermost)

      assert :ok = CommunicationBridge.sync_provider_runtime(:mattermost)
      assert_received {:sync_provider_runtime, "mattermost", true}
    end

    test "sync_provider_runtime returns channel_not_configured when config missing" do
      assert {:error, {:channel_not_configured, :mattermost}} =
               CommunicationBridge.sync_provider_runtime(:mattermost)
    end

    test "sync_provider_runtime returns no_bridge when config exists but provider has no bridge" do
      insert_config("slack")

      assert {:error, {:no_bridge, "slack"}} = CommunicationBridge.sync_provider_runtime("slack")
    end
  end

  describe "send_typing/2" do
    setup do
      insert_config(:mattermost)
      :ok
    end

    test "delegates typing to bridge when callback is supported" do
      assert :ok = CommunicationBridge.send_typing(:mattermost, "chan-1")

      assert_received {:send_typing, "chan-1", details}
      assert is_binary(details.url)
      assert String.starts_with?(details.url, "https://mattermost.example.com")
      assert is_binary(details.token)
    end

    test "returns no_bridge error when provider is unknown" do
      assert {:error, {:no_bridge, "missing-provider"}} =
               CommunicationBridge.send_typing("missing-provider", "chan-1")
    end

    test "returns channel_not_configured when provider config is missing" do
      assert {:error, {:channel_not_configured, :email}} =
               CommunicationBridge.send_typing(:email, "chan-1")
    end

    test "returns :ok when bridge does not implement send_typing callback" do
      original_channels = Application.get_env(:zaq, :channels)

      Application.put_env(:zaq, :channels, %{mattermost: %{bridge: StubBridgeWithoutTyping}})

      on_exit(fn ->
        if original_channels do
          Application.put_env(:zaq, :channels, original_channels)
        else
          Application.delete_env(:zaq, :channels)
        end
      end)

      assert :ok = CommunicationBridge.send_typing(:mattermost, "chan-1")
    end
  end

  describe "reaction and thread reply delegates" do
    setup do
      insert_config(:mattermost)
      :ok
    end

    test "add_reaction delegates to bridge callback" do
      assert :ok = CommunicationBridge.add_reaction(:mattermost, "chan-1", "msg-1", "thumbsup")
      assert_received {:add_reaction, "chan-1", "msg-1", "thumbsup", details}
      assert is_map(details)
    end

    test "add_reaction accepts integer message_id" do
      assert :ok = CommunicationBridge.add_reaction(:mattermost, "chan-1", 52, "thumbsup")
      assert_received {:add_reaction, "chan-1", 52, "thumbsup", details}
      assert is_map(details)
    end

    test "remove_reaction merges extra opts into connection details" do
      assert :ok =
               CommunicationBridge.remove_reaction(:mattermost, "chan-1", "msg-1", "eyes", %{
                 request_id: "req-1"
               })

      assert_received {:remove_reaction, "chan-1", "msg-1", "eyes", details}
      assert details.request_id == "req-1"
      assert is_binary(details.url)
      assert is_binary(details.token)
    end

    test "remove_reaction accepts integer message_id" do
      assert :ok = CommunicationBridge.remove_reaction(:mattermost, "chan-1", 52, "eyes")
      assert_received {:remove_reaction, "chan-1", 52, "eyes", details}
      assert is_binary(details.url)
      assert is_binary(details.token)
    end

    test "subscribe_thread_reply delegates to bridge callback" do
      assert :ok = CommunicationBridge.subscribe_thread_reply(:mattermost, "chan-1", "thread-1")
      assert_received {:subscribe_thread_reply, "chan-1", "thread-1"}
    end

    test "unsubscribe_thread_reply delegates to bridge callback" do
      assert :ok = CommunicationBridge.unsubscribe_thread_reply(:mattermost, "chan-1", "thread-1")
      assert_received {:unsubscribe_thread_reply, "chan-1", "thread-1"}
    end

    test "reaction/thread functions return no_bridge for unknown providers" do
      assert {:error, {:no_bridge, "missing-provider"}} =
               CommunicationBridge.add_reaction("missing-provider", "chan-1", "msg-1", "ok")

      assert {:error, {:no_bridge, "missing-provider"}} =
               CommunicationBridge.remove_reaction("missing-provider", "chan-1", "msg-1", "ok")

      assert {:error, {:no_bridge, "missing-provider"}} =
               CommunicationBridge.subscribe_thread_reply(
                 "missing-provider",
                 "chan-1",
                 "thread-1"
               )

      assert {:error, {:no_bridge, "missing-provider"}} =
               CommunicationBridge.unsubscribe_thread_reply(
                 "missing-provider",
                 "chan-1",
                 "thread-1"
               )
    end

    test "reaction/thread functions return channel_not_configured for known provider without config" do
      assert {:error, {:channel_not_configured, :email}} =
               CommunicationBridge.add_reaction(:email, "chan-1", "msg-1", "ok")

      assert {:error, {:channel_not_configured, :email}} =
               CommunicationBridge.remove_reaction(:email, "chan-1", "msg-1", "ok")

      assert {:error, {:channel_not_configured, :email}} =
               CommunicationBridge.subscribe_thread_reply(:email, "chan-1", "thread-1")

      assert {:error, {:channel_not_configured, :email}} =
               CommunicationBridge.unsubscribe_thread_reply(:email, "chan-1", "thread-1")
    end
  end

  describe "sync_config_runtime/2" do
    setup do
      insert_config(:mattermost)
      :ok
    end

    test "uses bridge sync_runtime when callback is implemented" do
      before_config = %{enabled: true}
      after_config = %{provider: "mattermost", enabled: false}

      assert :ok = CommunicationBridge.sync_config_runtime(before_config, after_config)
      assert_received {:sync_runtime, ^before_config, ^after_config}
    end

    test "falls back to start_runtime for nil->enabled true" do
      original_channels = Application.get_env(:zaq, :channels)
      Application.put_env(:zaq, :channels, %{mattermost: %{bridge: StubBridgeWithoutRuntime}})

      on_exit(fn ->
        if original_channels, do: Application.put_env(:zaq, :channels, original_channels)
      end)

      assert :ok =
               CommunicationBridge.sync_config_runtime(nil, %{
                 provider: "mattermost",
                 enabled: true
               })

      refute_received {:sync_runtime, _, _}
    end

    test "fallback returns :ok for nil->enabled false and unchanged configs" do
      original_channels = Application.get_env(:zaq, :channels)
      Application.put_env(:zaq, :channels, %{mattermost: %{bridge: StubBridgeWithoutRuntime}})

      on_exit(fn ->
        if original_channels, do: Application.put_env(:zaq, :channels, original_channels)
      end)

      assert :ok =
               CommunicationBridge.sync_config_runtime(nil, %{
                 provider: "mattermost",
                 enabled: false
               })

      assert :ok =
               CommunicationBridge.sync_config_runtime(
                 %{enabled: true},
                 %{provider: "mattermost", enabled: true}
               )
    end

    test "fallback start/stop runtime paths call bridge callbacks" do
      original_channels = Application.get_env(:zaq, :channels)
      Application.put_env(:zaq, :channels, %{mattermost: %{bridge: StubBridgeFallbackRuntime}})

      on_exit(fn ->
        if original_channels, do: Application.put_env(:zaq, :channels, original_channels)
      end)

      assert :ok =
               CommunicationBridge.sync_config_runtime(%{enabled: true}, %{
                 provider: "mattermost",
                 enabled: false
               })

      assert :ok =
               CommunicationBridge.sync_config_runtime(%{enabled: false}, %{
                 provider: "mattermost",
                 enabled: true
               })

      assert_received {:fallback_stop_runtime, "mattermost", false}
      assert_received {:fallback_start_runtime, "mattermost", true}
    end

    test "returns no_bridge error when provider is unknown" do
      assert {:error, {:no_bridge, "missing-provider"}} =
               CommunicationBridge.sync_config_runtime(nil, %{
                 provider: "missing-provider",
                 enabled: true
               })
    end
  end

  describe "test_connection/2" do
    test "delegates test_connection when callback exists" do
      config = %{provider: "mattermost", id: 1}
      assert {:ok, %{id: "chan-1"}} = CommunicationBridge.test_connection(config, "chan-1")
      assert_received {:test_connection, ^config, "chan-1"}
    end

    test "returns unsupported when bridge lacks callback" do
      original_channels = Application.get_env(:zaq, :channels)

      Application.put_env(:zaq, :channels, %{
        mattermost: %{bridge: StubBridgeWithoutTestConnection}
      })

      on_exit(fn ->
        if original_channels, do: Application.put_env(:zaq, :channels, original_channels)
      end)

      assert {:error, :unsupported} =
               CommunicationBridge.test_connection(%{provider: "mattermost"}, "chan-1")
    end

    test "returns no_bridge for unknown provider" do
      assert {:error, {:no_bridge, "missing-provider"}} =
               CommunicationBridge.test_connection(%{provider: "missing-provider"}, "chan-1")
    end
  end

  describe "handle_webhook/2" do
    setup do
      insert_config(:mattermost)
      :ok
    end

    test "delegates to bridge when callback is supported" do
      payload = %{event: "message", text: "hello"}
      assert {:ok, %{processed: true}} = CommunicationBridge.handle_webhook(:mattermost, payload)
      assert_received {:handle_webhook, config, ^payload}
      assert is_map(config)
    end

    test "returns no_bridge error when provider is unknown" do
      assert {:error, {:no_bridge, "missing-provider"}} =
               CommunicationBridge.handle_webhook("missing-provider", %{text: "hi"})
    end

    test "returns dropped when provider config is missing" do
      assert {:ok, %{dropped: true, drop_reason: :channel_disabled, provider: "email"}} =
               CommunicationBridge.handle_webhook(:email, %{text: "hi"})
    end

    test "returns unsupported when bridge lacks handle_webhook callback" do
      original_channels = Application.get_env(:zaq, :channels)

      Application.put_env(:zaq, :channels, %{
        mattermost: %{bridge: StubBridgeWithoutWebhook}
      })

      on_exit(fn ->
        if original_channels do
          Application.put_env(:zaq, :channels, original_channels)
        else
          Application.delete_env(:zaq, :channels)
        end
      end)

      assert {:error, :unsupported} =
               CommunicationBridge.handle_webhook(:mattermost, %{text: "hi"})
    end

    test "returns upstream config error for non-channel_not_configured reasons" do
      Process.put(:bridge_fetch_channel_config_override, {:error, :db_unavailable})

      assert {:error, :db_unavailable} =
               CommunicationBridge.handle_webhook(:mattermost, %{text: "hi"})
    end
  end

  test "scoped webhook uses the selected connector, not the first matching provider" do
    first = insert_config(:mattermost)
    second = insert_config(:mattermost)
    payload = %{event: "message"}

    assert {:ok, %{processed: true}} =
             CommunicationBridge.handle_webhook(:mattermost, payload, second.id)

    assert_received {:handle_webhook, config, ^payload}
    assert config.id == second.id
    refute config.id == first.id

    assert {:error, :connector_mismatch} =
             CommunicationBridge.handle_webhook(:email, payload, second.id)

    assert {:error, :ambiguous_connector} =
             CommunicationBridge.handle_webhook(:mattermost, payload)
  end

  describe "ingress subscription delegates" do
    setup do
      original_channels = Application.get_env(:zaq, :channels)

      Application.put_env(:zaq, :channels, %{
        mattermost: %{bridge: StubBridgeIngress},
        email: %{bridge: StubBridgeWithoutIngress}
      })

      on_exit(fn ->
        if original_channels do
          Application.put_env(:zaq, :channels, original_channels)
        else
          Application.delete_env(:zaq, :channels)
        end
      end)

      :ok
    end

    test "ensure_ingress_subscription delegates when callback exists" do
      insert_config(:mattermost)

      params = %{"topic" => "sales"}

      assert {:ok, %{status: :ensured}} =
               CommunicationBridge.ensure_ingress_subscription(:mattermost, params)

      assert_received {:ensure_ingress_subscription, config, ^params}
      assert config.enabled == true
    end

    test "ensure_ingress_subscription returns :unsupported when callback missing" do
      original_channels = Application.get_env(:zaq, :channels)

      Application.put_env(:zaq, :channels, %{mattermost: %{bridge: StubBridgeWithoutIngress}})

      on_exit(fn ->
        if original_channels do
          Application.put_env(:zaq, :channels, original_channels)
        else
          Application.delete_env(:zaq, :channels)
        end
      end)

      insert_config(:mattermost)

      assert {:error, :unsupported} =
               CommunicationBridge.ensure_ingress_subscription(:mattermost, %{})
    end

    test "list_ingress_subscriptions uses fetch_any_channel_config and delegates" do
      insert_config(:mattermost, %{enabled: false})

      params = %{"topic" => "sales"}

      assert {:ok, [%{id: "sub-1"}]} =
               CommunicationBridge.list_ingress_subscriptions(:mattermost, params)

      assert_received {:list_ingress_subscriptions, config, ^params}
      assert config.enabled == false
    end

    test "list_ingress_subscriptions returns :unsupported when callback missing" do
      original_channels = Application.get_env(:zaq, :channels)

      Application.put_env(:zaq, :channels, %{mattermost: %{bridge: StubBridgeWithoutIngress}})

      on_exit(fn ->
        if original_channels do
          Application.put_env(:zaq, :channels, original_channels)
        else
          Application.delete_env(:zaq, :channels)
        end
      end)

      insert_config(:mattermost, %{enabled: false})

      assert {:error, :unsupported} =
               CommunicationBridge.list_ingress_subscriptions(:mattermost, %{})
    end

    test "delete_ingress_subscription uses fetch_any_channel_config and delegates" do
      insert_config(:mattermost, %{enabled: false})

      params = %{"id" => "sub-1"}

      assert {:ok, %{deleted: true, id: "sub-1"}} =
               CommunicationBridge.delete_ingress_subscription(:mattermost, params)

      assert_received {:delete_ingress_subscription, config, ^params}
      assert config.enabled == false
    end

    test "delete_ingress_subscription returns :unsupported when callback missing" do
      original_channels = Application.get_env(:zaq, :channels)

      Application.put_env(:zaq, :channels, %{mattermost: %{bridge: StubBridgeWithoutIngress}})

      on_exit(fn ->
        if original_channels do
          Application.put_env(:zaq, :channels, original_channels)
        else
          Application.delete_env(:zaq, :channels)
        end
      end)

      insert_config(:mattermost, %{enabled: false})

      assert {:error, :unsupported} =
               CommunicationBridge.delete_ingress_subscription(:mattermost, %{})
    end

    test "ingress functions return no_bridge for unknown provider" do
      assert {:error, {:no_bridge, "missing-provider"}} =
               CommunicationBridge.ensure_ingress_subscription("missing-provider", %{})

      assert {:error, {:no_bridge, "missing-provider"}} =
               CommunicationBridge.list_ingress_subscriptions("missing-provider", %{})

      assert {:error, {:no_bridge, "missing-provider"}} =
               CommunicationBridge.delete_ingress_subscription("missing-provider", %{})
    end

    test "ensure_ingress_subscription returns channel_not_configured when enabled config missing" do
      assert {:error, {:channel_not_configured, :email}} =
               CommunicationBridge.ensure_ingress_subscription(:email, %{})
    end

    test "list/delete ingress return channel_not_configured when no config exists" do
      assert {:error, {:channel_not_configured, :email}} =
               CommunicationBridge.list_ingress_subscriptions(:email, %{})

      assert {:error, {:channel_not_configured, :email}} =
               CommunicationBridge.delete_ingress_subscription(:email, %{})
    end
  end

  describe "route_incoming_message/4" do
    @tag invalid_actor: :invalid_actor
    test "rejects invalid actor through the generated default opts arity before routing", %{
      invalid_actor: actor
    } do
      msg = %Zaq.Engine.Messages.Incoming{content: "hi", provider: :mattermost, channel_id: "c1"}

      assert_raise FunctionClauseError, fn ->
        CommunicationBridge.route_incoming_message(msg, [], actor)
      end
    end

    test "builds the canonical incoming routing event with default opts" do
      msg = %Zaq.Engine.Messages.Incoming{content: "hi", provider: :mattermost, channel_id: "c1"}
      actor = %{id: "u1", provider: :mattermost}

      event = CommunicationBridge.build_incoming_routing_event(msg, [foo: :bar], actor)

      assert %Zaq.Event{} = event
      assert event.request == msg
      assert event.next_hop.destination == :engine
      assert event.name == :incoming_message_routing_requested
      assert event.next_hop.type == :sync
      assert event.actor == actor
      assert event.opts[:action] == :route_incoming_message
      assert event.opts[:pipeline_opts] == [foo: :bar]
      refute Keyword.has_key?(event.opts, :identity_opts)
      refute Keyword.has_key?(event.opts, :identity_resolver)
      refute Keyword.has_key?(event.opts, :node_router)
    end

    test "dispatches the canonical Engine routing event with routing context" do
      msg = %Zaq.Engine.Messages.Incoming{content: "hi", provider: :mattermost, channel_id: "c1"}
      actor = %{id: "u1", provider: :mattermost}

      assert %Zaq.Engine.Messages.Outgoing{} =
               CommunicationBridge.route_incoming_message(
                 msg,
                 [],
                 actor,
                 node_router: StubNodeRouter,
                 channel_config_id: 123,
                 retrieval_channel_id: 456,
                 topic_id: "general"
               )

      assert_received {:node_router_dispatch, event}
      assert %{event.request | metadata: %{}, routing_context: msg.routing_context} == msg
      assert event.request.routing_context.channel_config_id == 123
      assert event.request.routing_context.retrieval_channel_id == 456
      assert event.request.routing_context.topic_id == "general"
      assert event.next_hop.destination == :engine
      assert event.name == :incoming_message_routing_requested
      assert event.opts[:action] == :route_incoming_message
      refute_received {:node_router_fire, _}
    end

    test "does not forward a connector ID supplied only by incoming metadata" do
      msg =
        Incoming.new(%{
          content: "hi",
          provider: :mattermost,
          channel_id: "c1",
          metadata: %{"channel_config_id" => 123}
        })

      assert %Outgoing{} =
               CommunicationBridge.route_incoming_message(
                 msg,
                 [],
                 %{id: "u1", provider: :mattermost},
                 node_router: StubNodeRouter
               )

      assert_received {:node_router_dispatch, event}
      assert event.request.routing_context.channel_config_id == nil
    end

    test "history policy hints are never stamped by the bridge" do
      msg =
        Incoming.new(%{
          content: "hi",
          provider: :mattermost,
          channel_id: "room-1",
          routing_context: %{history_kind: :direct, channel_config_id: 999},
          metadata: %{"history_kind" => "direct"}
        })

      assert %Outgoing{} =
               CommunicationBridge.route_incoming_message(
                 msg,
                 [],
                 %{id: "u1", provider: :mattermost},
                 node_router: StubNodeRouter,
                 channel_config_id: 12
               )

      assert_received {:node_router_dispatch, event}
      assert event.request.routing_context.channel_config_id == 12
      assert event.request.routing_context.conversation_type == nil
      refute Map.has_key?(event.request.routing_context, :history_kind)

      assert %Outgoing{} =
               CommunicationBridge.route_incoming_message(
                 msg,
                 [],
                 %{id: "u1", provider: :mattermost},
                 node_router: StubNodeRouter,
                 channel_config_id: 13,
                 history_kind: :channel
               )

      assert_received {:node_router_dispatch, second_event}
      assert second_event.request.routing_context.channel_config_id == 13
      assert second_event.request.routing_context.conversation_type == nil
      refute Map.has_key?(second_event.request.routing_context, :history_kind)
    end

    test "unaddressed messages use a neutral Engine receive event without requesting a reply" do
      incoming =
        Incoming.new(%{
          content: "not addressed",
          provider: :mattermost,
          channel_id: "room-1",
          author_id: "u1",
          routing_context: %{conversation_type: :room, channel_config_id: 999}
        })

      assert :ok =
               CommunicationBridge.receive_message(incoming,
                 channel_config_id: 12,
                 node_router: HistoryNodeRouter
               )

      assert_received {:history_dispatch, event}
      assert event.opts[:action] == :receive_incoming_message
      assert event.request.routing_context.channel_config_id == 12
      assert event.request.routing_context.conversation_type == :room
      assert event.next_hop.destination == :engine
      refute_received {:history_dispatch, _}
    end

    test "returns outgoing from an ok tuple response" do
      msg = %Zaq.Engine.Messages.Incoming{content: "hi", provider: :mattermost, channel_id: "c1"}
      actor = %{id: "u1", provider: :mattermost}

      outgoing = %Zaq.Engine.Messages.Outgoing{
        body: "wrapped",
        provider: :mattermost,
        channel_id: "c1"
      }

      assert ^outgoing =
               CommunicationBridge.route_incoming_message(
                 msg,
                 [node_router_response: {:ok, outgoing}],
                 actor,
                 node_router: StubNodeRouter
               )

      assert_received {:node_router_dispatch, event}
      assert event.opts[:action] == :route_incoming_message
    end

    test "returns a structured error for an unexpected routing response" do
      msg = %Incoming{content: "hi", provider: :mattermost, channel_id: "c1"}
      actor = %{id: "u1", provider: :mattermost}

      assert {:error, {:unexpected_response, :unexpected}} =
               CommunicationBridge.route_incoming_message(
                 msg,
                 [node_router_response: :unexpected],
                 actor,
                 node_router: StubNodeRouter
               )
    end

    test "acknowledgement-only consumers retain non-error responses but propagate errors" do
      msg = %Incoming{content: "hi", provider: :mattermost, channel_id: "c1"}
      actor = %{id: "u1", provider: :mattermost}

      assert :ok =
               CommunicationBridge.route_incoming_message(
                 msg,
                 [node_router_response: :unexpected],
                 actor,
                 node_router: StubNodeRouter,
                 acknowledge_response: true
               )

      assert {:error, :unauthorized} =
               CommunicationBridge.route_incoming_message(
                 msg,
                 [node_router_response: {:error, :unauthorized}],
                 actor,
                 node_router: StubNodeRouter,
                 acknowledge_response: true
               )
    end

    test "acknowledges canonical duplicate admission without dispatching it again" do
      msg = %Incoming{content: "hi", provider: :mattermost, channel_id: "c1"}
      actor = %{id: "u1", provider: :mattermost}

      assert :ok =
               CommunicationBridge.route_incoming_message(
                 msg,
                 [node_router_response: {:ok, :duplicate_incoming}],
                 actor,
                 node_router: StubNodeRouter
               )

      assert_received {:node_router_dispatch, event}
      assert event.opts[:action] == :route_incoming_message
      refute_received {:node_router_dispatch, _}
    end

    test "legacy module overrides cannot bypass Engine routing" do
      msg = %Zaq.Engine.Messages.Incoming{content: "hi", provider: :mattermost, channel_id: "c1"}

      assert %Zaq.Engine.Messages.Outgoing{} =
               CommunicationBridge.route_incoming_message(msg, [], %{},
                 pipeline_module: StubPipeline,
                 node_router: StubNodeRouter
               )

      assert_received {:node_router_dispatch, event}
      assert event.opts[:action] == :route_incoming_message
      refute_received {:stub_pipeline_run, _, _}
    end

    test "ignores invalid string channel_config_id before Engine routing" do
      msg = %Zaq.Engine.Messages.Incoming{
        content: "hi",
        provider: :mattermost,
        channel_id: "c1",
        metadata: %{
          "kept" => true,
          "telemetry_dimensions" => %{"tenant" => "acme"}
        }
      }

      actor = %{id: "u1", provider: :mattermost}

      assert %Zaq.Engine.Messages.Outgoing{} =
               CommunicationBridge.route_incoming_message(
                 msg,
                 [],
                 actor,
                 agent_module: StubAgent,
                 node_router: StubNodeRouter,
                 channel_config_id: "  cfg-7  "
               )

      assert_received {:node_router_dispatch, %{request: routed_msg}}
      assert routed_msg.routing_context.channel_config_id == nil
      assert routed_msg.metadata["telemetry_dimensions"]["tenant"] == "acme"
      assert routed_msg.metadata["kept"] == true
    end

    test "ignores blank string channel_config_id before Engine routing" do
      msg = %Zaq.Engine.Messages.Incoming{
        content: "hi",
        provider: :mattermost,
        channel_id: "c1",
        metadata: %{
          "kept" => true,
          "telemetry_dimensions" => %{"tenant" => "acme"}
        }
      }

      actor = %{id: "u1", provider: :mattermost}

      assert %Zaq.Engine.Messages.Outgoing{} =
               CommunicationBridge.route_incoming_message(
                 msg,
                 [],
                 actor,
                 agent_module: StubAgent,
                 node_router: StubNodeRouter,
                 channel_config_id: "   "
               )

      assert_received {:node_router_dispatch, %{request: routed_msg}}
      refute Map.has_key?(routed_msg.metadata || %{}, "channel_config_id")
      refute get_in(routed_msg.metadata || %{}, ["telemetry_dimensions", "channel_config_id"])
    end

    test "ignores unknown string channel_config_id before Engine routing" do
      msg = %Zaq.Engine.Messages.Incoming{
        content: "hi",
        provider: :mattermost,
        channel_id: "c1",
        metadata: %{
          "kept" => true,
          "telemetry_dimensions" => %{"tenant" => "acme"}
        }
      }

      actor = %{id: "u1", provider: :mattermost}

      assert %Zaq.Engine.Messages.Outgoing{} =
               CommunicationBridge.route_incoming_message(
                 msg,
                 [],
                 actor,
                 agent_module: StubAgent,
                 node_router: StubNodeRouter,
                 channel_config_id: " unknown "
               )

      assert_received {:node_router_dispatch, %{request: routed_msg}}
      refute Map.has_key?(routed_msg.metadata || %{}, "channel_config_id")
      refute get_in(routed_msg.metadata || %{}, ["telemetry_dimensions", "channel_config_id"])
    end

    test "ignores unsupported channel_config_id values before Engine routing" do
      msg = %Zaq.Engine.Messages.Incoming{
        content: "hi",
        provider: :mattermost,
        channel_id: "c1",
        metadata: %{
          "kept" => true,
          "telemetry_dimensions" => %{"tenant" => "acme"}
        }
      }

      actor = %{id: "u1", provider: :mattermost}

      assert %Zaq.Engine.Messages.Outgoing{} =
               CommunicationBridge.route_incoming_message(
                 msg,
                 [],
                 actor,
                 agent_module: StubAgent,
                 node_router: StubNodeRouter,
                 channel_config_id: %{id: 123}
               )

      assert_received {:node_router_dispatch, %{request: routed_msg}}
      refute Map.has_key?(routed_msg.metadata || %{}, "channel_config_id")
      refute get_in(routed_msg.metadata || %{}, ["telemetry_dimensions", "channel_config_id"])
    end

    test "keeps incoming person unresolved when person resolution fails" do
      msg = %Zaq.Engine.Messages.Incoming{
        content: "hi",
        provider: :mattermost,
        channel_id: "c1",
        author_id: "u1"
      }

      actor = %{id: "u1", provider: :mattermost}

      assert %Zaq.Engine.Messages.Outgoing{} =
               CommunicationBridge.route_incoming_message(
                 msg,
                 [],
                 actor,
                 node_router: StubNodeRouter,
                 agent_module: StubAgent,
                 identity_resolver: StubIdentityResolverError
               )

      assert_received {:node_router_dispatch, event}
      assert event.request.person == nil
      assert event.actor == actor
    end
  end

  describe "first_active_selection/2" do
    test "returns first conversation-enabled candidate" do
      candidates = [{:channel_assignment, "1"}, {:provider_default, "3"}, {:global_default, "2"}]

      assert %{"agent_id" => 3, "source" => "provider_default"} =
               AgentRouting.first_active_selection(candidates, StubAgent)
    end

    test "returns nil when no candidate resolves to conversation-enabled agent" do
      candidates = [
        {:channel_assignment, "abc"},
        {:provider_default, "1"},
        {:global_default, "2"}
      ]

      assert is_nil(AgentRouting.first_active_selection(candidates, StubAgent))
    end

    test "NONE stops fallback resolution" do
      candidates = [
        {:channel_assignment, AgentRouting.none_value()},
        {:global_default, "3"}
      ]

      assert is_nil(AgentRouting.first_active_selection(candidates, StubAgent))
      assert {:ok, :none} = AgentRouting.resolve_selection(candidates, StubAgent)
    end

    test "uses default Zaq.Agent module when not provided" do
      candidates = [{:channel_assignment, "999"}]

      # Call with 1 arg (uses default Agent module via line 243)
      assert is_nil(AgentRouting.first_active_selection(candidates))

      # Also call with explicit Zaq.Agent to exercise the default resolution path
      assert is_nil(AgentRouting.first_active_selection(candidates, Zaq.Agent))
    end
  end

  describe "dispatch_message_rating/3" do
    defmodule RatingNodeRouter do
      def dispatch(event) do
        send(self(), {:rating_dispatch, event})
        %{event | response: Process.get(:rating_response, {:ok, :rated})}
      end
    end

    test "builds the canonical rate_message event for a scoped source" do
      attrs = %{channel_user_id: "user-123", rating: 5}

      reference = %{
        provider: "mattermost",
        channel_config_id: 1,
        channel_id: "room",
        source_scope: nil,
        message_id: "post-1"
      }

      assert {:ok, :rated} =
               CommunicationBridge.dispatch_message_rating(
                 {:source, reference},
                 attrs,
                 node_router: RatingNodeRouter
               )

      assert_received {:rating_dispatch, event}
      assert event.opts[:action] == :rate_message
      assert event.request == %{message_ref: {:source, reference}, rater_attrs: attrs}
    end

    test "builds the canonical rate_message event for a message uuid" do
      attrs = %{user_id: 7, rating: 1}

      assert {:ok, :rated} =
               CommunicationBridge.dispatch_message_rating(
                 {:id, "uuid-1"},
                 attrs,
                 node_router: RatingNodeRouter
               )

      assert_received {:rating_dispatch, event}
      assert event.request == %{message_ref: {:id, "uuid-1"}, rater_attrs: attrs}
    end

    test "uses the generated default arity with invalid attrs and returns the engine response" do
      attrs = %{message_id: "smuggled", rating: 5}

      assert {:error, {:invalid_request, %{rater_attrs: ^attrs}}} =
               CommunicationBridge.dispatch_message_rating({:id, "uuid-1"}, attrs)
    end

    test "returns the engine response verbatim, including errors" do
      Process.put(:rating_response, {:error, :not_found})
      on_exit(fn -> Process.delete(:rating_response) end)

      assert {:error, :not_found} =
               CommunicationBridge.dispatch_message_rating(
                 {:external_id, "nope"},
                 %{rating: 5},
                 node_router: RatingNodeRouter
               )
    end

    test "every bridge inherits the seam through `use`" do
      # The dispatch hop must be shared, not reimplemented per bridge.
      assert function_exported?(Zaq.Channels.JidoChatBridge, :dispatch_message_rating, 3)
    end
  end
end
