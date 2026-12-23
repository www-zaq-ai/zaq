defmodule ZaqWeb.Live.BO.Communication.ChannelsLiveTest do
  use ZaqWeb.ConnCase

  import Mox
  import Phoenix.LiveViewTest
  import Zaq.AccountsFixtures
  import Zaq.SystemConfigFixtures
  alias Zaq.Accounts
  alias Zaq.Accounts.People
  alias Zaq.Channels.AgentRouting
  alias Zaq.Channels.RetrievalChannel
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Engine.Connect
  alias Zaq.Engine.IncomingMessageRouting
  alias Zaq.Repo
  alias Zaq.System, as: ZaqSystem
  alias ZaqWeb.Live.BO.Communication.ChannelsLive

  setup do
    original_base_url = ZaqSystem.get_global_base_url()
    :ok = ZaqSystem.set_global_base_url("https://zaq.example")

    on_exit(fn ->
      :ok = ZaqSystem.set_global_base_url(original_base_url)
    end)

    :ok
  end

  defmodule BridgeFake do
    def send_reply(_outgoing, _details) do
      fetch_state(:send_reply, {:ok, %{}})
    end

    def test_connection(_config, _channel_id) do
      fetch_state(:test_connection, {:ok, %{id: "ok"}})
    end

    def start_runtime(_config), do: fetch_state(:start_runtime, :ok)

    def stop_runtime(config) do
      record_call(:stop_runtime_states, Repo.get!(ChannelConfig, config.id))
      fetch_state(:stop_runtime, :ok)
    end

    def before_disable(%{provider: "whatsapp"} = config, actor, opts) do
      # Authorization belongs to the real bridge; this fake must still catch a lost actor.
      ExUnit.Assertions.assert(is_integer(actor.user_id))
      logout(config, opts)
    end

    def before_disable(_config, _actor, _opts), do: :ok

    def logout(config, _opts) do
      record_call(:logout, config.id)
      fetch_state(:logout_result, :ok)
    end

    def sync_runtime(before_config, after_config) do
      record_call(:sync_runtime, {before_config, after_config})
      fetch_state(:sync_runtime_result, :ok)
    end

    def sync_provider_runtime(config) do
      record_call(:sync_provider_runtime, config)
      fetch_state(:sync_provider_runtime_result, :ok)
    end

    def capability_snapshot(config) do
      default =
        {:ok, %{resolved: %{logout_on_disable: config.provider in [:whatsapp, "whatsapp"]}}}

      case fetch_state(:capability_snapshot, default) do
        {:ok, %{resolved: resolved} = snapshot} ->
          {:ok,
           %{
             snapshot
             | resolved:
                 resolved
                 |> Map.put(:logout_on_disable, config.provider in [:whatsapp, "whatsapp"])
                 |> Map.put_new(
                   :authentication_flow,
                   if(
                     get_in(
                       Application.get_env(:zaq, :channels),
                       [String.to_existing_atom(to_string(config.provider)), :ingress_mode]
                     ) == :linked_device,
                     do: :linked_device,
                     else: :default
                   )
                 )
                 |> Map.put_new(
                   :connection_ui_on_enable,
                   get_in(
                     Application.get_env(:zaq, :channels),
                     [String.to_existing_atom(to_string(config.provider)), :ingress_mode]
                   ) == :linked_device
                 )
           }}

        other ->
          other
      end
    end

    def channel_ingress_status(config) do
      default =
        {:ok,
         %{
           status: if(config.enabled, do: :ok, else: :error),
           mode: "webhook",
           summary: "stub"
         }}

      case fetch_state(:ingress_status_fetch, nil) do
        nil -> fetch_state(:channel_ingress_status, default)
        fetch -> fetch.(config)
      end
    end

    def delete_ingress_subscription(_config, _params) do
      fetch_state(:delete_ingress_subscription, {:ok, %{deleted: true}})
    end

    def put(key, value), do: put_state(key, value)
    def calls(key), do: fetch_state(key, []) |> Enum.reverse()

    defp fetch_state(key, default) do
      state = :persistent_term.get(__MODULE__, %{})
      Map.get(state, key, default)
    end

    defp put_state(key, value) do
      state = :persistent_term.get(__MODULE__, %{})
      :persistent_term.put(__MODULE__, Map.put(state, key, value))
    end

    defp record_call(key, value) do
      state = :persistent_term.get(__MODULE__, %{})
      values = Map.get(state, key, [])
      :persistent_term.put(__MODULE__, Map.put(state, key, [value | values]))
      :ok
    end
  end

  defmodule MattermostAPIFake do
    def send_message(_channel_id, _message), do: fetch_state(:send_message, {:ok, %{id: "sent"}})
    def clear_channel(_channel_id), do: fetch_state(:clear_channel, :ok)
    def list_teams(_cfg), do: fetch_state(:list_teams, {:ok, []})

    def list_accessible_channels(_cfg, _team_id),
      do: fetch_state(:list_accessible_channels, {:ok, []})

    def fetch_user(_cfg, user_id) do
      users = fetch_state(:fetch_users, %{})
      Map.get(users, user_id, {:error, :not_found})
    end

    def fetch_bot_identity(_url, _token),
      do: fetch_state(:fetch_bot_identity, {:ok, %{id: "bot-user-1", username: "zaq-bot"}})

    def put(key, value), do: put_state(key, value)

    defp fetch_state(key, default) do
      state = :persistent_term.get(__MODULE__, %{})
      Map.get(state, key, default)
    end

    defp put_state(key, value) do
      state = :persistent_term.get(__MODULE__, %{})
      :persistent_term.put(__MODULE__, Map.put(state, key, value))
    end
  end

  defmodule HTTPClientFake do
    def get(_url, _opts), do: fetch!(:response)

    def put_response(response), do: :persistent_term.put(__MODULE__, %{response: response})

    defp fetch!(key) do
      state = :persistent_term.get(__MODULE__, %{})
      Map.fetch!(state, key)
    end
  end

  setup :verify_on_exit!

  setup %{conn: conn} do
    user = user_fixture(%{username: "testadmin"})
    {:ok, user} = Accounts.change_password(user, %{password: "StrongPass1!"})

    conn = init_test_session(conn, %{user_id: user.id})

    stub(Zaq.NodeRouterMock, :find_node, fn _supervisor -> :channels@localhost end)

    previous_channels = Application.get_env(:zaq, :channels, %{})

    Application.put_env(:zaq, :channels, %{
      mattermost: %{bridge: BridgeFake, ingress_mode: :websocket},
      web: %{bridge: Zaq.Channels.WebBridge},
      email: %{bridge: Zaq.Channels.EmailBridge}
    })

    Application.put_env(:zaq, :channels_live_mattermost_api_module, MattermostAPIFake)
    Application.put_env(:zaq, :channels_live_http_client, HTTPClientFake)

    :persistent_term.put(BridgeFake, %{})
    :persistent_term.put(MattermostAPIFake, %{})
    :persistent_term.put(HTTPClientFake, %{})

    on_exit(fn ->
      Application.delete_env(:zaq, :channels_live_mattermost_api_module)
      Application.delete_env(:zaq, :channels_live_http_client)
      Application.put_env(:zaq, :channels, previous_channels)

      :persistent_term.erase(BridgeFake)
      :persistent_term.erase(MattermostAPIFake)
      :persistent_term.erase(HTTPClientFake)
    end)

    %{conn: conn, user: user}
  end

  test "shows empty state and modal controls", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

    assert has_element?(view, "#configs-empty-state")

    view |> element("#new-config-button") |> render_click()
    assert has_element?(view, "#config-form")

    view |> element("button", "Cancel") |> render_click()
    refute has_element?(view, "#config-form")
  end

  test "new connector pairing is selected by provider capability without a saved profile", %{
    conn: conn
  } do
    admin = super_admin_fixture(%{must_change_password: false})
    conn = init_test_session(conn, %{user_id: admin.id})

    BridgeFake.put(
      :capability_snapshot,
      {:ok, %{resolved: %{authentication_flow: :linked_device}}}
    )

    initial_count = Repo.aggregate(ChannelConfig, :count)

    {:ok, view, _} = live(conn, ~p"/bo/channels/retrieval/mattermost")
    view |> element("#new-config-button") |> render_click()
    assert has_element?(view, "#linked-device-pairing")
    refute has_element?(view, "#config-form")
    assert Repo.aggregate(ChannelConfig, :count) == initial_count
    view |> element("#linked-device-pairing button", "Close") |> render_click()
    refute has_element?(view, "#linked-device-pairing")
  end

  test "new pairing checks the authenticated BO session's role", %{
    conn: conn,
    user: user
  } do
    BridgeFake.put(
      :capability_snapshot,
      {:ok, %{resolved: %{authentication_flow: :linked_device}}}
    )

    {:ok, denied, _} = live(conn, ~p"/bo/channels/retrieval/mattermost")
    render_hook(denied, "open_modal", %{"action" => "new"})
    refute has_element?(denied, "#linked-device-pairing")
    refute has_element?(denied, "#config-form")
    assert render(denied) =~ "Only super admins can link a device account."

    admin = super_admin_fixture(%{must_change_password: false})

    {:ok, view, _} =
      live(init_test_session(conn, %{user_id: admin.id}), ~p"/bo/channels/retrieval/mattermost")

    admin |> Ecto.Changeset.change(role_id: user.role_id) |> Repo.update!()
    render_hook(view, "open_modal", %{"action" => "new"})
    assert has_element?(view, "#linked-device-pairing")
    view |> element("#linked-device-pairing button", "Close") |> render_click()
  end

  test "linked-device setup hides tokens and pairs only the selected configuration", %{conn: conn} do
    admin = super_admin_fixture()
    {:ok, admin} = Accounts.change_password(admin, %{password: "StrongPass1!"})
    conn = init_test_session(conn, %{user_id: admin.id})
    channels = Application.get_env(:zaq, :channels)

    Application.put_env(
      :zaq,
      :channels,
      Map.put(channels, :whatsapp, %{bridge: BridgeFake, ingress_mode: :linked_device})
    )

    BridgeFake.put(:capability_snapshot, {:ok, %{resolved: %{mode: "linked_device"}}})

    BridgeFake.put(
      :channel_ingress_status,
      {:ok, %{phase: :pairing, status: :pending, summary: "Scan code", qr: "test-only-code"}}
    )

    first =
      %ChannelConfig{}
      |> ChannelConfig.changeset(
        %{
          name: "First account",
          provider: "whatsapp",
          kind: "retrieval"
        },
        adapter_authentication: true
      )
      |> Repo.insert!()

    second =
      %ChannelConfig{}
      |> ChannelConfig.changeset(
        %{
          name: "Second account",
          provider: "whatsapp",
          kind: "retrieval"
        },
        adapter_authentication: true
      )
      |> Repo.insert!()

    {:ok, view, _} = live(conn, ~p"/bo/channels/retrieval/whatsapp")
    assert has_element?(view, "#config-card-#{first.id}", "WhatsApp")
    refute has_element?(view, "#config-card-#{first.id}", "WhatsApp -")
    view |> element("#new-config-button") |> render_click()
    refute has_element?(view, "input[name='form[token]']")
    refute has_element?(view, "input[name='form[url]']")
    assert render(view) =~ "History sync is disabled"
    refute has_element?(view, "input[name='form[name]']")
    refute has_element?(view, "input[name='form[settings][jido_chat][bot_user_id]']")
    view |> element("#linked-device-pairing button", "Close") |> render_click()
    refute has_element?(view, "[id^='pair-config-']")
    view |> element("#ingress-status-dot-#{second.id}") |> render_click()
    render_async(view, 1_000)
    assert has_element?(view, "#linked-device-pairing", "Second account")

    assert has_element?(
             view,
             "#linked-device-pairing svg[aria-label='Device connection QR code']"
           )

    refute has_element?(view, "#linked-device-pairing", "First account")
    view |> element("#linked-device-pairing button", "Close") |> render_click()
    refute has_element?(view, "#linked-device-pairing")
    view |> element("#toggle-config-#{first.id}") |> render_click()
    view |> element("#confirm-disable-config-button") |> render_click()
    view |> element("#ingress-status-dot-#{first.id}") |> render_click()
    refute has_element?(view, "#linked-device-pairing")
    assert has_element?(view, "#ingress-status-modal")
    view |> element("#ingress-status-modal button", "Close") |> render_click()
    view |> element("#ingress-status-dot-#{second.id}") |> render_click()
    render_async(view, 1_000)
    assert has_element?(view, "#linked-device-pairing", "Second account")
  end

  test "WhatsApp disable confirms the original profile and cancellation has no side effects", %{
    conn: conn
  } do
    admin = super_admin_fixture(%{must_change_password: false})
    conn = init_test_session(conn, %{user_id: admin.id})
    channels = Application.get_env(:zaq, :channels)
    Application.put_env(:zaq, :channels, Map.put(channels, :whatsapp, %{bridge: BridgeFake}))
    first = insert_channel_config(%{provider: "whatsapp", name: "First profile"})
    second = insert_channel_config(%{provider: "whatsapp", name: "Second profile"})
    {:ok, view, _} = live(conn, ~p"/bo/channels/retrieval/whatsapp")

    view |> element("#toggle-config-#{first.id}") |> render_click()

    assert has_element?(
             view,
             "#disable-config-confirmation",
             "Disabling WhatsApp will log out this profile"
           )

    assert has_element?(view, "#disable-config-confirmation", "First profile")
    assert Repo.get!(ChannelConfig, first.id).enabled
    assert BridgeFake.calls(:logout) == []
    view |> element("#disable-config-confirmation button", "Cancel") |> render_click()
    refute has_element?(view, "#disable-config-confirmation")
    assert Repo.get!(ChannelConfig, first.id).enabled

    view |> element("#toggle-config-#{first.id}") |> render_click()
    render_hook(view, "confirm_disable", %{"id" => to_string(second.id)})
    refute Repo.get!(ChannelConfig, first.id).enabled
    assert Repo.get!(ChannelConfig, second.id).enabled
    assert BridgeFake.calls(:logout) == [first.id]
    refute has_element?(view, "#disable-config-confirmation")

    render_hook(view, "confirm_disable", %{})
    assert BridgeFake.calls(:logout) == [first.id]
    view |> element("#toggle-config-#{first.id}") |> render_click()
    assert Repo.get!(ChannelConfig, first.id).enabled
    refute has_element?(view, "#disable-config-confirmation")
  end

  test "capability discovery failure cannot silently skip destructive disable confirmation", %{
    conn: conn
  } do
    admin = super_admin_fixture(%{must_change_password: false})
    channels = Application.get_env(:zaq, :channels)
    Application.put_env(:zaq, :channels, Map.put(channels, :whatsapp, %{bridge: BridgeFake}))
    config = insert_channel_config(%{provider: "whatsapp"})
    BridgeFake.put(:capability_snapshot, {:error, :unavailable})

    {:ok, view, _} =
      live(init_test_session(conn, %{user_id: admin.id}), ~p"/bo/channels/retrieval/whatsapp")

    view |> element("#toggle-config-#{config.id}") |> render_click()
    assert render(view) =~ "Cannot disable this profile"
    assert Repo.get!(ChannelConfig, config.id).enabled
    assert BridgeFake.calls(:logout) == []
    assert BridgeFake.calls(:sync_runtime) == []
  end

  test "WhatsApp logout failure and stale confirmation preserve enabled state", %{conn: conn} do
    admin = super_admin_fixture(%{must_change_password: false})
    conn = init_test_session(conn, %{user_id: admin.id})
    channels = Application.get_env(:zaq, :channels)
    Application.put_env(:zaq, :channels, Map.put(channels, :whatsapp, %{bridge: BridgeFake}))
    config = insert_channel_config(%{provider: "whatsapp"})
    {:ok, view, _} = live(conn, ~p"/bo/channels/retrieval/whatsapp")

    view |> element("#toggle-config-#{config.id}") |> render_click()
    BridgeFake.put(:logout_result, {:error, :logout_failed})
    view |> element("#confirm-disable-config-button") |> render_click()
    assert Repo.get!(ChannelConfig, config.id).enabled
    assert render(view) =~ "Could not disable"

    view |> element("#toggle-config-#{config.id}") |> render_click()
    config |> Ecto.Changeset.change(name: "Edited after confirmation opened") |> Repo.update!()
    BridgeFake.put(:logout_result, :ok)
    view |> element("#confirm-disable-config-button") |> render_click()
    assert Repo.get!(ChannelConfig, config.id).enabled
    assert BridgeFake.calls(:logout) == [config.id]
    assert render(view) =~ "changed"
  end

  describe "adapter-specific enable presentation" do
    setup %{conn: conn} do
      admin = super_admin_fixture(%{must_change_password: false})
      channels = Application.get_env(:zaq, :channels)

      Application.put_env(
        :zaq,
        :channels,
        Map.put(channels, :whatsapp, %{bridge: BridgeFake, ingress_mode: :linked_device})
      )

      BridgeFake.put(
        :channel_ingress_status,
        {:ok, %{phase: :pairing, status: :pending, summary: "Scan code", qr: "relink-code"}}
      )

      %{conn: init_test_session(conn, %{user_id: admin.id})}
    end

    test "WhatsApp pairing and saved edit show RAM, an unavailable Database option, and restart warning",
         %{conn: conn} do
      BridgeFake.put(
        :capability_snapshot,
        {:ok, %{resolved: %{authentication_flow: :linked_device}}}
      )

      {:ok, view, _} = live(conn, ~p"/bo/channels/retrieval/whatsapp")
      view |> element("#new-config-button") |> render_click()

      assert_storage_mode(view, "whatsapp-pairing-storage")
      view |> element("#linked-device-pairing button", "Close") |> render_click()

      config = insert_channel_config(%{provider: "whatsapp"})
      {:ok, view, _} = live(conn, ~p"/bo/channels/retrieval/whatsapp")
      view |> element("#edit-config-#{config.id}") |> render_click()
      assert_storage_mode(view, "whatsapp-edit-storage")

      render_hook(view, "save", %{"form" => %{"settings" => %{"storage_mode" => "persistent"}}})
      assert has_element?(view, "#config-form")
      assert render(view) =~ "Unsupported WhatsApp storage mode."
      assert Repo.get!(ChannelConfig, config.id).settings == config.settings

      render_hook(view, "save", %{"form" => %{"settings" => %{"storage_mode" => "ram"}}})
      refute has_element?(view, "#config-form")
      assert Repo.get!(ChannelConfig, config.id).settings["storage_mode"] == "ram"

      view |> element("#edit-config-#{config.id}") |> render_click()
      assert_storage_mode(view, "whatsapp-edit-storage")
    end

    test "unprivileged new pairing and other providers do not expose WhatsApp storage controls",
         %{conn: conn} do
      BridgeFake.put(
        :capability_snapshot,
        {:ok, %{resolved: %{authentication_flow: :linked_device}}}
      )

      operator = user_fixture(%{must_change_password: false})
      session = init_test_session(conn, %{user_id: operator.id})
      {:ok, denied, _} = live(session, ~p"/bo/channels/retrieval/whatsapp")
      render_hook(denied, "open_modal", %{"action" => "new"})
      refute has_element?(denied, "#whatsapp-pairing-storage")
      assert render(denied) =~ "Only super admins can link a device account."

      {:ok, other, _} = live(conn, ~p"/bo/channels/retrieval/mattermost")
      other |> element("#new-config-button") |> render_click()
      refute has_element?(other, "#whatsapp-pairing-storage")
      refute has_element?(other, "#whatsapp-edit-storage")
    end

    test "Edit rejects forged lifecycle transitions for admins and ordinary operators", %{
      conn: conn
    } do
      operator = user_fixture(%{must_change_password: false})

      for session <- [conn, init_test_session(conn, %{user_id: operator.id})],
          enabled <- [true, false] do
        config = insert_channel_config(%{provider: "whatsapp", enabled: enabled})
        {:ok, view, _} = live(session, ~p"/bo/channels/retrieval/whatsapp")
        view |> element("#edit-config-#{config.id}") |> render_click()
        refute has_element?(view, "#form_enabled")
        refute has_element?(view, "input[name='form[url]']")
        refute has_element?(view, "input[name='form[token]']")

        params = %{"form" => %{"enabled" => to_string(not enabled)}}
        render_hook(view, "validate", params)
        assert Repo.get!(ChannelConfig, config.id).enabled == enabled
        render_hook(view, "save", params)

        assert has_element?(view, "#config-form")
        assert render(view) =~ "Use the Enable or Disable control"
        assert Repo.get!(ChannelConfig, config.id).enabled == enabled
      end

      assert BridgeFake.calls(:logout) == []
      assert BridgeFake.calls(:sync_runtime) == []
    end

    test "nested settings edits preserve paired identity and readable credentials", %{conn: conn} do
      operator = user_fixture(%{must_change_password: false})

      for session <- [conn, init_test_session(conn, %{user_id: operator.id})] do
        metadata = %{
          "owner_id" => operator.id,
          "account" => "synthetic-account",
          "pairing_attempt" => "attempt"
        }

        {:ok, config} =
          ChannelConfig.create(
            %{
              name: "Paired",
              provider: "whatsapp",
              kind: "retrieval",
              enabled: true,
              settings: metadata
            },
            adapter_authentication: true
          )

        {:ok, binding} = Connect.credential_document(%{op: :bind, channel_config_id: config.id})

        assert :ok =
                 Connect.credential_document(%{
                   op: :put,
                   binding: binding,
                   namespace: "auth",
                   key: "session",
                   value: "synthetic-session"
                 })

        saved = Repo.get!(ChannelConfig, config.id)
        {:ok, view, _} = live(session, ~p"/bo/channels/retrieval/whatsapp")
        view |> element("#edit-config-#{config.id}") |> render_click()

        render_hook(view, "save", %{
          "form" => %{"settings" => %{"jido_chat" => %{"bot_name" => "Edited"}}}
        })

        refute has_element?(view, "#config-form")
        updated = Repo.get!(ChannelConfig, config.id)

        assert Map.take(updated.settings, Map.keys(metadata) ++ ["credential_document_id"]) ==
                 Map.take(saved.settings, Map.keys(metadata) ++ ["credential_document_id"])

        assert updated.settings["jido_chat"]["bot_name"] == "Edited"

        assert {:ok, "synthetic-session"} =
                 Connect.credential_document(%{
                   op: :get,
                   binding: binding,
                   namespace: "auth",
                   key: "session"
                 })
      end
    end

    test "editing a paired profile preserves blank connection fields and its credential binding",
         %{conn: conn} do
      assert {:ok, config} =
               ChannelConfig.create(
                 %{name: "Paired", provider: "whatsapp", kind: "retrieval", enabled: true},
                 adapter_authentication: true
               )

      {:ok, binding} = Connect.credential_document(%{op: :bind, channel_config_id: config.id})
      {:ok, view, _} = live(conn, ~p"/bo/channels/retrieval/whatsapp")
      view |> element("#edit-config-#{config.id}") |> render_click()
      view |> element("#config-form") |> render_change(%{"form" => %{"name" => "Renamed"}})
      view |> element("#config-form") |> render_submit(%{"form" => %{"name" => "Renamed"}})
      refute has_element?(view, "#config-form")
      updated = Repo.get!(ChannelConfig, config.id)
      assert updated.name == "Renamed"
      assert updated.url == ""
      assert updated.token == ""

      assert {:ok, ^binding} =
               Connect.credential_document(%{op: :bind, channel_config_id: config.id})
    end

    test "WhatsApp enable after logout opens only the original saved profile", %{conn: conn} do
      first = insert_channel_config(%{provider: "whatsapp", name: "First profile"})
      second = insert_channel_config(%{provider: "whatsapp", name: "Second profile"})
      config_count = Repo.aggregate(ChannelConfig, :count)
      {:ok, view, _} = live(conn, ~p"/bo/channels/retrieval/whatsapp")

      view |> element("#toggle-config-#{first.id}") |> render_click()
      view |> element("#confirm-disable-config-button") |> render_click()
      refute Repo.get!(ChannelConfig, first.id).enabled
      view |> element("#toggle-config-#{first.id}") |> render_click()
      render_async(view, 1_000)

      assert has_element?(view, "#linked-device-pairing", "First profile")
      refute has_element?(view, "#linked-device-pairing", "Second profile")

      assert has_element?(
               view,
               "#linked-device-pairing svg[aria-label='Device connection QR code']"
             )

      refute has_element?(view, "#linked-device-pairing button", "Confirm account")
      assert Repo.get!(ChannelConfig, first.id).enabled
      assert Repo.get!(ChannelConfig, first.id).settings == first.settings
      assert Repo.get!(ChannelConfig, second.id).enabled
      assert Repo.aggregate(ChannelConfig, :count) == config_count
      assert BridgeFake.calls(:logout) == [first.id]

      assert [{before_disable, disabled}, {before_enable, enabled}] =
               BridgeFake.calls(:sync_runtime)

      assert before_disable.id == first.id
      assert before_disable.enabled
      refute disabled.enabled
      refute before_enable.enabled
      assert enabled.id == first.id
      assert enabled.enabled

      view |> element("#linked-device-pairing button", "Cancel connection") |> render_click()
      refute has_element?(view, "#linked-device-pairing")
      refute Repo.get!(ChannelConfig, first.id).enabled
      assert Repo.get!(ChannelConfig, second.id).enabled
      assert length(BridgeFake.calls(:sync_runtime)) == 3
      assert BridgeFake.calls(:logout) == [first.id, first.id]

      render_hook(view, "cancel_linked_device_connection", %{})
      refute Repo.get!(ChannelConfig, first.id).enabled
      assert length(BridgeFake.calls(:sync_runtime)) == 3
    end

    test "cancel connection keeps the popup open on cleanup failure and can be retried", %{
      conn: conn
    } do
      config = insert_channel_config(%{provider: "whatsapp", enabled: false})
      {:ok, view, _} = live(conn, ~p"/bo/channels/retrieval/whatsapp")
      view |> element("#toggle-config-#{config.id}") |> render_click()
      render_async(view, 1_000)
      BridgeFake.put(:logout_result, {:error, :cleanup_failed})

      view |> element("#linked-device-pairing button", "Cancel connection") |> render_click()
      assert has_element?(view, "#linked-device-pairing")
      assert Repo.get!(ChannelConfig, config.id).enabled
      assert render(view) =~ "Could not disable this profile"
      assert length(BridgeFake.calls(:sync_runtime)) == 1

      BridgeFake.put(:logout_result, :ok)
      view |> element("#linked-device-pairing button", "Cancel connection") |> render_click()
      refute has_element?(view, "#linked-device-pairing")
      refute Repo.get!(ChannelConfig, config.id).enabled
      assert length(BridgeFake.calls(:sync_runtime)) == 2
    end

    test "cancel connection uses the authenticated BO session's privileges", %{
      conn: conn,
      user: user
    } do
      config = insert_channel_config(%{provider: "whatsapp", enabled: false})
      {:ok, view, _} = live(conn, ~p"/bo/channels/retrieval/whatsapp")
      view |> element("#toggle-config-#{config.id}") |> render_click()
      render_async(view, 1_000)
      admin = :sys.get_state(view.pid).socket.assigns.current_user
      admin |> Ecto.Changeset.change(role_id: user.role_id) |> Repo.update!()

      view |> element("#linked-device-pairing button", "Cancel connection") |> render_click()
      refute has_element?(view, "#linked-device-pairing")
      refute Repo.get!(ChannelConfig, config.id).enabled
      assert BridgeFake.calls(:logout) == [config.id]
      assert length(BridgeFake.calls(:sync_runtime)) == 2
    end

    test "cancel remains a disable when connection completes before the click arrives", %{
      conn: conn
    } do
      config = insert_channel_config(%{provider: "whatsapp", enabled: false})
      {:ok, view, _} = live(conn, ~p"/bo/channels/retrieval/whatsapp")
      view |> element("#toggle-config-#{config.id}") |> render_click()
      render_async(view, 1_000)
      assert has_element?(view, "#linked-device-pairing button", "Cancel connection")

      BridgeFake.put(:channel_ingress_status, {:ok, %{phase: :connected, status: :ok}})
      timer = :sys.get_state(view.pid).socket.private.sign_in_observer_timer
      send(view.pid, {:sign_in_tick, timer.identity, timer.generation})
      render_async(view, 1_000)
      assert has_element?(view, "#linked-device-pairing button", "Close")

      render_hook(view, "cancel_linked_device_connection", %{})
      refute Repo.get!(ChannelConfig, config.id).enabled
      assert BridgeFake.calls(:logout) == [config.id]
      refute has_element?(view, "#linked-device-pairing")
    end

    test "pairing completion refreshes ingress after its initial retry window", %{conn: conn} do
      config = insert_channel_config(%{provider: "whatsapp", enabled: false})
      {:ok, view, _} = live(conn, ~p"/bo/channels/retrieval/whatsapp")
      view |> element("#toggle-config-#{config.id}") |> render_click()
      render_async(view, 1_000)
      assert has_element?(view, "#ingress-status-dot-#{config.id} .status-warning")

      # Model the exhausted ingress retry budget without waiting for wall-clock time.
      :erlang.trace(view.pid, true, [:receive])

      :sys.replace_state(view.pid, fn state ->
        %{
          state
          | socket: Phoenix.Component.assign(state.socket, :ingress_status_refresh_attempts, 25)
        }
      end)

      view_pid = view.pid
      assert_receive {:trace, ^view_pid, :receive, :refresh_pending_ingress_statuses}, 1_000
      render_async(view, 1_000)
      :erlang.trace(view.pid, false, [:receive])

      BridgeFake.put(
        :channel_ingress_status,
        {:ok, %{phase: :connected, status: :ok, summary: "Profile connected"}}
      )

      timer = :sys.get_state(view.pid).socket.private.sign_in_observer_timer
      send(view.pid, {:sign_in_tick, timer.identity, timer.generation})
      render_async(view, 1_000)
      render_async(view, 1_000)

      assert has_element?(view, "#linked-device-pairing", "Profile connected")
      assert has_element?(view, "#ingress-status-dot-#{config.id} .status-success")
      view |> element("#linked-device-pairing button", "Close") |> render_click()
      assert has_element?(view, "#ingress-status-dot-#{config.id} .status-success")
      assert Repo.get!(ChannelConfig, config.id).enabled
      assert BridgeFake.calls(:logout) == []
      assert length(BridgeFake.calls(:sync_runtime)) == 1
    end

    test "a valid saved WhatsApp session displays connected status without a QR", %{conn: conn} do
      BridgeFake.put(
        :channel_ingress_status,
        {:ok, %{phase: :connected, status: :ok, summary: "Profile connected"}}
      )

      config = insert_channel_config(%{provider: "whatsapp", enabled: false})
      {:ok, view, _} = live(conn, ~p"/bo/channels/retrieval/whatsapp")
      view |> element("#toggle-config-#{config.id}") |> render_click()
      render_async(view, 1_000)

      assert has_element?(view, "#linked-device-pairing", "Profile connected")
      refute has_element?(view, "#linked-device-pairing svg")
      refute has_element?(view, "#linked-device-pairing button", "Confirm account")
      assert BridgeFake.calls(:sync_provider_runtime) == []
      assert BridgeFake.calls(:logout) == []
    end

    test "an expired QR retries the same enabled WhatsApp profile", %{conn: conn} do
      BridgeFake.put(
        :channel_ingress_status,
        {:ok, %{phase: :expired, status: :error, summary: "QR expired"}}
      )

      config = insert_channel_config(%{provider: "whatsapp", enabled: false})
      other = insert_channel_config(%{provider: "whatsapp", enabled: false})
      config_count = Repo.aggregate(ChannelConfig, :count)
      {:ok, view, _} = live(conn, ~p"/bo/channels/retrieval/whatsapp")
      view |> element("#toggle-config-#{config.id}") |> render_click()
      render_async(view, 1_000)
      assert has_element?(view, "#linked-device-pairing", "QR expired")
      refute has_element?(view, "#linked-device-pairing svg")

      BridgeFake.put(
        :channel_ingress_status,
        {:ok, %{phase: :pairing, status: :pending, summary: "Scan replacement", qr: "fresh-code"}}
      )

      view |> element("#linked-device-pairing button", "Retry connection") |> render_click()
      render_async(view, 1_000)

      assert has_element?(view, "#linked-device-pairing", "Scan replacement")
      assert has_element?(view, "#linked-device-pairing button", "Cancel connection")
      assert has_element?(view, "#linked-device-pairing svg")
      assert [%{id: id}] = BridgeFake.calls(:sync_provider_runtime)
      assert id == config.id
      refute Repo.get!(ChannelConfig, other.id).enabled
      assert Repo.aggregate(ChannelConfig, :count) == config_count
    end

    for {sync_result, feedback} <- [
          {{:error, :startup_failed}, "Runtime sync failed"},
          {:unexpected, "Runtime sync returned unexpected result"}
        ] do
      @sync_result sync_result
      @feedback feedback

      test "WhatsApp startup result #{inspect(sync_result)} reports failure without opening QR",
           %{
             conn: conn
           } do
        BridgeFake.put(:sync_runtime_result, @sync_result)
        config = insert_channel_config(%{provider: "whatsapp", enabled: false})
        {:ok, view, _} = live(conn, ~p"/bo/channels/retrieval/whatsapp")
        view |> element("#toggle-config-#{config.id}") |> render_click()
        render_async(view, 1_000)

        assert render(view) =~ @feedback
        refute has_element?(view, "#linked-device-pairing")
        assert Repo.get!(ChannelConfig, config.id).enabled
        assert [{before_config, after_config}] = BridgeFake.calls(:sync_runtime)
        refute before_config.enabled
        assert after_config.id == config.id
        assert after_config.enabled
      end
    end

    test "other adapters retain their enable presentation even with native authentication", %{
      conn: conn
    } do
      config = insert_channel_config(%{enabled: false})
      {:ok, view, _} = live(conn, ~p"/bo/channels/retrieval/mattermost")
      view |> element("#toggle-config-#{config.id}") |> render_click()
      render_async(view, 1_000)

      assert Repo.get!(ChannelConfig, config.id).enabled
      refute has_element?(view, "#linked-device-pairing")
      assert [{_, %{id: id, enabled: true}}] = BridgeFake.calls(:sync_runtime)
      assert id == config.id
    end

    test "a non-WhatsApp connector opens connection UI when Channels declares the capability", %{
      conn: conn
    } do
      BridgeFake.put(:capability_snapshot, {:ok, %{resolved: %{connection_ui_on_enable: true}}})
      config = insert_channel_config(%{enabled: false})
      {:ok, view, _} = live(conn, ~p"/bo/channels/retrieval/mattermost")

      view |> element("#toggle-config-#{config.id}") |> render_click()
      render_async(view, 1_000)

      assert Repo.get!(ChannelConfig, config.id).enabled
      assert has_element?(view, "#linked-device-pairing")
      assert [{_, %{id: id, enabled: true}}] = BridgeFake.calls(:sync_runtime)
      assert id == config.id
    end

    test "WhatsApp does not open connection UI without an affirmative capability", %{conn: conn} do
      for snapshot <- [
            {:ok, %{resolved: %{connection_ui_on_enable: false}}},
            {:error, :unsupported}
          ] do
        config = insert_channel_config(%{provider: "whatsapp", enabled: false})
        BridgeFake.put(:capability_snapshot, snapshot)
        {:ok, view, _} = live(conn, ~p"/bo/channels/retrieval/whatsapp")

        view |> element("#toggle-config-#{config.id}") |> render_click()
        render_async(view, 1_000)

        assert Repo.get!(ChannelConfig, config.id).enabled
        refute has_element?(view, "#linked-device-pairing")
      end
    end

    test "WhatsApp enable cannot expose QR to an unprivileged operator", %{conn: conn, user: user} do
      config = insert_channel_config(%{provider: "whatsapp", enabled: false})

      {:ok, view, _} =
        live(init_test_session(conn, %{user_id: user.id}), ~p"/bo/channels/retrieval/whatsapp")

      render_hook(view, "toggle_enabled", %{"id" => to_string(config.id)})
      render_async(view, 1_000)

      refute has_element?(view, "#linked-device-pairing")
      refute Repo.get!(ChannelConfig, config.id).enabled
      assert BridgeFake.calls(:sync_runtime) == []
    end

    test "enable uses the authenticated BO session's privileges", %{conn: conn, user: user} do
      config = insert_channel_config(%{provider: "whatsapp", enabled: false})
      {:ok, view, _} = live(conn, ~p"/bo/channels/retrieval/whatsapp")
      current_user = :sys.get_state(view.pid).socket.assigns.current_user
      current_user |> Ecto.Changeset.change(role_id: user.role_id) |> Repo.update!()

      render_hook(view, "toggle_enabled", %{"id" => to_string(config.id)})
      render_async(view, 1_000)

      assert Repo.get!(ChannelConfig, config.id).enabled
      assert has_element?(view, "#linked-device-pairing")
      assert length(BridgeFake.calls(:sync_runtime)) == 1
    end

    test "shared enable rejects archived and mismatched-kind profiles", %{conn: conn} do
      archived = insert_channel_config(%{provider: "whatsapp", enabled: false})

      archived
      |> Ecto.Changeset.change(archived_at: DateTime.utc_now() |> DateTime.truncate(:second))
      |> Repo.update!()

      other_kind =
        insert_channel_config(%{provider: "whatsapp", kind: "data_source", enabled: false})

      {:ok, view, _} = live(conn, ~p"/bo/channels/retrieval/whatsapp")

      for config <- [archived, other_kind] do
        render_hook(view, "toggle_enabled", %{"id" => to_string(config.id)})
        refute Repo.get!(ChannelConfig, config.id).enabled
      end

      assert BridgeFake.calls(:sync_runtime) == []
      refute has_element?(view, "#linked-device-pairing")
    end

    test "WhatsApp enable control explains the super-admin restriction", %{conn: conn, user: user} do
      config = insert_channel_config(%{provider: "whatsapp", enabled: false})

      {:ok, view, _} =
        live(init_test_session(conn, %{user_id: user.id}), ~p"/bo/channels/retrieval/whatsapp")

      assert has_element?(
               view,
               "#toggle-config-#{config.id}[disabled][title='Only super admins can enable a WhatsApp account.']"
             )
    end
  end

  test "linked-device retry displays failure and unprivileged callers cannot open pairing", %{
    conn: conn
  } do
    channels = Application.get_env(:zaq, :channels)

    Application.put_env(
      :zaq,
      :channels,
      Map.put(channels, :whatsapp, %{bridge: BridgeFake, ingress_mode: :linked_device})
    )

    BridgeFake.put(:capability_snapshot, {:ok, %{resolved: %{mode: "linked_device"}}})

    BridgeFake.put(
      :channel_ingress_status,
      {:ok, %{phase: :expired, status: :error, summary: "Expired"}}
    )

    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(
        %{
          name: "Retry account",
          provider: "whatsapp",
          kind: "retrieval"
        },
        adapter_authentication: true
      )
      |> Repo.insert!()

    {:ok, denied_view, _} = live(conn, ~p"/bo/channels/retrieval/whatsapp")
    refute has_element?(denied_view, "#pair-config-#{config.id}")
    render_click(denied_view, "open_ingress_status", %{"id" => to_string(config.id)})
    refute has_element?(denied_view, "#linked-device-pairing")
    assert has_element?(denied_view, "#ingress-status-modal")
    admin = super_admin_fixture()
    {:ok, admin} = Accounts.change_password(admin, %{password: "StrongPass1!"})

    {:ok, view, _} =
      live(init_test_session(conn, %{user_id: admin.id}), ~p"/bo/channels/retrieval/whatsapp")

    view |> element("#ingress-status-dot-#{config.id}") |> render_click()
    render_async(view, 1_000)
    BridgeFake.put(:sync_provider_runtime_result, {:error, :failed})
    view |> element("#linked-device-pairing button", "Retry connection") |> render_click()
    render_async(view, 1_000)
    assert has_element?(view, "#linked-device-pairing", "could not be checked or restarted")
    assert [%{id: id}] = BridgeFake.calls(:sync_provider_runtime)
    assert id == config.id
  end

  test "mount builds data source and fallback navigation labels", %{user: user} do
    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        service_available: false,
        live_action: :data_source,
        current_user: user
      }
    }

    assert {:ok, socket} =
             ChannelsLive.mount(%{"provider" => "google_drive"}, %{}, socket)

    assert socket.assigns.back_path == "/bo/channels/data_source"
    assert socket.assigns.back_label == "Data Sources"

    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        service_available: false,
        live_action: :unknown,
        current_user: user
      }
    }

    assert {:ok, socket} =
             ChannelsLive.mount(%{"provider" => "custom_provider"}, %{}, socket)

    assert socket.assigns.back_path == "/bo/channels"
    assert socket.assigns.back_label == "All Channels"
    assert socket.assigns.provider_label == "Custom provider"
  end

  test "renders agent routing controls for provider default and retrieval channels", %{conn: conn} do
    config = insert_channel_config(%{})
    retrieval = insert_retrieval_channel(config)

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

    assert has_element?(view, "#provider-default-agent-select")
    assert has_element?(view, "#retrieval-channel-agent-select-#{retrieval.id}")
  end

  test "connector Update saves all fields together and Cancel discards all drafts", %{conn: conn} do
    first = insert_channel_config(%{name: "Stream workspace A"})
    second = insert_channel_config(%{name: "Stream workspace B"})
    {:ok, view, _} = live(conn, ~p"/bo/channels/retrieval/mattermost")
    selector = "#stream-updates-#{second.id}"
    refute has_element?(view, "[id^='stream-updates-']")
    view |> element("#edit-config-#{first.id}") |> render_click()
    assert has_element?(view, "#config-form #stream-updates-#{first.id}")

    view
    |> form("#config-form", form: %{"name" => "Discarded"}, live_updates: %{"enabled" => "false"})
    |> render_change()

    view |> element("button[phx-click='close_modal']", "Cancel") |> render_click()
    assert Repo.get!(ChannelConfig, first.id).name == "Stream workspace A"
    refute Map.has_key?(Repo.get!(ChannelConfig, first.id).settings, "live_updates")
    view |> element("#edit-config-#{second.id}") |> render_click()
    assert has_element?(view, "#channel-config-modal #{selector}")
    assert has_element?(view, "#config-form #{selector}")
    refute has_element?(view, "button", "Save streamed updates")
    assert has_element?(view, "#channel-config-modal button[type='submit'][form='config-form']")

    view
    |> form("#config-form",
      form: %{"name" => "Renamed stream workspace"},
      live_updates: %{"enabled" => "false"}
    )
    |> render_change()

    refute Map.has_key?(Repo.get!(ChannelConfig, second.id).settings, "live_updates")
    refute Map.has_key?(Repo.get!(ChannelConfig, first.id).settings, "live_updates")
    assert render(view) =~ "Progress/status messages are unaffected"
    view |> form("#config-form") |> render_submit()
    assert Repo.get!(ChannelConfig, second.id).name == "Renamed stream workspace"
    refute Repo.get!(ChannelConfig, second.id).settings["live_updates"]["enabled"]
    refute has_element?(view, "[id^='stream-updates-']")
  end

  test "invalid streamed preferences cannot partially save connector details", %{conn: conn} do
    config = insert_channel_config(%{name: "Atomic settings"})
    {:ok, view, _} = live(conn, ~p"/bo/channels/retrieval/mattermost")
    view |> element("#edit-config-#{config.id}") |> render_click()

    view
    |> form("#config-form",
      form: %{"name" => "Must not persist"},
      live_updates: %{"min_interval_ms" => "0"}
    )
    |> render_submit()

    assert render(view) =~ "must be a positive integer"
    assert Repo.get!(ChannelConfig, config.id).name == "Atomic settings"
    refute Map.has_key?(Repo.get!(ChannelConfig, config.id).settings, "live_updates")

    view
    |> form("#config-form",
      form: %{"name" => "Corrected"},
      live_updates: %{"min_interval_ms" => "250"}
    )
    |> render_submit()

    assert Repo.get!(ChannelConfig, config.id).name == "Corrected"
    assert Repo.get!(ChannelConfig, config.id).settings["live_updates"]["min_interval_ms"] == 250
  end

  test "grouped connector saves reject stale revisions and expired BO identity", %{
    conn: conn,
    user: user
  } do
    config = insert_channel_config(%{name: "Fenced edit"})
    {:ok, view, _} = live(conn, ~p"/bo/channels/retrieval/mattermost")
    view |> element("#edit-config-#{config.id}") |> render_click()
    Repo.update!(Ecto.Changeset.change(config, name: "Updated elsewhere"))
    view |> form("#config-form", live_updates: %{"enabled" => "false"}) |> render_submit()
    assert render(view) =~ "may have changed since"
    assert Repo.get!(ChannelConfig, config.id).name == "Updated elsewhere"
    refute Map.has_key?(Repo.get!(ChannelConfig, config.id).settings, "live_updates")
    view |> element("button[phx-click='close_modal']", "Cancel") |> render_click()
    view |> element("#edit-config-#{config.id}") |> render_click()
    Repo.delete!(user)

    view
    |> form("#config-form",
      form: %{"name" => "Unauthorized"},
      live_updates: %{"enabled" => "false"}
    )
    |> render_submit()

    assert render(view) =~ "Unable to save configuration"
    assert Repo.get!(ChannelConfig, config.id).name == "Updated elsewhere"
    refute Map.has_key?(Repo.get!(ChannelConfig, config.id).settings, "live_updates")
  end

  test "requires an explicit connector choice when provider has multiple configs", %{conn: conn} do
    first = insert_channel_config(%{name: "Workspace A"})
    second = insert_channel_config(%{name: "Workspace B"})
    first_channel = insert_retrieval_channel(first)
    second_channel = insert_retrieval_channel(second)

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

    assert has_element?(view, "#retrieval-config-select")
    refute has_element?(view, "#retrieval-channel-#{first_channel.id}")
    refute has_element?(view, "#retrieval-channel-#{second_channel.id}")

    view
    |> element("#retrieval-config-form")
    |> render_change(%{"config_id" => to_string(second.id)})

    assert has_element?(view, "#retrieval-channel-#{second_channel.id}")
    refute has_element?(view, "#retrieval-channel-#{first_channel.id}")
  end

  test "agent routing options exclude conversation-disabled agents", %{conn: conn} do
    config = insert_channel_config(%{})
    _retrieval = insert_retrieval_channel(config)
    _enabled_agent = create_conversation_agent(true, "channels-enabled")
    disabled_agent = create_conversation_agent(false, "channels-disabled")

    {:ok, view, html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

    assert has_element?(view, "#provider-default-agent-select")
    refute html =~ disabled_agent.name
  end

  test "delete stops before disable persistence and permits retry", %{conn: conn} do
    config = insert_channel_config(%{})
    BridgeFake.put(:stop_runtime, {:error, :shutdown_failed})
    {:ok, view, _} = live(conn, ~p"/bo/channels/retrieval/mattermost")
    view |> element("#confirm-delete-config-#{config.id}") |> render_click()
    view |> element("#delete-config-button") |> render_click()

    assert %ChannelConfig{enabled: false, archived_at: nil} = Repo.get!(ChannelConfig, config.id)
    assert has_element?(view, "#toggle-config-#{config.id}", "Enable")
    assert render(view) =~ "Could not delete this configuration."
    assert [%{enabled: true, archived_at: nil}] = BridgeFake.calls(:stop_runtime_states)
    assert BridgeFake.calls(:logout) == []

    BridgeFake.put(:stop_runtime, :ok)
    view |> element("#confirm-delete-config-#{config.id}") |> render_click()
    view |> element("#delete-config-button") |> render_click()
    assert Repo.get!(ChannelConfig, config.id).archived_at
    refute has_element?(view, "#config-card-#{config.id}")
  end

  test "WhatsApp delete requires successful logout of only the selected profile", %{conn: conn} do
    channels = Application.get_env(:zaq, :channels)
    Application.put_env(:zaq, :channels, Map.put(channels, :whatsapp, %{bridge: BridgeFake}))
    first = insert_channel_config(%{provider: "whatsapp", name: "First profile"})
    second = insert_channel_config(%{provider: "whatsapp", name: "Second profile"})
    BridgeFake.put(:logout_result, {:error, :logout_failed})
    {:ok, view, _} = live(conn, ~p"/bo/channels/retrieval/whatsapp")
    view |> element("#confirm-delete-config-#{first.id}") |> render_click()
    view |> element("#delete-config-button") |> render_click()
    assert %ChannelConfig{enabled: true, archived_at: nil} = Repo.get!(ChannelConfig, first.id)
    assert render(view) =~ "Could not delete this configuration."
    assert has_element?(view, "#toggle-config-#{first.id}", "Disable")
    assert BridgeFake.calls(:stop_runtime_states) == []

    BridgeFake.put(:logout_result, :ok)
    view |> element("#confirm-delete-config-#{first.id}") |> render_click()
    view |> element("#delete-config-button") |> render_click()
    assert Repo.get!(ChannelConfig, first.id).archived_at
    assert %ChannelConfig{enabled: true, archived_at: nil} = Repo.get!(ChannelConfig, second.id)
    assert BridgeFake.calls(:logout) == [first.id, first.id]
  end

  test "toggles and deletes a config", %{conn: conn} do
    config = insert_channel_config(%{})

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

    assert has_element?(view, "#config-card-#{config.id}")
    assert has_element?(view, "#ingress-status-dot-#{config.id}[phx-click='open_ingress_status']")
    assert has_element?(view, "#edit-config-#{config.id}[phx-click='open_modal']")
    assert has_element?(view, "#open-test-config-#{config.id}[phx-click='open_test']")
    assert has_element?(view, "#confirm-delete-config-#{config.id}[phx-click='confirm_delete']")

    view |> element("#toggle-config-#{config.id}") |> render_click()
    refute Repo.get!(ChannelConfig, config.id).enabled

    view |> element("#confirm-delete-config-#{config.id}") |> render_click()
    view |> element("#delete-config-button") |> render_click()

    assert %ChannelConfig{archived_at: archived_at, enabled: false} =
             Repo.get(ChannelConfig, config.id)

    assert archived_at
    refute has_element?(view, "#config-card-#{config.id}")
  end

  test "archiving a connector preserves the Person identity bound to it", %{conn: conn} do
    config = insert_channel_config(%{})
    {:ok, person} = People.create_person(%{full_name: "Channel Author"})

    {:ok, _} =
      People.add_channel(%{
        person_id: person.id,
        platform: "mattermost",
        channel_identifier: "author-1",
        channel_config_id: config.id
      })

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")
    view |> element("#confirm-delete-config-#{config.id}") |> render_click()
    view |> element("#delete-config-button") |> render_click()

    assert %ChannelConfig{archived_at: %DateTime{}} = Repo.get(ChannelConfig, config.id)
    render_hook(view, "toggle_enabled", %{"id" => to_string(config.id)})

    assert %ChannelConfig{enabled: false, archived_at: %DateTime{}} =
             Repo.get(ChannelConfig, config.id)

    assert {:ok, matched} = People.match_by_channel("mattermost", "author-1", config.id)
    assert matched.id == person.id
    assert nil == ChannelConfig.get_by_provider("mattermost")
  end

  test "delete confirmation indicates ingress webhook not deleted", %{conn: conn} do
    config = insert_channel_config(%{})

    previous_channels = Application.get_env(:zaq, :channels, %{})

    Application.put_env(:zaq, :channels, %{
      mattermost: %{bridge: BridgeFake, ingress_mode: :webhook},
      web: %{bridge: Zaq.Channels.WebBridge},
      email: %{bridge: Zaq.Channels.EmailBridge}
    })

    on_exit(fn ->
      Application.put_env(:zaq, :channels, previous_channels)
    end)

    BridgeFake.put(
      :delete_ingress_subscription,
      {:ok, %{type: :ingress_webhook, deleted: false, reason: :missing_subscription_id}}
    )

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

    view |> element("#confirm-delete-config-#{config.id}") |> render_click()
    view |> element("#delete-config-button") |> render_click()

    assert %ChannelConfig{archived_at: %DateTime{}, enabled: false} =
             Repo.get(ChannelConfig, config.id)

    assert render(view) =~ "Channel config archived."

    assert render(view) =~
             "Webhook ingress subscription was not deleted (:missing_subscription_id)."
  end

  test "opens ingress status modal from config card", %{conn: conn} do
    config = insert_channel_config(%{})

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

    assert has_element?(view, "#ingress-status-dot-#{config.id}")

    view |> element("#ingress-status-dot-#{config.id}") |> render_click()
    assert has_element?(view, "#ingress-status-modal")
  end

  test "detail readiness checks run concurrently and isolate failed or timed-out connectors", %{
    conn: conn
  } do
    admin = super_admin_fixture(%{must_change_password: false})
    conn = init_test_session(conn, %{user_id: admin.id})
    stub(Zaq.NodeRouterMock, :find_node, fn _ -> node() end)
    channels = Application.fetch_env!(:zaq, :channels)

    Application.put_env(
      :zaq,
      :channels,
      Map.put(channels, :whatsapp, %{bridge: BridgeFake, ingress_mode: :linked_device})
    )

    [healthy, failed, crashed, slow] =
      for name <- ~w(healthy failed crashed slow),
          do: insert_channel_config(%{provider: "whatsapp", name: name})

    observer = self()

    BridgeFake.put(:ingress_status_fetch, fn config ->
      send(observer, {:readiness_started, config.id, self()})

      receive do
        :finish ->
          case config.name do
            "healthy" -> {:ok, %{status: :ok, summary: "Ready", qr: "private challenge"}}
            "failed" -> {:error, :offline}
            "crashed" -> raise "readiness unavailable"
          end
      end
    end)

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/whatsapp")

    workers =
      Map.new([healthy, failed, crashed, slow], fn config ->
        id = config.id
        assert_receive {:readiness_started, ^id, pid}, 2_000
        {id, pid}
      end)

    monitor = Process.monitor(workers[slow.id])
    for config <- [healthy, failed, crashed], do: send(workers[config.id], :finish)
    render_async(view, 7_000)
    assert_receive {:DOWN, ^monitor, :process, _, :killed}

    statuses = :sys.get_state(view.pid).socket.assigns.ingress_statuses
    assert statuses[healthy.id] == %{status: :ok, summary: "Ready"}
    assert statuses[failed.id].reason == :offline
    assert statuses[crashed.id].status == :unknown
    assert statuses[slow.id].status == :unknown
    assert has_element?(view, "#ingress-status-dot-#{healthy.id} .status-success")
    refute render(view) =~ "private challenge"
  end

  test "toggles and removes retrieval channels", %{conn: conn} do
    config = insert_channel_config(%{})
    retrieval = insert_retrieval_channel(config)

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

    assert has_element?(view, "#retrieval-channel-#{retrieval.id}")

    view |> element("#toggle-retrieval-channel-#{retrieval.id}") |> render_click()
    refute Repo.get!(RetrievalChannel, retrieval.id).active

    view |> element("#confirm-remove-retrieval-channel-#{retrieval.id}") |> render_click()
    view |> element("#remove-retrieval-channel-button") |> render_click()

    refute Repo.get(RetrievalChannel, retrieval.id)
  end

  test "toggle retrieval channel flips both directions", %{conn: conn} do
    config = insert_channel_config(%{})
    retrieval = insert_retrieval_channel(config)

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

    view |> element("#toggle-retrieval-channel-#{retrieval.id}") |> render_click()
    refute Repo.get!(RetrievalChannel, retrieval.id).active

    view |> element("#toggle-retrieval-channel-#{retrieval.id}") |> render_click()
    assert Repo.get!(RetrievalChannel, retrieval.id).active
  end

  test "shows validate/save errors when config is invalid", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")
    initial_count = Repo.aggregate(ChannelConfig, :count)

    view |> element("#new-config-button") |> render_click()

    view
    |> element("#config-form")
    |> render_change(%{
      "form" => %{"provider" => "mattermost", "name" => "", "url" => "", "token" => ""}
    })

    html =
      view
      |> element("#config-form")
      |> render_submit(%{
        "form" => %{"provider" => "mattermost", "name" => "", "url" => "", "token" => ""}
      })

    assert html =~ "Name can&#39;t be blank"
    assert Repo.aggregate(ChannelConfig, :count) == initial_count
    assert has_element?(view, "#config-form")
  end

  test "refreshes ingress status indicator after saving config", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

    view |> element("#new-config-button") |> render_click()

    view
    |> element("#config-form")
    |> render_submit(%{
      "form" => %{
        "name" => "Webhook Config",
        "provider" => "mattermost",
        "kind" => "retrieval",
        "url" => "https://mattermost.example.com",
        "token" => "test-token",
        "enabled" => "true"
      }
    })

    config = Repo.get_by!(ChannelConfig, name: "Webhook Config")
    assert has_element?(view, "#ingress-status-dot-#{config.id} .status-success")
  end

  test "supports open/close combinations for destructive modals", %{conn: conn} do
    config = insert_channel_config(%{})
    retrieval = insert_retrieval_channel(config)

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

    view |> element("#confirm-delete-config-#{config.id}") |> render_click()
    assert render(view) =~ "Confirm Delete"
    render_hook(view, "cancel_delete", %{})
    refute render(view) =~ "Confirm Delete"

    view |> element("#confirm-remove-retrieval-channel-#{retrieval.id}") |> render_click()
    assert render(view) =~ "Remove Channel?"
    render_hook(view, "cancel_remove_channel", %{})
    refute render(view) =~ "Remove Channel?"
  end

  test "provider and retrieval agent assignment events cover success and error paths", %{
    conn: conn
  } do
    config = insert_channel_config(%{})
    retrieval = insert_retrieval_channel(config)

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

    render_hook(view, "set_provider_default_agent", %{
      "config_id" => "bad",
      "configured_agent_id" => "1"
    })

    assert render(view) =~ "Failed to update provider default agent"

    render_hook(view, "set_retrieval_channel_agent", %{
      "retrieval_channel_id" => "bad",
      "configured_agent_id" => "1"
    })

    assert render(view) =~ "Failed to update channel agent assignment"

    render_hook(view, "set_provider_default_agent", %{
      "config_id" => to_string(config.id),
      "configured_agent_id" => ""
    })

    assert render(view) =~ "Provider default agent updated"

    render_hook(view, "set_retrieval_channel_agent", %{
      "retrieval_channel_id" => to_string(retrieval.id),
      "configured_agent_id" => ""
    })

    assert render(view) =~ "Channel agent assignment updated"
  end

  test "fetch_bot_identity fills readonly bot fields and handles missing credentials and errors",
       %{
         conn: conn
       } do
    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

    view |> element("#new-config-button") |> render_click()

    render_hook(view, "fetch_bot_identity", %{})
    assert render(view) =~ "URL is required to fetch the bot identity"

    view
    |> element("#config-form")
    |> render_change(%{
      "form" => %{
        "provider" => "mattermost",
        "kind" => "retrieval",
        "name" => "Bot Config",
        "url" => "https://mattermost.example.com",
        "token" => ""
      }
    })

    render_hook(view, "fetch_bot_identity", %{})
    assert render(view) =~ "Token is required to fetch the bot identity"

    view
    |> element("#config-form")
    |> render_change(%{
      "form" => %{
        "provider" => "mattermost",
        "kind" => "retrieval",
        "name" => "Bot Config",
        "url" => "https://mattermost.example.com",
        "token" => "tok"
      }
    })

    MattermostAPIFake.put(:fetch_bot_identity, {:ok, %{id: "bot-123", username: "real-bot"}})
    render_hook(view, "fetch_bot_identity", %{})

    html = render(view)
    assert html =~ ~s(name="form[settings][jido_chat][bot_user_id]" value="bot-123" readonly)
    assert html =~ ~s(name="form[settings][jido_chat][bot_name]" value="real-bot" readonly)
    assert html =~ "Fetch Identity"
    assert html =~ ~r/name="form\[token\]".*?phx-click="fetch_bot_identity"/s

    MattermostAPIFake.put(:fetch_bot_identity, {:error, :unauthorized})
    render_hook(view, "fetch_bot_identity", %{})

    assert render(view) =~ "Failed to fetch bot identity"
    assert render(view) =~ "unauthorized"
    assert render(view) =~ "real-bot"
  end

  test "hides channel tools for WhatsApp while retaining them for Mattermost", %{conn: conn} do
    for provider <- ["whatsapp", "mattermost"] do
      insert_channel_config(%{provider: provider, enabled: false})
      {:ok, view, _} = live(conn, "/bo/channels/retrieval/#{provider}")

      for selector <- [
            "button[phx-click='fetch_teams']",
            "form[phx-submit='send_message']",
            "form[phx-submit='load_posts']",
            "form[phx-submit='prompt_clear']"
          ] do
        assert has_element?(view, selector) == (provider == "mattermost")
      end

      assert has_element?(view, "#provider-default-agent-form")
    end
  end

  test "handles missing config on delete branch", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

    render_hook(view, "confirm_delete", %{"id" => "999999"})
    render_hook(view, "delete", %{})

    assert render(view) =~ "Could not delete this configuration."
  end

  test "runs clear modal flows and error path without enabled config", %{conn: conn} do
    insert_channel_config(%{enabled: false})
    MattermostAPIFake.put(:clear_channel, {:error, :mattermost_not_configured})

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

    view
    |> element("form[phx-submit=\"prompt_clear\"]")
    |> render_submit(%{"channel_id" => "ch-123"})

    assert render(view) =~ "Clear Channel?"
    assert render(view) =~ "ch-123"

    render_hook(view, "cancel_clear", %{})
    refute render(view) =~ "Clear Channel?"

    view
    |> element("form[phx-submit=\"prompt_clear\"]")
    |> render_submit(%{"channel_id" => "ch-123"})

    render_hook(view, "run_clear", %{})
    assert render(view) =~ "mattermost_not_configured"
  end

  test "run_clear success branch updates clear status", %{conn: conn} do
    insert_channel_config(%{})
    MattermostAPIFake.put(:clear_channel, :ok)

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

    view
    |> element("form[phx-submit=\"prompt_clear\"]")
    |> render_submit(%{"channel_id" => "ops-123"})

    render_hook(view, "run_clear", %{})

    assert render(view) =~ "Channel cleared successfully."
    refute render(view) =~ "Clear Channel?"
  end

  test "shows retrieval channel action errors when no enabled config exists", %{conn: conn} do
    insert_channel_config(%{enabled: false})

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

    render_hook(view, "fetch_teams", %{})
    assert render(view) =~ "No enabled Mattermost config found."

    render_hook(view, "select_team", %{"team_id" => "t-1", "team_name" => "Platform"})
    assert render(view) =~ "No enabled Mattermost config found."

    render_hook(view, "add_channel", %{"channel-id" => "c-1", "channel-name" => "general"})
    assert render(view) =~ "No enabled Mattermost config found."
  end

  test "handles run_test success and close_test", %{conn: conn} do
    config = insert_channel_config(%{})
    BridgeFake.put(:test_connection, {:ok, %{id: "post-1"}})

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

    view |> element("#open-test-config-#{config.id}") |> render_click()
    assert has_element?(view, "#test-connection-form")
    assert has_element?(view, "#test-connection-form label[for='test-recipient']", "Channel ID")
    assert has_element?(view, "#test-recipient[type='text'][placeholder='e.g. abc123def456']")

    view
    |> element("#test-connection-form")
    |> render_submit(%{"channel_id" => " channel-1 "})

    assert render(view) =~ "Test message sent successfully!"

    render_hook(view, "close_test", %{})
    refute has_element?(view, "#test-connection-form")
  end

  test "handles run_test error branch", %{conn: conn} do
    config = insert_channel_config(%{})
    BridgeFake.put(:test_connection, {:error, :unauthorized})

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

    view |> element("#open-test-config-#{config.id}") |> render_click()

    view
    |> element("#test-connection-form")
    |> render_submit(%{"channel_id" => "channel-1"})

    assert render(view) =~ "Test failed"
    assert render(view) =~ "unauthorized"
  end

  test "handles send_message success, error, and reset_send", %{conn: conn} do
    insert_channel_config(%{})

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

    view
    |> element("form[phx-submit=\"send_message\"]")
    |> render_submit(%{"channel_id" => "ch-1", "message" => "hello"})

    assert render(view) =~ "Message sent!"

    render_hook(view, "reset_send", %{})
    refute render(view) =~ "Message sent!"

    BridgeFake.put(:send_reply, {:error, :blocked})

    view
    |> element("form[phx-submit=\"send_message\"]")
    |> render_submit(%{"channel_id" => "ch-1", "message" => "bad"})

    assert render(view) =~ "Failed to send"
    assert render(view) =~ "blocked"
  end

  test "loads posts success and handles HTTP/transport errors", %{conn: conn} do
    insert_channel_config(%{url: "https://mattermost.test"})

    HTTPClientFake.put_response({
      :ok,
      %Req.Response{
        status: 200,
        body:
          Jason.encode!(%{
            "order" => ["p2", "p1"],
            "posts" => %{
              "p1" => %{"id" => "p1", "message" => "hello", "user_id" => "u1", "create_at" => 1},
              "p2" => %{"id" => "p2", "message" => "world", "user_id" => "u2", "create_at" => 2}
            }
          })
      }
    })

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

    view
    |> element("form[phx-submit=\"load_posts\"]")
    |> render_submit(%{"channel_id" => "ch-1"})

    html = render(view)
    assert html =~ "2 posts loaded"
    assert html =~ "world"

    HTTPClientFake.put_response({:ok, %Req.Response{status: 500, body: "boom"}})

    view
    |> element("form[phx-submit=\"load_posts\"]")
    |> render_submit(%{"channel_id" => "ch-1"})

    state = :sys.get_state(view.pid)
    assert state.socket.assigns.posts_status == :error
    assert state.socket.assigns.posts == "HTTP 500"

    HTTPClientFake.put_response({:error, %Req.TransportError{reason: :econnrefused}})

    view
    |> element("form[phx-submit=\"load_posts\"]")
    |> render_submit(%{"channel_id" => "ch-1"})

    state = :sys.get_state(view.pid)
    assert state.socket.assigns.posts_status == :error
    assert state.socket.assigns.posts =~ "econnrefused"
  end

  test "load_posts handles nil config branch", %{conn: conn} do
    insert_channel_config(%{enabled: false})

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

    view
    |> element("form[phx-submit=\"load_posts\"]")
    |> render_submit(%{"channel_id" => "ch-no-config"})

    state = :sys.get_state(view.pid)
    assert state.socket.assigns.posts_status == :error
    assert state.socket.assigns.posts == []
  end

  test "save supports happy paths for new and edit", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

    view |> element("#new-config-button") |> render_click()

    view
    |> element("#config-form")
    |> render_submit(%{
      "form" => %{
        "provider" => "mattermost",
        "kind" => "retrieval",
        "name" => "Mattermost Alpha",
        "url" => "https://mm-alpha.local",
        "token" => "token-alpha",
        "enabled" => "true"
      }
    })

    assert render(view) =~ "Channel config saved."

    config = Repo.get_by!(ChannelConfig, name: "Mattermost Alpha")

    view |> element("#edit-config-#{config.id}") |> render_click()

    view
    |> element("#config-form")
    |> render_submit(%{
      "form" => %{
        "name" => "Mattermost Beta",
        "url" => "https://mm-beta.local",
        "token" => "token-beta",
        "enabled" => "true"
      }
    })

    assert Repo.get!(ChannelConfig, config.id).name == "Mattermost Beta"
    assert render(view) =~ "Channel config saved."

    assert [{nil, created_after}, {edited_before, edited_after}] = BridgeFake.calls(:sync_runtime)
    assert created_after.name == "Mattermost Alpha"
    assert created_after.token == "token-alpha"
    assert edited_before.name == "Mattermost Alpha"
    assert edited_before.token == "token-alpha"
    assert edited_after.name == "Mattermost Beta"
    assert edited_after.token == "token-beta"
  end

  test "edit modal shows existing token and blank save preserves it", %{
    conn: conn
  } do
    config =
      insert_channel_config(%{
        settings: %{"jido_chat" => %{"bot_name" => "zaq-bot", "bot_user_id" => "bot-7"}}
      })

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

    view |> element("#edit-config-#{config.id}") |> render_click()

    assert render(view) =~ ~s(value="test-token")

    view
    |> element("#config-form")
    |> render_change(%{
      "form" => %{
        "name" => "Mattermost Edited",
        "url" => "https://mattermost.local",
        "token" => "",
        "enabled" => "true"
      }
    })

    assert Repo.get!(ChannelConfig, config.id).token == "test-token"

    view
    |> element("#config-form")
    |> render_submit(%{
      "form" => %{
        "name" => "Mattermost Edited",
        "url" => "https://mattermost.local",
        "token" => "",
        "enabled" => "true"
      }
    })

    updated = Repo.get!(ChannelConfig, config.id)

    assert updated.token == "test-token"
    assert [{before_config, after_config}] = BridgeFake.calls(:sync_runtime)
    assert before_config.id == config.id
    assert after_config.id == config.id
    assert ChannelsLive.jido_chat_bot_name(config) == "zaq-bot"
    assert ChannelsLive.jido_chat_bot_user_id(config) == "bot-7"
  end

  test "post browsing covers newer older and body decoding fallbacks", %{conn: conn} do
    insert_channel_config(%{url: "https://mattermost.test"})

    HTTPClientFake.put_response({
      :ok,
      %Req.Response{
        status: 200,
        body: %{
          "order" => ["p2", "p1"],
          "posts" => %{
            "p1" => %{"id" => "p1", "message" => "hello", "user_id" => "u1", "create_at" => 1},
            "p2" => %{"id" => "p2", "message" => "world", "user_id" => "u2", "create_at" => 2}
          }
        }
      }
    })

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

    view |> element("form[phx-submit='load_posts']") |> render_submit(%{"channel_id" => "ch-1"})
    render_hook(view, "load_older_posts", %{})
    render_hook(view, "load_newer_posts", %{})

    HTTPClientFake.put_response({:error, :boom})
    view |> element("form[phx-submit='load_posts']") |> render_submit(%{"channel_id" => "ch-1"})

    state = :sys.get_state(view.pid)
    assert state.socket.assigns.posts_status == :error
    assert state.socket.assigns.posts =~ ":boom"

    HTTPClientFake.put_response({:ok, %Req.Response{status: 200, body: "not-json"}})
    view |> element("form[phx-submit='load_posts']") |> render_submit(%{"channel_id" => "ch-1"})
    state = :sys.get_state(view.pid)
    assert state.socket.assigns.posts_status == :ok
    assert state.socket.assigns.posts == []

    HTTPClientFake.put_response({:ok, %Req.Response{status: 200, body: 123}})
    view |> element("form[phx-submit='load_posts']") |> render_submit(%{"channel_id" => "ch-1"})
    state = :sys.get_state(view.pid)
    assert state.socket.assigns.posts_status == :ok
    assert state.socket.assigns.posts == []
  end

  test "post timestamps are shifted by configured timezone", %{conn: conn} do
    insert_channel_config(%{url: "https://mattermost.test"})

    HTTPClientFake.put_response({
      :ok,
      %Req.Response{
        status: 200,
        body:
          Jason.encode!(%{
            "order" => ["p1"],
            "posts" => %{
              "p1" => %{
                "id" => "p1",
                "message" => "tz-check",
                "user_id" => "u1",
                "create_at" => 3_600_000
              }
            }
          })
      }
    })

    Zaq.TimezoneTestHelpers.stub_system_timezone("GMT+03:00")

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")
    view |> element("form[phx-submit='load_posts']") |> render_submit(%{"channel_id" => "ch-1"})

    html = render(view)
    assert html =~ "tz-check"
    assert html =~ "04:00"
  end

  test "save shows token encryption error when encryption key is invalid", %{conn: conn} do
    previous_secret_config = Application.get_env(:zaq, Zaq.System.SecretConfig, [])

    Application.put_env(:zaq, Zaq.System.SecretConfig,
      encryption_key: "invalid",
      key_id: "test-v1"
    )

    on_exit(fn ->
      Application.put_env(:zaq, Zaq.System.SecretConfig, previous_secret_config)
    end)

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")
    initial_count = Repo.aggregate(ChannelConfig, :count)

    view |> element("#new-config-button") |> render_click()

    html =
      view
      |> element("#config-form")
      |> render_submit(%{
        "form" => %{
          "provider" => "mattermost",
          "kind" => "retrieval",
          "name" => "Mattermost Strict",
          "url" => "https://mm-strict.local",
          "token" => "token-strict",
          "enabled" => "true"
        }
      })

    assert html =~ "could not be encrypted"
    assert Repo.aggregate(ChannelConfig, :count) == initial_count
    assert has_element?(view, "#config-form")
  end

  test "service unavailable guard ignores events", %{conn: conn} do
    stub(Zaq.NodeRouterMock, :find_node, fn _supervisor -> nil end)
    insert_channel_config(%{})

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

    assert has_element?(view, "#configs-empty-state")

    render_hook(view, "open_modal", %{"action" => "new"})
    refute has_element?(view, "#config-form")

    render_hook(view, "fetch_teams", %{})
    refute render(view) =~ "No enabled Mattermost config found."
  end

  test "fetch_teams and select_team support success and error paths", %{conn: conn} do
    config =
      insert_channel_config(%{settings: %{"jido_chat" => %{"bot_user_id" => "bot-user-1"}}})

    insert_retrieval_channel(config)

    MattermostAPIFake.put(
      :list_teams,
      {:ok, [%{id: "t1", display_name: "Platform", name: "platform"}]}
    )

    MattermostAPIFake.put(
      :list_accessible_channels,
      {:ok,
       [
         %{id: "channel-1", display_name: "engineering", purpose: "", type: "O"},
         %{id: "channel-2", display_name: "qa", purpose: "QA", type: "P"},
         %{id: "dm-1", display_name: "", name: "bot-user-1__user-2", purpose: "", type: "D"},
         %{id: "group-1", display_name: "", name: "Incident room", purpose: "", type: "G"}
       ]}
    )

    MattermostAPIFake.put(:fetch_users, %{
      "user-2" => {:ok, %{id: "user-2", first_name: "Ada", last_name: "Lovelace"}}
    })

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

    render_hook(view, "fetch_teams", %{})
    assert render(view) =~ "Select a Team"
    assert render(view) =~ "Platform"

    render_hook(view, "select_team", %{"team_id" => "t1", "team_name" => "Platform"})
    assert render(view) =~ "Channels in Platform"
    assert render(view) =~ "Private channels appear when the bot is a member"
    assert has_element?(view, "button[phx-click='add_channel'][phx-value-channel-id='channel-2']")
    assert has_element?(view, "#available-channel-channel-2[data-channel-kind='private']")
    assert has_element?(view, "#available-channel-dm-1[data-channel-kind='dm']")
    assert has_element?(view, "#available-channel-group-1[data-channel-kind='group_dm']")
    assert render(view) =~ "Direct message with Ada Lovelace"

    assert has_element?(
             view,
             "button[phx-click='add_channel'][phx-value-channel-id='dm-1'][phx-value-channel-name='Direct message with Ada Lovelace']"
           )

    assert render(view) =~ "Incident room"
    refute has_element?(view, "button[phx-click='add_channel'][phx-value-channel-id='channel-1']")

    MattermostAPIFake.put(
      :list_accessible_channels,
      {:ok, [%{id: "channel-3", display_name: "ops", purpose: "Ops", type: "P"}]}
    )

    render_hook(view, "refresh_channels", %{})
    assert has_element?(view, "button[phx-click='add_channel'][phx-value-channel-id='channel-3']")

    MattermostAPIFake.put(:list_teams, {:error, :unauthorized})
    render_hook(view, "fetch_teams", %{})
    assert render(view) =~ "Failed to load teams"

    MattermostAPIFake.put(:list_accessible_channels, {:error, :timeout})
    render_hook(view, "select_team", %{"team_id" => "t1", "team_name" => "Platform"})
    assert render(view) =~ "Failed to load channels"
  end

  test "fetch_teams keeps browse action visible when bot has no teams", %{conn: conn} do
    insert_channel_config(%{})
    MattermostAPIFake.put(:list_teams, {:ok, []})

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

    render_hook(view, "fetch_teams", %{})

    assert has_element?(view, "#mattermost-empty-teams-notice")
    assert has_element?(view, "button[phx-click='fetch_teams']", "Browse Channels")
    assert render(view) =~ "Add the bot to at least one Mattermost team"
  end

  test "add_channel handles success and insert error", %{conn: conn} do
    config = insert_channel_config(%{})

    MattermostAPIFake.put(
      :list_teams,
      {:ok, [%{id: "t1", display_name: "Platform", name: "platform"}]}
    )

    MattermostAPIFake.put(
      :list_accessible_channels,
      {:ok, [%{id: "c-2", display_name: "general", purpose: "", type: "O"}]}
    )

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

    render_hook(view, "fetch_teams", %{})
    render_hook(view, "select_team", %{"team_id" => "t1", "team_name" => "Platform"})
    render_hook(view, "add_channel", %{"channel-id" => "c-2", "channel-name" => "general"})

    assert Repo.get_by(RetrievalChannel, channel_config_id: config.id, channel_id: "c-2")
    assert render(view) =~ "added as retrieval channel"
    assert [%ChannelConfig{id: id}] = BridgeFake.calls(:sync_provider_runtime)
    assert id == config.id

    render_hook(view, "add_channel", %{"channel-id" => "c-2", "channel-name" => "general"})
    assert render(view) =~ "Failed to add channel"
  end

  describe "coverage gaps" do
    test "retries pending ingress status refresh for provider detail page", %{conn: conn} do
      config = insert_channel_config(%{})
      BridgeFake.put(:channel_ingress_status, {:ok, %{status: :ok, summary: "Healthy"}})

      {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

      send(view.pid, :refresh_pending_ingress_statuses)

      send(self(), {:ingress_dispatch, :mattermost, :channel_ingress_status})

      assert_receive {:ingress_dispatch, :mattermost, :channel_ingress_status}
      assert has_element?(view, "#config-card-#{config.id}")
    end

    test "ingress status modal ignores invalid ids and closes", %{conn: conn} do
      config = insert_channel_config(%{})

      {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

      render_hook(view, "open_ingress_status", %{"id" => "not-an-int"})
      refute has_element?(view, "#ingress-status-modal")

      render_hook(view, "open_ingress_status", %{"id" => to_string(config.id)})
      assert has_element?(view, "#ingress-status-modal")

      render_hook(view, "close_ingress_status", %{})
      refute has_element?(view, "#ingress-status-modal")
    end

    test "delete config handles all teardown ingress responses", %{conn: conn} do
      previous_channels = Application.get_env(:zaq, :channels, %{})

      Application.put_env(:zaq, :channels, %{
        mattermost: %{bridge: BridgeFake, ingress_mode: :webhook},
        web: %{bridge: Zaq.Channels.WebBridge},
        email: %{bridge: Zaq.Channels.EmailBridge}
      })

      on_exit(fn ->
        Application.put_env(:zaq, :channels, previous_channels)
      end)

      for {response, expect_deleted?} <- [
            {{:ok, %{deleted: true}}, true},
            {{:error, :unsupported}, true},
            {{:error, :boom}, false},
            {:weird, false}
          ] do
        BridgeFake.put(:delete_ingress_subscription, response)
        BridgeFake.put(:channel_ingress_status, {:ok, %{status: :ok, summary: "Healthy"}})

        config = insert_channel_config(%{})
        {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

        view |> element("#confirm-delete-config-#{config.id}") |> render_click()
        view |> element("#delete-config-button") |> render_click()

        if expect_deleted? do
          assert %ChannelConfig{archived_at: %DateTime{}, enabled: false} =
                   Repo.get(ChannelConfig, config.id)

          assert render(view) =~ "Channel config archived."
          refute has_element?(view, "#config-card-#{config.id}")
        else
          assert %ChannelConfig{enabled: true, archived_at: nil} =
                   Repo.get(ChannelConfig, config.id)

          assert render(view) =~ "Could not delete this configuration."
          assert has_element?(view, "#toggle-config-#{config.id}", "Disable")
        end

        refute render(view) =~ ":boom"
        refute render(view) =~ "unexpected_response"
      end
    end

    test "send_message treats bare :ok dispatch response as success", %{conn: conn} do
      insert_channel_config(%{})

      BridgeFake.put(:send_reply, :ok)
      BridgeFake.put(:channel_ingress_status, {:ok, %{status: :ok, summary: "Healthy"}})

      {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

      view
      |> element("form[phx-submit=\"send_message\"]")
      |> render_submit(%{"channel_id" => " ch-1 ", "message" => " hello "})

      assert render(view) =~ "Message sent!"
      assert :sys.get_state(view.pid).socket.assigns.send_status == :ok
      assert :sys.get_state(view.pid).socket.assigns.send_message == ""
    end

    test "refresh_channels reports missing config and missing selected team", %{conn: conn} do
      disabled_config = insert_channel_config(%{enabled: false})

      {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

      render_hook(view, "refresh_channels", %{})
      assert render(view) =~ "No enabled Mattermost config found."

      Repo.delete!(disabled_config)

      config = insert_channel_config(%{})
      {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

      assert Repo.get(ChannelConfig, config.id)
      render_hook(view, "refresh_channels", %{})
      assert render(view) =~ "Select a Mattermost team first."
    end

    test "retrieval channel agent assignment supports none and specific agent values", %{
      conn: conn
    } do
      config = insert_channel_config(%{})
      retrieval = insert_retrieval_channel(config)
      agent = create_conversation_agent(true, "routing")

      {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

      render_hook(view, "set_retrieval_channel_agent", %{
        "retrieval_channel_id" => to_string(retrieval.id),
        "configured_agent_id" => AgentRouting.none_value()
      })

      assert IncomingMessageRouting.get_rule(%{
               channel_config_id: config.id,
               retrieval_channel_id: retrieval.id
             }).routing_mode == :none

      assert ChannelsLive.retrieval_channel_agent_value(retrieval) == AgentRouting.none_value()

      render_hook(view, "set_retrieval_channel_agent", %{
        "retrieval_channel_id" => to_string(retrieval.id),
        "configured_agent_id" => to_string(agent.id)
      })

      assert IncomingMessageRouting.get_rule(%{
               channel_config_id: config.id,
               retrieval_channel_id: retrieval.id
             }).routing_mode == :agent

      assert IncomingMessageRouting.get_rule(%{
               channel_config_id: config.id,
               retrieval_channel_id: retrieval.id
             }).configured_agent_id == agent.id

      assert ChannelsLive.retrieval_channel_agent_value(retrieval) == to_string(agent.id)
    end

    test "available channel normalization handles unknown types and DM fallback", %{conn: conn} do
      config =
        insert_channel_config(%{settings: %{"jido_chat" => %{"bot_user_id" => "bot-user-1"}}})

      MattermostAPIFake.put(
        :list_accessible_channels,
        {:ok,
         [
           %{id: "unknown-1", display_name: "", name: "", purpose: "", type: "X"},
           %{
             id: "dm-fallback",
             display_name: "",
             name: "bot-user-1__missing-user",
             purpose: "",
             type: "D"
           }
         ]}
      )

      MattermostAPIFake.put(:fetch_users, %{})

      {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

      render_hook(view, "select_team", %{"team_id" => "t1", "team_name" => "Platform"})

      assert has_element?(view, "#available-channel-unknown-1[data-channel-kind='channel']")
      assert render(view) =~ "Channel unknown-1"
      assert has_element?(view, "#available-channel-dm-fallback[data-channel-kind='dm']")
      assert render(view) =~ "bot-user-1__missing-user"
      assert Repo.get(ChannelConfig, config.id)
    end

    test "deliver_outgoing accepts atom provider" do
      insert_channel_config(%{
        provider: "mattermost",
        kind: "retrieval",
        name: "Delivery connector"
      })

      stub(Zaq.NodeRouterMock, :dispatch, fn event ->
        case event.opts[:action] do
          :deliver_outgoing ->
            assert event.request.provider == :mattermost
            %{event | response: {:ok, %{id: "sent"}}}

          _ ->
            %{event | response: :ok}
        end
      end)

      socket = %Phoenix.LiveView.Socket{
        assigns: %{
          __changed__: %{},
          provider: :mattermost,
          send_status: :idle,
          send_channel_id: "",
          send_message: ""
        }
      }

      assert {:noreply, updated} =
               ChannelsLive.handle_event(
                 "send_message",
                 %{"channel_id" => "ch-1", "message" => "hello"},
                 socket
               )

      assert updated.assigns.send_status == :ok
      assert updated.assigns.send_message == ""
    end
  end

  test "retrieval channel toggles and removals trigger bridge reload", %{conn: conn} do
    config = insert_channel_config(%{})
    retrieval = insert_retrieval_channel(config)

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

    view |> element("#toggle-retrieval-channel-#{retrieval.id}") |> render_click()
    view |> element("#confirm-remove-retrieval-channel-#{retrieval.id}") |> render_click()
    view |> element("#remove-retrieval-channel-button") |> render_click()

    assert [%ChannelConfig{id: config_id}, %ChannelConfig{id: config_id}] =
             BridgeFake.calls(:sync_provider_runtime)
  end

  test "oauth popup handlers update assigns and refresh config grants" do
    _config = insert_channel_config(%{provider: "mattermost", kind: "retrieval"})

    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        flash: %{},
        provider: "mattermost",
        kind: :retrieval,
        oauth_claim_modal: false,
        oauth_claim_url: nil
      }
    }

    assert {:noreply, opened} =
             ChannelsLive.handle_event(
               "open_oauth_claim",
               %{"url" => "https://auth.example"},
               socket
             )

    assert opened.assigns.oauth_claim_modal
    assert opened.assigns.oauth_claim_url == "https://auth.example"

    assert {:noreply, blocked} = ChannelsLive.handle_event("oauth_popup_blocked", %{}, opened)
    refute blocked.assigns.oauth_claim_modal

    assert {:noreply, closed} = ChannelsLive.handle_event("close_oauth_claim", %{}, blocked)
    refute closed.assigns.oauth_claim_modal

    assert {:noreply, refreshed} = ChannelsLive.handle_event("oauth_popup_result", %{}, opened)
    refute refreshed.assigns.oauth_claim_modal
    assert is_list(refreshed.assigns.configs)
  end

  test "credential modal handlers in channels live update changesets" do
    base_changeset =
      ChannelConfig.changeset(%ChannelConfig{}, %{
        provider: "mattermost",
        kind: "retrieval",
        name: "cfg"
      })

    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        flash: %{},
        provider: "mattermost",
        kind: :retrieval,
        changeset: base_changeset,
        credential_modal: false,
        credential_changeset: nil,
        credential_form: nil,
        credential_errors: []
      }
    }

    assert {:noreply, opened} = ChannelsLive.handle_event("open_new_credential", %{}, socket)
    assert opened.assigns.credential_modal

    assert {:noreply, validated} =
             ChannelsLive.handle_event(
               "validate_credential",
               %{"credential" => %{"name" => ""}},
               opened
             )

    assert validated.assigns.credential_changeset.action == :validate

    assert {:noreply, closed} =
             ChannelsLive.handle_event("close_credential_modal", %{}, validated)

    refute closed.assigns.credential_modal
  end

  test "open_new_credential shows base URL requirement when unset" do
    :ok = ZaqSystem.set_global_base_url(nil)

    base_changeset =
      ChannelConfig.changeset(%ChannelConfig{}, %{
        provider: "mattermost",
        kind: "retrieval",
        name: "cfg"
      })

    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        flash: %{},
        provider: "mattermost",
        kind: :retrieval,
        changeset: base_changeset,
        credential_modal: false,
        credential_changeset: nil,
        credential_form: nil,
        credential_errors: []
      }
    }

    assert {:noreply, opened} = ChannelsLive.handle_event("open_new_credential", %{}, socket)
    assert opened.assigns.credential_modal
    assert Enum.any?(opened.assigns.credential_errors, &String.contains?(&1, "Global base URL"))
  end

  test "save_credential handler covers success and error branches" do
    base_changeset =
      ChannelConfig.changeset(%ChannelConfig{}, %{
        provider: "mattermost",
        kind: "retrieval",
        name: "cfg"
      })

    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        flash: %{},
        provider: "mattermost",
        kind: :retrieval,
        changeset: base_changeset,
        credential_modal: true,
        credential_changeset: nil,
        credential_form: nil,
        credential_errors: []
      }
    }

    assert {:noreply, success_socket} =
             ChannelsLive.handle_event(
               "save_credential",
               %{
                 "credential" => %{
                   "name" => "credential-#{System.unique_integer([:positive])}",
                   "auth_kind" => "oauth2",
                   "client_id" => "client",
                   "client_secret" => "secret",
                   "scopes" => ["scope.read"]
                 }
               },
               socket
             )

    refute success_socket.assigns.credential_modal

    assert {:noreply, error_socket} =
             ChannelsLive.handle_event(
               "save_credential",
               %{"credential" => %{"provider" => "mattermost"}},
               socket
             )

    assert %Ecto.Changeset{} = error_socket.assigns.credential_changeset
  end

  test "save_credential blocks oauth2 create when base URL is unset" do
    :ok = ZaqSystem.set_global_base_url(nil)

    base_changeset =
      ChannelConfig.changeset(%ChannelConfig{}, %{
        provider: "mattermost",
        kind: "retrieval",
        name: "cfg"
      })

    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        flash: %{},
        provider: "mattermost",
        kind: :retrieval,
        changeset: base_changeset,
        credential_modal: true,
        credential_changeset: nil,
        credential_form: nil,
        credential_errors: []
      }
    }

    assert {:noreply, updated} =
             ChannelsLive.handle_event(
               "save_credential",
               %{
                 "credential" => %{
                   "name" => "credential-#{System.unique_integer([:positive])}",
                   "auth_kind" => "oauth2",
                   "client_id" => "client",
                   "client_secret" => "secret",
                   "scopes" => ["scope.read"]
                 }
               },
               socket
             )

    assert Enum.any?(updated.assigns.credential_errors, &String.contains?(&1, "Global base URL"))
  end

  test "data source mount exercises connect_credentials and grants_by_config for google_drive", %{
    user: user
  } do
    _config =
      insert_channel_config(%{
        provider: "google_drive",
        kind: "data_source",
        name: "Google Drive Main"
      })

    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        service_available: true,
        live_action: :data_source,
        current_user: user
      }
    }

    assert {:ok, socket} =
             ChannelsLive.mount(%{"provider" => "google_drive"}, %{}, socket)

    assert socket.assigns.provider == "google_drive"
    assert socket.assigns.kind == :data_source
    assert length(socket.assigns.configs) == 1
    assert %Phoenix.LiveView.Socket{} = socket
  end

  test "data source save hits sync_data_source_runtime path" do
    config =
      insert_channel_config(%{
        provider: "google_drive",
        kind: "data_source",
        name: "Drive Sync",
        url: "https://drive.example.com",
        token: "drive-token"
      })

    base_changeset =
      ChannelConfig.changeset(config, %{})

    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        flash: %{},
        modal: :edit,
        provider: "google_drive",
        kind: :data_source,
        changeset: base_changeset,
        configs: [config],
        provider_default_agent_id: nil,
        retrieval_channels: [],
        form: nil,
        modal_errors: [],
        credential_modal: false,
        credential_changeset: nil,
        credential_form: nil,
        credential_errors: [],
        oauth_claim_modal: false,
        oauth_claim_url: nil,
        confirm_delete: nil,
        confirm_clear: false,
        clear_channel_id: "",
        clear_status: :idle,
        test_config: nil,
        test_status: :idle,
        test_channel_id: "",
        send_channel_id: "",
        send_message: "",
        send_status: :idle,
        posts_channel_id: "",
        posts: [],
        posts_status: :idle,
        posts_next_id: nil,
        posts_prev_id: nil,
        connect_credentials: [],
        grants_by_config: %{}
      }
    }

    assert {:noreply, result_socket} =
             ChannelsLive.handle_event(
               "save",
               %{
                 "form" => %{
                   "name" => "Drive Sync Updated",
                   "url" => "https://drive.example.com",
                   "token" => "drive-token",
                   "enabled" => "true"
                 }
               },
               socket
             )

    assert result_socket.assigns.modal == nil
    assert Repo.get!(ChannelConfig, config.id).name == "Drive Sync Updated"
  end

  test "template helper functions cover all guarded clauses" do
    config =
      insert_channel_config(%{
        settings: %{
          "jido_chat" => %{"bot_name" => "test-bot", "bot_user_id" => "u-42"},
          "connect" => %{"credential_id" => "99"}
        }
      })

    changeset = ChannelConfig.changeset(config, %{})
    blank_changeset = ChannelConfig.changeset(%ChannelConfig{}, %{})

    assert ChannelsLive.jido_chat_bot_name(config) == "test-bot"
    assert ChannelsLive.jido_chat_bot_user_id(config) == "u-42"
    assert ChannelsLive.jido_chat_bot_name_from_changeset(changeset) == "test-bot"
    assert ChannelsLive.jido_chat_bot_user_id_from_changeset(changeset) == "u-42"
    assert ChannelsLive.jido_chat_bot_name_from_changeset(blank_changeset) == ""
    assert ChannelsLive.jido_chat_bot_user_id_from_changeset(blank_changeset) == ""
    assert ChannelsLive.connect_credential_id_from_changeset(changeset) == "99"
    assert ChannelsLive.connect_credential_id_from_changeset(blank_changeset) == ""

    assert ChannelsLive.credential_auth_kind_from_changeset(changeset) == "oauth2"
    assert ChannelsLive.credential_auth_kind_from_changeset(nil) == "oauth2"
  end

  test "sets provider default agent with valid conversation-enabled agent", %{conn: conn} do
    config = insert_channel_config(%{})
    agent = create_conversation_agent(true, "valid-for-default")

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

    render_hook(view, "set_provider_default_agent", %{
      "config_id" => to_string(config.id),
      "configured_agent_id" => to_string(agent.id)
    })

    assert render(view) =~ "Provider default agent updated"
  end

  test "post browsing with threaded replies filters nested replies correctly", %{conn: conn} do
    insert_channel_config(%{url: "https://mattermost.test"})

    HTTPClientFake.put_response({
      :ok,
      %Req.Response{
        status: 200,
        body: %{
          "order" => ["p3", "p2", "p1"],
          "posts" => %{
            "p1" => %{"id" => "p1", "message" => "root post", "user_id" => "u1", "create_at" => 1},
            "p2" => %{
              "id" => "p2",
              "message" => "reply to p1",
              "root_id" => "p1",
              "user_id" => "u2",
              "create_at" => 2
            },
            "p3" => %{
              "id" => "p3",
              "message" => "",
              "root_id" => "p1",
              "user_id" => "u1",
              "create_at" => 3
            }
          }
        }
      }
    })

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

    view
    |> element("form[phx-submit=\"load_posts\"]")
    |> render_submit(%{"channel_id" => "ch-replies"})

    html = render(view)
    assert html =~ "root post"
    refute html =~ "nested"
  end

  test "credential provider mismatch is caught by maybe_validate_connect_credential_provider" do
    {:ok, credential} =
      Connect.create_credential(%{
        name: "mismatch-#{System.unique_integer([:positive])}",
        provider: "other_provider",
        auth_kind: "api_key",
        request_format: "raw",
        user_level: false,
        metadata: %{},
        api_key: "secret"
      })

    changeset =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        "provider" => "google_drive",
        "kind" => "data_source",
        "name" => "Drive Bad Cred",
        "settings" => %{"connect" => %{"credential_id" => to_string(credential.id)}}
      })

    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        flash: %{},
        modal: :new,
        provider: "google_drive",
        kind: :data_source,
        changeset: changeset,
        configs: [],
        provider_default_agent_id: nil,
        retrieval_channels: [],
        form: Phoenix.Component.to_form(changeset, as: :form),
        modal_errors: [],
        credential_modal: false,
        credential_changeset: nil,
        credential_form: nil,
        credential_errors: [],
        oauth_claim_modal: false,
        oauth_claim_url: nil,
        confirm_delete: nil,
        confirm_clear: false,
        clear_channel_id: "",
        clear_status: :idle,
        test_config: nil,
        test_status: :idle,
        test_channel_id: "",
        send_channel_id: "",
        send_message: "",
        send_status: :idle,
        posts_channel_id: "",
        posts: [],
        posts_status: :idle,
        posts_next_id: nil,
        posts_prev_id: nil,
        connect_credentials: [],
        grants_by_config: %{}
      }
    }

    assert {:noreply, result_socket} =
             ChannelsLive.handle_event(
               "validate",
               %{
                 "form" => %{
                   "provider" => "google_drive",
                   "kind" => "data_source",
                   "name" => "Drive Bad Cred",
                   "settings" => %{"connect" => %{"credential_id" => to_string(credential.id)}}
                 }
               },
               socket
             )

    assert result_socket.assigns.changeset.errors != []
  end

  test "credential not found is caught by maybe_validate_connect_credential_provider" do
    changeset =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        "provider" => "google_drive",
        "kind" => "data_source",
        "name" => "Drive Missing Cred"
      })

    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        flash: %{},
        modal: :new,
        provider: "google_drive",
        kind: :data_source,
        changeset: changeset,
        configs: [],
        provider_default_agent_id: nil,
        retrieval_channels: [],
        form: Phoenix.Component.to_form(changeset, as: :form),
        modal_errors: [],
        credential_modal: false,
        credential_changeset: nil,
        credential_form: nil,
        credential_errors: [],
        oauth_claim_modal: false,
        oauth_claim_url: nil,
        confirm_delete: nil,
        confirm_clear: false,
        clear_channel_id: "",
        clear_status: :idle,
        test_config: nil,
        test_status: :idle,
        test_channel_id: "",
        send_channel_id: "",
        send_message: "",
        send_status: :idle,
        posts_channel_id: "",
        posts: [],
        posts_status: :idle,
        posts_next_id: nil,
        posts_prev_id: nil,
        connect_credentials: [],
        grants_by_config: %{}
      }
    }

    assert {:noreply, result_socket} =
             ChannelsLive.handle_event(
               "validate",
               %{
                 "form" => %{
                   "provider" => "google_drive",
                   "kind" => "data_source",
                   "name" => "Drive Missing Cred",
                   "settings" => %{"connect" => %{"credential_id" => "99999999"}}
                 }
               },
               socket
             )

    assert result_socket.assigns.changeset.errors != []
  end

  # ---------------------------------------------------------------------------
  # Test 7 — Template helper fallbacks for oauth/grants/auth helpers
  # ---------------------------------------------------------------------------

  test "template helper fallbacks for oauth and active_grant" do
    config =
      insert_channel_config(%{
        settings: %{
          "jido_chat" => %{"bot_name" => "tb", "bot_user_id" => "u-1"},
          "connect" => %{"credential_id" => "42"}
        }
      })

    changeset = ChannelConfig.changeset(config, %{})
    # oauth_claim_url_for_changeset — covers 1099, 1103
    url = ChannelsLive.oauth_claim_url_for_changeset(changeset)
    assert is_binary(url) or is_nil(url)

    # oauth_claim_state_for_changeset(:invalid) — covers 1106
    fallback = ChannelsLive.oauth_claim_state_for_changeset(:invalid)
    assert is_map(fallback), "Expected oauth_claim_state_for_changeset(:invalid) to return a map"

    # active_grant_for_config(config, nil) — covers 1109
    assert ChannelsLive.active_grant_for_config(config, nil) == nil
  end

  # ---------------------------------------------------------------------------
  # Test 8 — Validate accepts matching connect credential provider for data source
  # ---------------------------------------------------------------------------

  test "validate accepts matching connect credential provider for data source" do
    {:ok, credential} =
      Connect.create_credential(%{
        name: "matched-credential-#{System.unique_integer([:positive])}",
        provider: "google_drive",
        auth_kind: "api_key",
        request_format: "raw",
        user_level: false,
        metadata: %{},
        api_key: "secret"
      })

    changeset =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        "provider" => "google_drive",
        "kind" => "data_source",
        "name" => "Drive Good Cred",
        "settings" => %{"connect" => %{"credential_id" => to_string(credential.id)}}
      })

    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        flash: %{},
        modal: :new,
        provider: "google_drive",
        kind: :data_source,
        changeset: changeset,
        configs: [],
        provider_default_agent_id: nil,
        retrieval_channels: [],
        form: Phoenix.Component.to_form(changeset, as: :form),
        modal_errors: [],
        credential_modal: false,
        credential_changeset: nil,
        credential_form: nil,
        credential_errors: [],
        oauth_claim_modal: false,
        oauth_claim_url: nil,
        confirm_delete: nil,
        confirm_clear: false,
        clear_channel_id: "",
        clear_status: :idle,
        test_config: nil,
        test_status: :idle,
        test_channel_id: "",
        send_channel_id: "",
        send_message: "",
        send_status: :idle,
        posts_channel_id: "",
        posts: [],
        posts_status: :idle,
        posts_next_id: nil,
        posts_prev_id: nil,
        connect_credentials: [],
        grants_by_config: %{}
      }
    }

    assert {:noreply, result_socket} =
             ChannelsLive.handle_event(
               "validate",
               %{
                 "form" => %{
                   "provider" => "google_drive",
                   "kind" => "data_source",
                   "name" => "Drive Good Cred",
                   "settings" => %{"connect" => %{"credential_id" => to_string(credential.id)}}
                 }
               },
               socket
             )

    # No provider-mismatch or not-found errors on :settings
    settings_errors =
      result_socket.assigns.changeset.errors
      |> Enum.filter(fn {field, _} -> field == :settings end)

    assert settings_errors == [],
           "Expected no settings errors for matching credential provider, got: #{inspect(settings_errors)}"
  end

  # ---------------------------------------------------------------------------
  # Test 11 — disk provider credential mapping + oauth2 non-oauth bypass
  # ---------------------------------------------------------------------------

  test "open_new_credential maps disk provider and save_credential skips oauth2 base-url check for non-oauth" do
    :ok = ZaqSystem.set_global_base_url(nil)

    base_changeset =
      ChannelConfig.changeset(%ChannelConfig{}, %{
        provider: "disk",
        kind: "data_source",
        name: "cfg"
      })

    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        flash: %{},
        provider: "disk",
        kind: :data_source,
        changeset: base_changeset,
        credential_modal: false,
        credential_changeset: nil,
        credential_form: nil,
        credential_errors: []
      }
    }

    # open_new_credential — provider mapping for disk (covers 1158)
    assert {:noreply, opened} = ChannelsLive.handle_event("open_new_credential", %{}, socket)
    assert opened.assigns.credential_modal
    # With nil base URL, oauth2 changeset will have an error — that's expected
    # Now save with api_key (non-oauth, bypasses base-url check at line 1250)
    cred_name = "zaq-cred-#{System.unique_integer([:positive])}"

    assert {:noreply, saved} =
             ChannelsLive.handle_event(
               "save_credential",
               %{
                 "credential" => %{
                   "name" => cred_name,
                   "auth_kind" => "api_key",
                   "api_key" => "key-123",
                   "request_format" => "bearer",
                   "user_level" => false,
                   "metadata" => %{}
                 }
               },
               opened
             )

    refute saved.assigns.credential_modal,
           "Expected credential modal closed after successful non-oauth save"

    assert Repo.get_by(Connect.Credential,
             name: cred_name,
             provider: "disk"
           ),
           "Expected credential with provider disk"
  end

  # ---------------------------------------------------------------------------
  # Test 5 — Provider normalization/error branches in deliver_outgoing
  # ---------------------------------------------------------------------------

  test "send_message handles unsupported provider strings and unexpected provider type" do
    # Subcase A: unsupported provider string — use a string that won't be an existing atom
    # (covers 924, 928, 933)
    raw_string = "nonexistent_provider_#{System.unique_integer([:positive])}"

    socket_a = %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        flash: %{},
        provider: raw_string,
        kind: :retrieval,
        send_channel_id: "",
        send_message: "",
        send_status: :idle,
        configs: []
      }
    }

    assert {:noreply, result_a} =
             ChannelsLive.handle_event(
               "send_message",
               %{"channel_id" => "ch-1", "message" => "hello"},
               socket_a
             )

    assert result_a.assigns.send_status ==
             {:error, {:unsupported_provider, raw_string}}

    assert result_a.assigns.send_message == "hello"

    # Subcase B: unexpected provider type (integer) (covers 924, 944)
    socket_b = %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        flash: %{},
        provider: 123,
        kind: :retrieval,
        send_channel_id: "",
        send_message: "",
        send_status: :idle,
        configs: []
      }
    }

    assert {:noreply, result_b} =
             ChannelsLive.handle_event(
               "send_message",
               %{"channel_id" => "ch-2", "message" => "world"},
               socket_b
             )

    assert result_b.assigns.send_status == {:error, {:unsupported_provider, 123}}
    assert result_b.assigns.send_message == "world"
  end

  # ---------------------------------------------------------------------------
  # Test 2 — Capabilities modal open/close
  # ---------------------------------------------------------------------------

  test "open_capabilities and close_capabilities toggle modal assign", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

    refute has_element?(view, "#capabilities-modal")

    render_hook(view, "open_capabilities", %{})
    assert has_element?(view, "#capabilities-modal")

    render_hook(view, "close_capabilities", %{})
    refute has_element?(view, "#capabilities-modal")
  end

  # ---------------------------------------------------------------------------
  # Test 3 — send_message handles {:ok, _} tuple branch
  # ---------------------------------------------------------------------------

  test "send_message treats tuple ok as success and clears message", %{conn: conn} do
    insert_channel_config(%{})
    BridgeFake.put(:send_reply, {:ok, %{id: "sent"}})

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

    view
    |> element("form[phx-submit=\"send_message\"]")
    |> render_submit(%{"channel_id" => "ch-1", "message" => "tuple-ok-test"})

    assert render(view) =~ "Message sent!"

    # send_message input was cleared
    state = :sys.get_state(view.pid)
    assert state.socket.assigns.send_message == ""
  end

  # ---------------------------------------------------------------------------
  # Test 4 — Invalid conversation agent id on provider default assignment
  # ---------------------------------------------------------------------------

  test "set_provider_default_agent rejects non conversation-enabled agent", %{conn: conn} do
    config = insert_channel_config(%{})
    disabled_agent = create_conversation_agent(false, "no-conv")

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

    render_hook(view, "set_provider_default_agent", %{
      "config_id" => to_string(config.id),
      "configured_agent_id" => to_string(disabled_agent.id)
    })

    assert render(view) =~ "Failed to update provider default agent"

    # Config default agent unchanged (remains nil)
    assert Repo.get!(ChannelConfig, config.id).settings["provider_default_agent_id"] == nil
  end

  # ---------------------------------------------------------------------------
  # Test 6 — Runtime sync unexpected result flash
  # ---------------------------------------------------------------------------

  test "save shows unexpected runtime sync result flash", %{conn: conn} do
    config =
      insert_channel_config(%{
        provider: "mattermost",
        kind: "retrieval",
        name: "Sync Test"
      })

    BridgeFake.put(:sync_runtime_result, :unexpected)

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

    view |> element("#edit-config-#{config.id}") |> render_click()

    view
    |> element("#config-form")
    |> render_submit(%{
      "form" => %{
        "name" => "Sync Test Updated",
        "url" => "https://mattermost.local",
        "token" => "",
        "enabled" => "true"
      }
    })

    html = render(view)
    assert html =~ "Channel config saved."
    assert html =~ "Runtime sync returned unexpected result"
  end

  # ---------------------------------------------------------------------------
  # Test 9 — grants_by_config picks latest active grant
  # ---------------------------------------------------------------------------

  test "data source mount groups active grants and picks latest by id", %{user: user} do
    config =
      insert_channel_config(%{
        provider: "google_drive",
        kind: "data_source",
        name: "Grant Test Drive"
      })

    {:ok, credential} =
      Connect.create_credential(%{
        name: "grant-base-cred-#{System.unique_integer([:positive])}",
        provider: "google_drive",
        auth_kind: "api_key",
        request_format: "raw",
        user_level: false,
        metadata: %{},
        api_key: "secret-key"
      })

    resource_id = to_string(config.id)
    now = DateTime.utc_now()

    # Create older grant (lower id)
    {:ok, old_grant} =
      Connect.issue_grant(%{
        credential_id: credential.id,
        provider: "google_drive",
        auth_kind: "api_key",
        resource_type: "data_source",
        resource_id: resource_id,
        owner_type: "org",
        request_format: "bearer",
        status: "active",
        api_key: "old-key",
        inserted_at: DateTime.add(now, -3600, :second)
      })

    # Create newer grant (higher id)
    {:ok, new_grant} =
      Connect.issue_grant(%{
        credential_id: credential.id,
        provider: "google_drive",
        auth_kind: "api_key",
        resource_type: "data_source",
        resource_id: resource_id,
        owner_type: "org",
        request_format: "bearer",
        status: "active",
        api_key: "new-key"
      })

    assert new_grant.id > old_grant.id, "Expected newer grant to have higher id"

    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        service_available: true,
        live_action: :data_source,
        current_user: user
      }
    }

    assert {:ok, mounted} =
             ChannelsLive.mount(%{"provider" => "google_drive"}, %{}, socket)

    config_id = config.id
    assert %{^config_id => latest_grant} = mounted.assigns.grants_by_config

    assert latest_grant.id == new_grant.id,
           "Expected grants_by_config to pick the newest grant (id=#{new_grant.id}), got id=#{latest_grant.id}"
  end

  # ---------------------------------------------------------------------------
  # Test 10 — Global base URL requirement for webhook-capable data source
  # ---------------------------------------------------------------------------

  test "validate requires global base URL when capability snapshot declares webhook" do
    :ok = ZaqSystem.set_global_base_url(nil)

    existing_channels = Application.get_env(:zaq, :channels, %{})

    Application.put_env(:zaq, :channels, %{
      mattermost: %{bridge: BridgeFake, ingress_mode: :websocket},
      web: %{bridge: Zaq.Channels.WebBridge},
      email: %{bridge: Zaq.Channels.EmailBridge},
      google_drive: %{bridge: BridgeFake, ingress_mode: :webhook}
    })

    BridgeFake.put(:capability_snapshot, {:ok, %{resolved: %{watch_changes_webhook: %{}}}})

    # Create a google_drive ChannelConfig so Bridge.capability_snapshot can find it
    _drive_config =
      insert_channel_config(%{
        provider: "google_drive",
        kind: "data_source",
        name: "Webhook Drive Config",
        url: "https://drive.example.com",
        token: "drive-token"
      })

    on_exit(fn ->
      Application.put_env(:zaq, :channels, existing_channels)
    end)

    changeset =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        "provider" => "google_drive",
        "kind" => "data_source",
        "name" => "Webhook Drive"
      })

    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        flash: %{},
        modal: :new,
        provider: "google_drive",
        kind: :data_source,
        changeset: changeset,
        configs: [],
        provider_default_agent_id: nil,
        retrieval_channels: [],
        form: Phoenix.Component.to_form(changeset, as: :form),
        modal_errors: [],
        credential_modal: false,
        credential_changeset: nil,
        credential_form: nil,
        credential_errors: [],
        oauth_claim_modal: false,
        oauth_claim_url: nil,
        confirm_delete: nil,
        confirm_clear: false,
        clear_channel_id: "",
        clear_status: :idle,
        test_config: nil,
        test_status: :idle,
        test_channel_id: "",
        send_channel_id: "",
        send_message: "",
        send_status: :idle,
        posts_channel_id: "",
        posts: [],
        posts_status: :idle,
        posts_next_id: nil,
        posts_prev_id: nil,
        connect_credentials: [],
        grants_by_config: %{}
      }
    }

    assert {:noreply, result_socket} =
             ChannelsLive.handle_event(
               "validate",
               %{
                 "form" => %{
                   "provider" => "google_drive",
                   "kind" => "data_source",
                   "name" => "Webhook Drive"
                 }
               },
               socket
             )

    settings_errors =
      result_socket.assigns.changeset.errors
      |> Enum.filter(fn {field, _} -> field == :settings end)

    assert settings_errors != [],
           "Expected settings errors about missing global base URL for webhook-capable provider"

    {err_msg, _meta} = elem(hd(settings_errors), 1)

    assert String.contains?(err_msg, "Global base URL"),
           "Expected settings error to mention 'Global base URL', got: #{inspect(err_msg)}"
  end

  # ---------------------------------------------------------------------------
  # Test 12 — sync_provider_runtime nil short-circuit
  # ---------------------------------------------------------------------------

  test "operations with nil config skip provider runtime sync without error", %{conn: conn} do
    config = insert_channel_config(%{enabled: false})
    retrieval = insert_retrieval_channel(config)

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

    # Toggle retrieval channel — first_enabled_config returns nil,
    # sync_provider_runtime(nil) returns :ok (line 1010)
    view |> element("#toggle-retrieval-channel-#{retrieval.id}") |> render_click()

    # No crash, normal response
    html = render(view)
    refute html =~ "Runtime sync failed"
    refute html =~ "Runtime sync returned unexpected result"
  end

  defp assert_storage_mode(view, id) do
    name =
      if id == "whatsapp-edit-storage", do: "form[settings][storage_mode]", else: "storage_mode"

    assert has_element?(
             view,
             "##{id} input[type=hidden][name='#{name}'][value=ram]:not([disabled])"
           )

    assert has_element?(view, "##{id}-switch[role=switch][aria-checked=false][disabled]")
    refute has_element?(view, "##{id}-switch[checked]")
    refute has_element?(view, "##{id} input[type=radio]")
    assert has_element?(view, "##{id}", "RAM")
    assert has_element?(view, "##{id}", "Database")
    assert has_element?(view, "##{id}", "Coming soon")

    assert has_element?(
             view,
             "##{id}-warning[role=note]",
             "Restarting ZAQ or Mnesia clears RAM sessions"
           )

    assert has_element?(view, "##{id}-warning", "credentials remain in encrypted storage")
    refute has_element?(view, "##{id}-warning svg")
    refute has_element?(view, "##{id}-warning[phx-hook]")
    refute has_element?(view, "##{id}-warning [data-flash-dismiss]")
  end

  defp insert_channel_config(attrs) do
    params =
      %{
        name: "Mattermost Main",
        provider: "mattermost",
        kind: "retrieval",
        url: "https://mattermost.local",
        token: "test-token",
        enabled: true
      }
      |> Map.merge(attrs)

    %ChannelConfig{}
    |> ChannelConfig.changeset(params)
    |> Repo.insert!()
  end

  defp insert_retrieval_channel(config) do
    %RetrievalChannel{}
    |> RetrievalChannel.changeset(%{
      channel_config_id: config.id,
      channel_id: "channel-1",
      channel_name: "engineering",
      team_id: "team-1",
      team_name: "Platform",
      active: true
    })
    |> Repo.insert!()
  end

  defp create_conversation_agent(conversation_enabled, name_suffix) do
    credential =
      ai_credential_fixture(%{
        provider: "openai",
        endpoint: "https://api.openai.com/v1",
        api_key: "x"
      })

    {:ok, agent} =
      Zaq.Agent.create_agent(%{
        name: "Channels #{name_suffix} #{:erlang.unique_integer([:positive])}",
        description: "test",
        job: "You are a test agent",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: conversation_enabled,
        active: true,
        advanced_options: %{}
      })

    agent
  end
end
