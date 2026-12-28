defmodule Zaq.Channels.LinkedDeviceAuthenticationTest do
  use Zaq.DataCase, async: false
  use ExUnitProperties

  import ExUnit.CaptureLog

  alias Jido.Chat.Authentication.Request
  alias Jido.Chat.WhatsApp.Adapter
  alias Jido.Chat.WhatsApp.Storage.Temporary
  alias Zaq.Accounts
  alias Zaq.Channels.{Bridge, BridgeSupervisor, JidoChatBridge}
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Event
  alias Zaq.NodeRouter

  defmodule ControlledAdapter do
    alias Jido.Chat.WhatsApp.Adapter

    defdelegate capabilities(), to: Adapter

    def authenticate(%{op: :begin} = request, owner, opts) do
      opts = Keyword.merge(opts, transport: __MODULE__, connect_opts: [observer: self()])
      Adapter.authenticate(request, owner, opts)
    end

    def authenticate(request, owner, opts), do: Adapter.authenticate(request, owner, opts)

    def connect(config, opts) do
      send(opts[:observer], {:whatsapp_connection, config, self()})
      {:ok, opts[:observer]}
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
          assert {:error, :confirmation_unavailable} =
                   Request.call({JidoChatBridge, :reject_pairing_handoff, []}, %{}, %{op: op})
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
        pairing_attempt: opts[:attempt]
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
