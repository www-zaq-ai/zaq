defmodule Zaq.Channels.LinkedDeviceAuthenticationTest do
  use Zaq.DataCase, async: false
  use ExUnitProperties

  import ExUnit.CaptureLog

  alias Amarula.Protocol.Auth.AuthUtils
  alias Jido.Chat.{ActionEvent, EventEnvelope}
  alias Jido.Chat.Authentication.Request
  alias Jido.Chat.Storage.Request, as: StorageRequest
  alias Jido.Chat.WhatsApp.{Adapter, ConnectionWorker}
  alias Jido.Chat.WhatsApp.Storage.Request, as: Wire
  alias Jido.Chat.WhatsApp.Storage.Temporary
  alias Jido.Chat.WhatsApp.Transport.NamespaceStorage
  alias Zaq.Accounts
  alias Zaq.Channels.{Bridge, BridgeSupervisor, CommunicationBridge, JidoChatBridge}
  alias Zaq.Engine.{ChannelConfig, Connect, ConnectorLifecycle, LiveUpdateSettings}
  alias Zaq.Engine.Connect.{Credential, Grant}
  alias Zaq.Engine.Extension.HttpCredentials.Contract
  alias Zaq.Event
  alias Zaq.NodeRouter
  alias Zaq.Types.EncryptedString

  defmodule ControlledAdapter do
    alias Jido.Chat.WhatsApp.Adapter

    defdelegate capabilities(), to: Adapter
    defdelegate prepare_connection(opts), to: Adapter
    defdelegate connection_options(binding, opts), to: Adapter
    defdelegate cleanup_connection(listener, binding, opts), to: Adapter

    def send_message(_peer, _message, opts), do: {:ok, Keyword.fetch!(opts, :profile)}

    def listener_child_specs(bridge_id, opts) do
      ingress =
        Map.merge(opts[:ingress], %{transport: __MODULE__, connect_opts: [listener: true]})

      Adapter.listener_child_specs(bridge_id, Keyword.put(opts, :ingress, ingress))
    end

    def authenticate(%{op: :begin} = request, owner, opts) do
      opts = Keyword.merge(opts, transport: __MODULE__, connect_opts: [observer: self()])
      sink = {__MODULE__, :capture_handoff, [self(), Keyword.fetch!(opts, :sink_mfa)]}
      Adapter.authenticate(request, owner, Keyword.put(opts, :sink_mfa, sink))
    end

    def authenticate(request, owner, opts), do: Adapter.authenticate(request, owner, opts)

    def capture_handoff(observer, {module, function, args} = sink, event, opts) do
      send(observer, {:pairing_handoff, sink, event})
      apply(module, function, args ++ [event, opts])
    end

    def connect(config, opts) do
      if opts[:listener] do
        {:ok, self()}
      else
        send(opts[:observer], {:whatsapp_connection, config, self()})
        {:ok, opts[:observer]}
      end
    end

    def logout(observer, _opts) do
      send(observer, :whatsapp_logout)
      :ok
    end

    def stop(_conn, _opts), do: :ok
    def recovery_status(_conn), do: :failed

    def account_identity(_conn) do
      {:ok, %{account_jids: ["15550001@s.whatsapp.net"], display_name: "Provisioned account"}}
    end
  end

  defmodule CleanupRouter do
    alias Zaq.Channels.Api

    def dispatch(event) do
      opts =
        Keyword.put(
          event.opts,
          :storage_root,
          Process.get(:cleanup_root) || raise("missing test directory")
        )

      Api.handle_event(%{event | opts: opts}, opts[:action], %{})
    end
  end

  setup do
    channels = Application.fetch_env!(:zaq, :channels)

    assert {:ok, JidoChatBridge} = Bridge.resolve_bridge("whatsapp")
    assert {:ok, Adapter} = JidoChatBridge.adapter_for("whatsapp")
    assert channels.whatsapp.ingress_mode == :linked_device

    Application.put_env(:zaq, :channels, put_in(channels.whatsapp.adapter, ControlledAdapter))
    on_exit(fn -> Application.put_env(:zaq, :channels, channels) end)

    user = super_admin_fixture()
    {:ok, user} = Accounts.change_password(user, %{password: "StrongPass1!"})
    %{opts: [actor: %{user_id: user.id, provider: "bo"}, owner: self(), attempt: make_ref()]}
  end

  test "routes pairing through the adapter without a saved configuration or ordinary runtime", %{
    opts: opts
  } do
    log =
      capture_log(fn ->
        assert {:ok, %{phase: :pending, session: session}} = authenticate(:begin, opts)

        assert {_, ^session, :worker, _} =
                 List.keyfind(DynamicSupervisor.which_children(BridgeSupervisor), session, 1)

        assert_receive {:whatsapp_connection, config, relay}

        assert %{
                 storage: {Temporary, storage_opts},
                 sync_history: false,
                 sync_full_history: false
               } = config

        storage = Temporary.new(storage_opts)
        assert :ok = Temporary.put(storage, config.profile, :session, "test", "private marker")

        send(relay, {:amarula, :connection_update, %{qr: "private QR"}})

        assert {:ok, %{challenge: %{type: :qr, value: "private QR"}}} =
                 await_phase(:challenge, opts, session)

        send(relay, {:amarula, :connection_update, %{qr: "renewed QR"}})

        assert {:ok, %{challenge: %{value: "renewed QR"}}} =
                 await_challenge("renewed QR", opts, session)

        send(relay, {:amarula, :connection_update, %{connection: :open}})

        assert {:ok, %{account: %{external_id: "+15550001", display_name: "Provisioned account"}}} =
                 await_phase(:authenticated, opts, session)

        assert {:ok, %{phase: :authenticated}} = authenticate(:retry, opts, %{session: session})
        assert {:error, :invalid_request} = authenticate(:confirm, opts, %{session: session})
        assert {:error, :invalid_request} = authenticate(:begin, opts, %{storage_mode: :db})
        refute Repo.get_by(ChannelConfig, provider: "whatsapp")

        for op <- [:persist, :start] do
          assert {:error, :unauthorized} =
                   Request.call({JidoChatBridge, :from_listener, [%{}]}, %{}, %{op: op})
        end

        ref = Process.monitor(session)
        assert {:ok, %{phase: :cancelled}} = authenticate(:cancel, opts, %{session: session})
        assert_receive :whatsapp_logout
        assert_receive {:DOWN, ^ref, :process, ^session, :normal}
        refute Process.alive?(storage_opts[:pid])
      end)

    refute log =~ "private marker"
    refute log =~ "private QR"
    refute log =~ "renewed QR"
  end

  @tag :tmp_dir
  test "confirmation saves one account, seeds files and restores the same profile", %{
    opts: opts,
    tmp_dir: root
  } do
    opts = Keyword.put(opts, :pairing_runtime, storage_root: root)
    assert {:ok, %{session: session}} = authenticate(:begin, opts)

    assert_receive {:whatsapp_connection, %{profile: profile, storage: {Temporary, storage_opts}},
                    relay}

    temp = Temporary.new(storage_opts)
    assert :ok = Temporary.put(temp, profile, :creds, :self, %{key: "private"})
    assert :ok = Temporary.put(temp, profile, :session, "peer", "local")
    send(relay, {:amarula, :connection_update, %{connection: :open}})
    assert {:ok, %{account: %{external_id: account}}} = await_phase(:authenticated, opts, session)
    params = %{session: session, account_id: account}

    assert {:error, :identity_changed} =
             authenticate(:confirm, opts, %{params | account_id: "other"})

    assert {:error, :unauthorized} =
             authenticate(:confirm, Keyword.put(opts, :attempt, make_ref()), params)

    refute Repo.get_by(ChannelConfig, provider: "whatsapp")

    assert {:ok, %{phase: :saved, receipt: %{id: id} = receipt, runtime_pending: false}} =
             authenticate(:confirm, opts, params)

    assert {:ok, %{receipt: ^receipt}} = authenticate(:confirm, opts, params)
    assert [config] = ChannelConfig.list_by_provider("whatsapp")
    assert config.id == id
    assert config.settings["account_id"] == account
    refute config.settings["files_pending"]
    bridge_id = JidoChatBridge.runtime_bridge_id(config)
    on_exit(fn -> BridgeSupervisor.stop_bridge_runtime(config, bridge_id) end)
    assert {:ok, %{listener_pids: [listener]}} = BridgeSupervisor.lookup_runtime(bridge_id)
    assert %{profile: saved_profile} = ConnectionWorker.status(listener)
    assert %{config: %{storage_route: %{root: ^root}}} = :sys.get_state(listener)
    assert :ok = BridgeSupervisor.stop_bridge_runtime(config, bridge_id)

    options = JidoChatBridge.runtime_options(config, storage_root: root)

    assert {:ok, %{profile: ^saved_profile, storage_route: route}} =
             Adapter.prepare_connection(options)

    store =
      NamespaceStorage.new(profile: saved_profile, options: route)

    assert {:ok, %{key: "private"}} =
             NamespaceStorage.get(
               store,
               saved_profile,
               :creds,
               :self
             )

    files = Amarula.Storage.File.new(root: root)
    assert :error = Amarula.Storage.File.get(files, saved_profile, :creds, :self)
    assert {:ok, "local"} = Amarula.Storage.File.get(files, saved_profile, :session, "peer")
  end

  @tag :tmp_dir
  test "only the active listener updates status and delivery uses its profile", %{
    tmp_dir: root,
    opts: opts
  } do
    {config, binding, _} = reconnect_fixture(opts)
    bridge_id = JidoChatBridge.runtime_bridge_id(config)
    on_exit(fn -> BridgeSupervisor.stop_bridge_runtime(config, bridge_id) end)
    assert :ok = JidoChatBridge.start_runtime(config, storage_root: root)
    assert {:ok, %{listener_pids: [listener]}} = BridgeSupervisor.lookup_runtime(bridge_id)

    assert {:ok, %{status: :pending}} = JidoChatBridge.channel_ingress_status(config)
    %{attempt_id: attempt} = ConnectionWorker.status(listener)
    send(listener, {:transport_event, attempt, :connection_update, %{connection: :open}})
    assert %{status: :connected} = ConnectionWorker.status(listener)
    assert :ok = connection_update(config, self(), :error)

    assert {:ok, %{status: :ok, summary: "Ingress listener authenticated"} = status} =
             JidoChatBridge.channel_ingress_status(config)

    refute inspect(status) =~ "private QR"

    assert {:ok, Adapter.connection_profile(binding)} ==
             JidoChatBridge.test_connection(config, "peer")
  end

  @tag :tmp_dir
  test "archive requires a current super admin before clearing an enabled connector", %{
    tmp_dir: root,
    opts: opts
  } do
    {config, id, _} = reconnect_fixture(opts)
    {:ok, admin} = Accounts.change_password(admin_fixture(), %{password: "StrongPass1!"})
    Process.put(:cleanup_root, root)
    request = %{channel_config_id: config.id, provider: config.provider, kind: config.kind}

    for actor <- [nil, %{provider: "bo", user_id: admin.id}] do
      assert {:error, {:ingress_teardown_failed, :unauthorized}} =
               ConnectorLifecycle.archive(request, actor, router: CleanupRouter)

      assert Repo.get_by(Grant, credential_id: id, owner_type: "org")
      assert Repo.get(Credential, id)
      refute Repo.get!(ChannelConfig, config.id).archived_at
    end

    assert {:ok, %{status: :archived}} =
             ConnectorLifecycle.archive(request, opts[:actor], router: CleanupRouter)

    refute Repo.get_by(Grant, credential_id: id, owner_type: "org")
    refute Repo.get(Credential, id)
    assert Repo.get!(ChannelConfig, config.id).archived_at
  end

  @tag :tmp_dir
  test "disable retains the account and offline archive clears only its profile", %{
    tmp_dir: root,
    opts: opts
  } do
    {config, binding, _} = reconnect_fixture(opts)
    profile = Adapter.connection_profile(binding)
    files = Amarula.Storage.File.new(root: root)

    for id <- [profile, "sibling"] do
      assert :ok = Amarula.Storage.File.put(files, id, :session, "peer", "local")
    end

    assert :ok = JidoChatBridge.start_runtime(config, storage_root: root)
    disabled = Repo.update!(Ecto.Changeset.change(config, enabled: false))
    assert :ok = CommunicationBridge.sync_config_runtime(config, disabled)

    assert {:error, :not_running} =
             BridgeSupervisor.lookup_runtime(JidoChatBridge.runtime_bridge_id(config))

    assert Repo.get(Credential, binding)
    assert Repo.get_by(Grant, credential_id: binding, owner_type: "org")
    assert {:ok, "local"} = Amarula.Storage.File.get(files, profile, :session, "peer")

    Process.put(:cleanup_root, root)
    request = %{channel_config_id: config.id, provider: config.provider, kind: config.kind}

    assert {:ok, %{status: :archived, ingress: {:warning, :offline_cleanup}}} =
             ConnectorLifecycle.archive(request, opts[:actor], router: CleanupRouter)

    refute Repo.get(Credential, binding)
    refute Repo.get_by(Grant, credential_id: binding, owner_type: "org")
    assert :error = Amarula.Storage.File.get(files, profile, :session, "peer")
    assert {:ok, "local"} = Amarula.Storage.File.get(files, "sibling", :session, "peer")
  end

  defp connection_update(config, source, status) do
    action =
      ActionEvent.new(%{
        adapter: ControlledAdapter,
        adapter_name: :whatsapp,
        action_id: "connection_update",
        value: "connection_update",
        raw: %{},
        metadata: %{
          category: :connection_lifecycle,
          source: source,
          presentation: %{status: status, summary: "Connected", qr: "private QR"}
        }
      })

    envelope =
      EventEnvelope.new(%{
        adapter_name: :whatsapp,
        event_type: :action,
        payload: action,
        raw: %{}
      })

    JidoChatBridge.from_listener(config, envelope, [])
  end

  test "the private sink rejects mismatched pairing context and incomplete activation", %{
    opts: opts
  } do
    {sink, context, _} = pairing_request(opts)

    for op <- [:persist, :start] do
      assert {:error, :unauthorized} = Request.call(sink, %{}, %{op: op})

      assert {:error, :unauthorized} =
               Request.call(sink, %{context | provider: "other"}, %{op: op})
    end

    assert {:error, :invalid_request} = Request.call(sink, context, %{op: :start, runtime: %{}})
    refute Repo.get_by(ChannelConfig, provider: context.provider)
  end

  test "connector creation requires confidential dispatch and a current super admin", %{
    opts: opts
  } do
    request = %{
      op: :persist,
      provider: "whatsapp",
      attempt_id: Ecto.UUID.generate(),
      account: %{external_id: "+15550001"}
    }

    {:ok, admin} = Accounts.change_password(admin_fixture(), %{password: "StrongPass1!"})

    for {actor, confidential} <- [
          {nil, true},
          {opts[:actor], false},
          {%{provider: "bo", user_id: admin.id}, true}
        ] do
      event =
        Event.new(request, :bo,
          actor: actor,
          opts: [action: :save_linked_device_connector, confidential: confidential]
        )

      assert %{request: nil, response: {:error, :unauthorized}} = NodeRouter.dispatch(event)
    end

    refute Repo.get_by(ChannelConfig, provider: "whatsapp")
  end

  defp pairing_attrs(attempt) do
    %{
      provider: "whatsapp",
      name: "linked_device:whatsapp:#{attempt}",
      auth_kind: "api_key",
      request_format: "raw",
      secret_binding: :grant
    }
  end

  defp pairing_request(
         opts,
         account \\ %{external_id: "+15550001"},
         creds \\ AuthUtils.init_auth_creds()
       ) do
    owner = {opts[:actor].user_id, self(), opts[:attempt]}
    device = %{provider: "whatsapp", attempt_id: Ecto.UUID.generate(), pairing_owner: owner}
    sink = JidoChatBridge.runtime_options(device, [])[:sink_mfa]

    request = %{
      op: :persist,
      attempt_id: device.attempt_id,
      account: account,
      credentials: Wire.encode_records(%{{:creds, :self} => creds})
    }

    {sink, %{provider: device.provider, owner: owner}, request}
  end

  test "pairing stores the adapter's bot ID separately from the confirmed account", %{opts: opts} do
    account = %{external_id: "+15550001", bot_user_id: "456@lid"}
    {sink, context, request} = pairing_request(opts, account)
    assert {:ok, %{receipt: %{id: id}}} = Request.call(sink, context, request)
    config = Repo.get!(ChannelConfig, id)
    assert config.settings["account_id"] == account.external_id
    assert ChannelConfig.jido_chat_bot_user_id(config) == account.bot_user_id
  end

  test "editing the channel preserves the binding and permits ingress changes", %{opts: opts} do
    {config, _, _} = reconnect_fixture(opts)

    {:ok, %{revision: revision}} =
      ConnectorLifecycle.context(config.id, config.provider, config.kind)

    settings = %{
      "connect" => %{"credential_id" => "0"},
      "jido_chat" => %{"ingress" => %{"sync_history" => true}}
    }

    request = %{
      op: :save_configuration,
      id: config.id,
      revision: revision,
      params: %{"settings" => settings},
      policy: %{"enabled" => false}
    }

    assert {:ok, _} = LiveUpdateSettings.execute(request)
    saved = ChannelConfig.get(config.id).settings
    assert saved["connect"] == config.settings["connect"]
    assert saved["jido_chat"] == settings["jido_chat"]
  end

  test "pairing without a bot ID does not substitute the account ID", %{opts: opts} do
    {config, _, _} = reconnect_fixture(opts)
    assert is_nil(ChannelConfig.jido_chat_bot_user_id(config))
  end

  test "a mismatched binding cannot mark pairing files ready", %{opts: opts} do
    {sink, context, request} = pairing_request(opts)
    assert {:ok, %{binding: binding, runtime: id}} = Request.call(sink, context, request)
    runtime = %{binding: binding + 1, runtime: id, connection_options: %{}}
    assert {:error, :unauthorized} = Request.call(sink, context, %{op: :start, runtime: runtime})
    assert Repo.get!(ChannelConfig, id).settings["files_pending"]
  end

  test "persist resumes after a committed grant with no connector and rejects different material",
       %{opts: opts} do
    {sink, context, request} = pairing_request(opts)
    [key] = Map.values(request.credentials)

    attrs = pairing_attrs(request.attempt_id)

    assert {:ok, %{credential_id: id, global_grant: grant}} =
             Connect.save_credential_configuration(nil, attrs, {:replace, %{api_key: key}},
               access_scope: "linked_device"
             )

    {_, _, other} = pairing_request(opts)

    assert {:error, :unauthorized} =
             Request.call(sink, context, %{request | credentials: other.credentials})

    assert {:ok, %{binding: ^id} = saved} = Request.call(sink, context, request)
    assert {:ok, ^saved} = Request.call(sink, context, request)
    assert [%{id: ^id}] = Repo.all(Credential)
    assert [%{id: grant_id, api_key: ^key}] = Repo.all(Grant)
    assert grant_id == grant.grant_id
    assert [config] = ChannelConfig.list_by_provider("whatsapp")
    assert config.settings["connect"]["credential_id"] == to_string(id)
  end

  test "persist rolls back invalid credential records", %{opts: opts} do
    {sink, context, request} = pairing_request(opts)

    for records <- [%{}, %{{"creds", Wire.encode(:self)} => " "}] do
      request = %{request | credentials: records}
      assert {:error, :save_failed} = Request.call(sink, context, request)
      refute Repo.get_by(Credential, provider: "whatsapp")
      refute Repo.get_by(Grant, provider: "whatsapp")
    end
  end

  @tag :tmp_dir
  test "persist encrypts the exact credential record delivered by the WhatsApp pairing sink", %{
    opts: opts,
    tmp_dir: root
  } do
    opts = Keyword.put(opts, :pairing_runtime, storage_root: root)
    assert {:ok, %{session: session}} = authenticate(:begin, opts)

    assert_receive {:whatsapp_connection, %{profile: profile, storage: {Temporary, storage_opts}},
                    relay}

    creds = AuthUtils.init_auth_creds()
    storage = Temporary.new(storage_opts)
    assert :ok = Temporary.put(storage, profile, :creds, :self, creds)
    assert :ok = Temporary.put(storage, profile, :session, "peer", "file only")
    send(relay, {:amarula, :connection_update, %{connection: :open}})
    assert {:ok, %{account: %{external_id: account}}} = await_phase(:authenticated, opts, session)
    refute Repo.get_by(Grant, provider: "whatsapp")

    assert {:ok, %{phase: :saved, receipt: %{id: connector_id} = receipt}} =
             authenticate(:confirm, opts, %{session: session, account_id: account})

    assert_receive {:pairing_handoff, sink, %Request{context: context, request: request}}
    assert %{op: :persist, account: %{external_id: ^account}, credentials: records} = request
    assert [{{"creds", key}, value}] = Map.to_list(records)
    assert {:ok, :self} = Wire.decode(key)
    assert {:ok, ^creds} = Wire.decode(value)

    retry = %{
      request
      | credentials: Wire.encode_records(%{{:creds, :self} => AuthUtils.init_auth_creds()})
    }

    assert {:ok, %{receipt: ^receipt, binding: id, runtime: ^connector_id}} =
             Request.call(sink, context, retry)

    assert [%{id: ^connector_id} = config] = ChannelConfig.list_by_provider("whatsapp")
    bridge_id = JidoChatBridge.runtime_bridge_id(config)
    on_exit(fn -> BridgeSupervisor.stop_bridge_runtime(config, bridge_id) end)

    assert {:ok, ^value} =
             StorageRequest.call(sink, id, %{op: :get, namespace: "creds", key: key})

    assert %Credential{
             secret_binding: :grant,
             api_key: nil,
             access_scope: "linked_device",
             metadata: metadata
           } =
             Repo.get!(Credential, id)

    assert metadata == %{}

    assert %Grant{owner_type: "org", auth_kind: "api_key", api_key: ^value, subject: nil} =
             Repo.get_by!(Grant, credential_id: id)

    ciphertext =
      Repo.one!(
        from g in Grant, where: g.credential_id == ^id, select: fragment("?::text", g.api_key)
      )

    assert EncryptedString.encrypted?(ciphertext)
    assert {:ok, ^value} = EncryptedString.decrypt(ciphertext)
    assert {:ok, %{phase: :cancelled}} = authenticate(:cancel, opts, %{session: session})

    assert {:error, :unauthorized} =
             Request.call(sink, context, %{request | account: %{external_id: "other"}})
  end

  @tag :tmp_dir
  test "reconnect reads the original grant through the adapter sink", %{opts: opts, tmp_dir: root} do
    {config, id, creds} = reconnect_fixture(opts)

    runtime =
      JidoChatBridge.runtime_options(%{id: config.id, provider: config.provider},
        storage_root: root
      )

    assert {:ok, %{profile: profile, storage_route: route}} = Adapter.prepare_connection(runtime)
    assert route.binding == id
    store = NamespaceStorage.new(profile: profile, options: route)
    assert {:ok, ^creds} = NamespaceStorage.get(store, profile, :creds, :self)

    assert {:ok, _} = Connect.revoke_credential_grant(id, :org)
    assert {:error, :storage_unavailable} = NamespaceStorage.get(store, profile, :creds, :self)
  end

  @tag :tmp_dir
  test "put replaces the encrypted grant in place and reconnect reads the update", %{
    opts: opts,
    tmp_dir: root
  } do
    {config, id, creds} = reconnect_fixture(opts)
    grant_id = Repo.get_by!(Grant, credential_id: id, owner_type: "org").id
    runtime = JidoChatBridge.runtime_options(config, storage_root: root)
    assert {:ok, %{profile: profile, storage_route: route}} = Adapter.prepare_connection(runtime)
    store = NamespaceStorage.new(profile: profile, options: route)
    updated = Map.put(creds, :routing_info, <<0, 255>>)
    encoded = Wire.encode(updated)

    assert :ok = NamespaceStorage.put(store, profile, :creds, :self, updated)
    assert %Grant{id: ^grant_id} = Repo.get_by!(Grant, credential_id: id, owner_type: "org")

    ciphertext =
      Repo.one!(from g in Grant, where: g.id == ^grant_id, select: fragment("?::text", g.api_key))

    assert EncryptedString.encrypted?(ciphertext)
    assert {:ok, ^encoded} = EncryptedString.decrypt(ciphertext)

    assert {:ok, %{profile: ^profile, storage_route: rebound}} =
             Adapter.prepare_connection(runtime)

    assert rebound.binding == id
    reopened = NamespaceStorage.new(profile: profile, options: rebound)
    assert {:ok, ^updated} = NamespaceStorage.get(reopened, profile, :creds, :self)

    assert :ok = NamespaceStorage.clear(reopened, profile)

    assert {:error, :storage_unavailable} =
             NamespaceStorage.put(store, profile, :creds, :self, creds)

    refute Repo.get_by(Grant, credential_id: id, owner_type: "org")
  end

  test "put rejects a different binding, namespace, revoked grant or disabled connector", %{
    opts: opts
  } do
    {config, id, _} = reconnect_fixture(opts)
    {_, other_id, _} = reconnect_fixture(opts)
    sink = JidoChatBridge.runtime_options(config, [])[:sink_mfa]
    put = %{op: :put, namespace: "creds", key: Wire.encode(:self), value: Wire.encode(%{})}
    other = Repo.get_by!(Grant, credential_id: other_id)
    assert {:error, :unauthorized} = StorageRequest.call(sink, other_id, put)
    assert {:error, :unauthorized} = StorageRequest.call(sink, id, %{put | namespace: "session"})
    assert Repo.get!(Grant, other.id).api_key == other.api_key

    assert {:ok, _} = Connect.revoke_credential_grant(id, :org)
    assert {:error, :storage_unavailable} = StorageRequest.call(sink, id, put)
    assert Repo.get_by!(Grant, credential_id: id).status == "revoked"

    Repo.update!(Ecto.Changeset.change(config, enabled: false))
    assert {:error, :unauthorized} = StorageRequest.call(sink, id, put)
  end

  test "reconnect credentials stay out of shared and extension lookups", %{opts: opts} do
    {_, id, _} = reconnect_fixture(opts)

    refute Enum.any?(Connect.list_credentials(), &(&1.id == id))
    assert {:error, :not_found} = Connect.fetch_credential(id)
    assert {:error, :not_found} = Connect.fetch_credential(id, Contract.execution_access())
    assert {:error, :not_found} = Connect.issue_grant(%{credential_id: id})
  end

  test "reconnect reports a corrupt grant without overwriting it", %{opts: opts} do
    {config, id, _} = reconnect_fixture(opts)
    sink = JidoChatBridge.runtime_options(config, [])[:sink_mfa]
    get = %{op: :get, namespace: "creds", key: Wire.encode(:self)}
    grant = Repo.get_by!(Grant, credential_id: id, owner_type: "org")
    Repo.query!("UPDATE connect_grants SET api_key = 'enc:v1:broken' WHERE id = $1", [grant.id])

    assert {:error, :storage_unavailable} = StorageRequest.call(sink, id, get)

    assert [["enc:v1:broken"]] ==
             Repo.query!("SELECT api_key FROM connect_grants WHERE id = $1", [grant.id]).rows
  end

  test "reconnect requires confidential dispatch and the current connector's own binding", %{
    opts: opts
  } do
    {config, id, _} = reconnect_fixture(opts)
    {_, other_id, _} = reconnect_fixture(opts)
    runtime = JidoChatBridge.runtime_options(config, [])
    sink = runtime[:sink_mfa]
    get = %{op: :get, namespace: "creds", key: Wire.encode(:self)}

    event =
      Event.new(%{credential_id: id, connector_id: config.id}, :engine,
        actor: %{kind: :system, subject: "channel-runtime"},
        opts: [
          action: :resolve_runtime_credential,
          credential_access: [access_scopes: ["linked_device"]]
        ]
      )

    assert %{request: nil, response: {:error, :unauthorized}} = NodeRouter.dispatch(event)
    assert {:error, :unauthorized} = StorageRequest.call(sink, other_id, get)
    assert {:error, :unauthorized} = StorageRequest.call(sink, id, %{get | namespace: "session"})
    assert {:error, :unauthorized} = StorageRequest.call(sink, other_id, %{op: :clear})
    assert Repo.get_by!(Grant, credential_id: other_id)

    Repo.update!(Ecto.Changeset.change(config, enabled: false))
    assert {:error, :unauthorized} = StorageRequest.call(sink, id, %{op: :clear})
    assert Repo.get_by!(Grant, credential_id: id)
    assert {:error, :unauthorized} = StorageRequest.call(sink, id, get)
    assert {:error, :unauthorized} = Adapter.prepare_connection(runtime)
  end

  @tag :tmp_dir
  test "clear deletes only the bound credential and grant and tolerates retries", %{
    opts: opts,
    tmp_dir: root
  } do
    {config, id, _} = reconnect_fixture(opts)
    {_, other_id, _} = reconnect_fixture(opts)
    other_grant = Repo.get_by!(Grant, credential_id: other_id)
    runtime = JidoChatBridge.runtime_options(config, storage_root: root)
    assert {:ok, %{profile: profile, storage_route: route}} = Adapter.prepare_connection(runtime)
    assert route.binding == id
    store = NamespaceStorage.new(profile: profile, options: route)

    assert :ok = NamespaceStorage.clear(store, profile)
    refute Repo.get_by(Grant, credential_id: id, owner_type: "org")
    refute Repo.get(Credential, id)
    assert Repo.get(Credential, other_id)
    assert {:error, :storage_unavailable} = NamespaceStorage.get(store, profile, :creds, :self)
    assert :ok = NamespaceStorage.clear(store, profile)
    assert Repo.get!(Grant, other_grant.id) == other_grant
  end

  test "reconnect rejects a missing runtime actor and a mismatched pinned credential", %{
    opts: opts
  } do
    {config, id, _} = reconnect_fixture(opts)

    request = %{credential_id: id, connector_id: config.id}

    event =
      Event.new(request, :engine,
        opts: [
          action: :resolve_runtime_credential,
          confidential: true,
          credential_access: [access_scopes: ["linked_device"]]
        ]
      )

    assert %{request: nil, response: {:error, :unauthorized}} = NodeRouter.dispatch(event)

    pinned = Map.put(config, :device_binding, id + 1)
    get = %{op: :get, namespace: "creds", key: Wire.encode(:self)}

    for operation <- [get, %{op: :clear}] do
      callback = %StorageRequest{binding: id, request: operation}
      assert {:error, :unauthorized} = JidoChatBridge.from_listener(pinned, callback, [])
    end

    assert Repo.get_by!(Grant, credential_id: id)
  end

  test "persist requires confidential dispatch and the credential owner's current BO actor", %{
    opts: opts
  } do
    actor = opts[:actor]

    request = %{
      credential_id: nil,
      provider: "whatsapp",
      attempt_id: Ecto.UUID.generate(),
      owner_id: actor.user_id,
      global: %{api_key: "opaque"}
    }

    mismatch = %{request | owner_id: actor.user_id + 1}

    for {identity, confidential, params} <- [
          {actor, false, request},
          {nil, true, request},
          {actor, true, mismatch}
        ] do
      event =
        Event.new(params, :engine,
          actor: identity,
          opts: [
            action: :connect_save_credential_configuration,
            confidential: confidential,
            credential_access: [access_scopes: ["linked_device"]]
          ]
        )

      assert %{request: nil, response: {:error, :unauthorized}} = NodeRouter.dispatch(event)
    end

    refute Repo.get_by(Credential, provider: "whatsapp")
  end

  defp reconnect_fixture(opts) do
    creds = AuthUtils.init_auth_creds()
    {sink, context, request} = pairing_request(opts, %{external_id: Ecto.UUID.generate()}, creds)

    assert {:ok, %{receipt: %{id: connector_id}, binding: id, runtime: connector_id}} =
             Request.call(sink, context, request)

    event =
      Event.new(
        %{
          op: :start,
          id: connector_id,
          provider: context.provider,
          attempt_id: request.attempt_id,
          credential_id: id
        },
        :bo,
        actor: opts[:actor],
        opts: [action: :save_linked_device_connector, confidential: true]
      )

    assert {:ok, config} = NodeRouter.dispatch(event).response

    {config, id, creds}
  end

  test "commands require a confidential event, a current super admin, and the same owner and attempt",
       %{
         opts: opts
       } do
    outsider = admin_fixture()
    {:ok, outsider} = Accounts.change_password(outsider, %{password: "StrongPass1!"})

    assert {:error, :unauthorized} = authenticate(:begin, Keyword.put(opts, :confidential, false))
    assert {:error, :unauthorized} = authenticate(:begin, Keyword.put(opts, :actor, nil))

    assert {:error, :unauthorized} =
             authenticate(
               :begin,
               Keyword.put(opts, :actor, %{user_id: outsider.id, provider: "bo"})
             )

    assert {:error, :unsupported} = authenticate(:begin, opts, %{provider: "telegram"})
    assert {:error, :unsupported} = authenticate(:begin, opts, %{provider: "email"})

    assert {:error, {:no_bridge, "unsupported-example"}} =
             authenticate(:begin, opts, %{provider: "unsupported-example"})

    owner = spawn(fn -> receive do: (:stop -> :ok) end)
    assert {:ok, %{session: session}} = authenticate(:begin, Keyword.put(opts, :owner, owner))
    assert_receive {:whatsapp_connection, config, _relay}
    %{storage: {Temporary, storage_opts}} = config
    assert {:error, :unauthorized} = authenticate(:status, opts, %{session: session})

    assert {:error, :unauthorized} =
             authenticate(:cancel, Keyword.merge(opts, owner: owner, attempt: make_ref()), %{
               session: session
             })

    ref = Process.monitor(session)
    send(owner, :stop)
    assert_receive :whatsapp_logout
    assert_receive {:DOWN, ^ref, :process, ^session, :normal}
    refute Process.alive?(storage_opts[:pid])
  end

  test "expiry clears the session and its temporary storage", %{opts: opts} do
    assert {:ok, %{session: session}} = authenticate(:begin, opts)
    assert_receive {:whatsapp_connection, %{storage: {Temporary, storage_opts}}, _relay}
    ref = Process.monitor(session)
    send(session, :expire)
    assert_receive :whatsapp_logout
    assert_receive {:DOWN, ^ref, :process, ^session, :normal}
    refute Process.alive?(storage_opts[:pid])
    assert {:error, :pairing_expired} = authenticate(:status, opts, %{session: session})
  end

  test "configured data-source providers do not accept linked-device commands", %{opts: opts} do
    assert {:error, :unsupported} = authenticate(:begin, opts, %{provider: "google_drive"})
  end

  property "request fields cannot supply trusted pairing ownership", %{opts: opts} do
    assert {:ok, %{session: session}} = authenticate(:begin, opts)
    assert_receive {:whatsapp_connection, _config, _relay}
    wrong_attempt = Keyword.put(opts, :attempt, make_ref())

    check all(
            op <- member_of([:status, :retry, :cancel]),
            owner_key <- member_of([:owner, :pairing_owner, "owner", "pairing_owner"]),
            attempt_key <- member_of([:attempt, :pairing_attempt, "attempt", "pairing_attempt"]),
            max_runs: 16
          ) do
      params = %{owner_key => opts[:owner], attempt_key => opts[:attempt], session: session}

      assert {:error, :invalid_request} = authenticate(op, wrong_attempt, params)
    end

    assert {:ok, %{phase: :cancelled}} = authenticate(:cancel, opts, %{session: session})
  end

  defp authenticate(operation, opts, extra \\ %{}) do
    request = Map.merge(%{provider: "whatsapp", op: operation}, extra)

    request
    |> Event.new(:channels,
      actor: opts[:actor],
      opts: [
        action: :auth_handshake,
        confidential: Keyword.get(opts, :confidential, true),
        pairing_owner: opts[:owner],
        pairing_attempt: opts[:attempt],
        pairing_runtime: Keyword.get(opts, :pairing_runtime, [])
      ]
    )
    |> NodeRouter.dispatch()
    |> Map.fetch!(:response)
  end

  defp await_phase(phase, opts, session) do
    await_status(opts, session, &match?(%{phase: ^phase}, &1))
  end

  defp await_challenge(value, opts, session) do
    await_status(opts, session, &match?(%{challenge: %{value: ^value}}, &1))
  end

  defp await_status(opts, session, matches?) do
    Enum.reduce_while(1..500, nil, fn _, _ ->
      {:ok, status} = authenticate(:status, opts, %{session: session})

      if matches?.(status) do
        {:halt, {:ok, status}}
      else
        Process.sleep(2)
        {:cont, {:error, status}}
      end
    end)
  end
end
