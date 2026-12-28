defmodule Zaq.Channels.LinkedDeviceAuthenticationTest do
  use Zaq.DataCase, async: false
  use ExUnitProperties

  import ExUnit.CaptureLog

  alias Jido.Chat.{ActionEvent, EventEnvelope}
  alias Jido.Chat.Authentication.Request
  alias Jido.Chat.WhatsApp.{Adapter, ConnectionWorker}
  alias Jido.Chat.WhatsApp.Storage.Temporary
  alias Jido.Chat.WhatsApp.Transport.NamespaceStorage
  alias Zaq.Accounts
  alias Zaq.Channels.{Bridge, BridgeSupervisor, CommunicationBridge, JidoChatBridge}
  alias Zaq.Engine.{ChannelConfig, ConnectorLifecycle}
  alias Zaq.Engine.Connect.{Credential, LinkedDeviceCredentials}
  alias Zaq.Event
  alias Zaq.NodeRouter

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
      Adapter.authenticate(request, owner, opts)
    end

    def authenticate(request, owner, opts), do: Adapter.authenticate(request, owner, opts)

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
  test "only the active listener updates status and delivery uses its profile", %{tmp_dir: root} do
    {config, binding} = saved_device()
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
  test "disable retains the account and offline archive clears only its profile", %{
    tmp_dir: root,
    opts: opts
  } do
    {config, binding} = saved_device()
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

    assert Repo.get(Credential, binding.credential_id)
    assert {:ok, "local"} = Amarula.Storage.File.get(files, profile, :session, "peer")

    Process.put(:cleanup_root, root)
    request = %{channel_config_id: config.id, provider: config.provider, kind: config.kind}

    assert {:ok, %{status: :archived, ingress: {:warning, :offline_cleanup}}} =
             ConnectorLifecycle.archive(request, opts[:actor], router: CleanupRouter)

    refute Repo.get(Credential, binding.credential_id)
    assert :error = Amarula.Storage.File.get(files, profile, :session, "peer")
    assert {:ok, "local"} = Amarula.Storage.File.get(files, "sibling", :session, "peer")
  end

  defp saved_device do
    config =
      Repo.insert!(%ChannelConfig{
        name: Ecto.UUID.generate(),
        provider: "whatsapp",
        kind: "retrieval",
        enabled: true,
        url: "",
        token: "",
        settings: %{"account_id" => Ecto.UUID.generate()}
      })

    {:ok, binding} =
      LinkedDeviceCredentials.provision(
        config,
        %{{"creds", "self"} => "opaque"},
        Ecto.UUID.generate()
      )

    {config, binding}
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
    attempt = %{provider: "whatsapp", attempt_id: Ecto.UUID.generate()}
    sink = JidoChatBridge.runtime_options(attempt, [])[:sink_mfa]
    owner = {opts[:actor].user_id, self(), opts[:attempt]}
    context = %{provider: attempt.provider, owner: owner}

    for op <- [:persist, :start] do
      assert {:error, :unauthorized} = Request.call(sink, %{}, %{op: op})

      assert {:error, :unauthorized} =
               Request.call(sink, %{context | provider: "other"}, %{op: op})
    end

    assert {:error, :invalid_request} = Request.call(sink, context, %{op: :start, runtime: %{}})
    refute Repo.get_by(ChannelConfig, provider: attempt.provider)
  end

  test "a failed save rolls back the connector and retries return the first receipt", %{
    opts: opts
  } do
    attempt = %{provider: "whatsapp", attempt_id: Ecto.UUID.generate()}
    sink = JidoChatBridge.runtime_options(attempt, [])[:sink_mfa]
    context = %{provider: attempt.provider, owner: {opts[:actor].user_id, self(), opts[:attempt]}}

    request = %{
      op: :persist,
      attempt_id: attempt.attempt_id,
      account: %{external_id: "+15550001"},
      credentials: %{}
    }

    assert {:error, :save_failed} = Request.call(sink, context, request)
    refute Repo.get_by(ChannelConfig, provider: "whatsapp")
    request = %{request | credentials: %{{"creds", "self"} => "opaque"}}
    assert {:ok, result} = Request.call(sink, context, request)
    assert {:ok, ^result} = Request.call(sink, context, request)
    assert [config] = ChannelConfig.list_by_provider("whatsapp")

    assert {:error, :files_pending} =
             Adapter.prepare_connection(JidoChatBridge.runtime_options(config, []))

    assert {:error, :unauthorized} =
             Request.call(sink, context, %{request | account: %{external_id: "other"}})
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
        action: :authenticate_linked_device,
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
