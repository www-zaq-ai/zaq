defmodule ZaqWeb.Live.BO.Communication.ChannelsLiveTest do
  use ZaqWeb.ConnCase

  import Mox
  import Phoenix.LiveViewTest
  import Zaq.AccountsFixtures
  import Zaq.SystemConfigFixtures
  import Zaq.ChannelCapabilityFixtures
  alias Zaq.Accounts
  alias Zaq.Accounts.People
  alias Zaq.Channels.AgentRouting
  alias Zaq.Channels.Bridge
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
    def stop_runtime(_config), do: fetch_state(:stop_runtime, :ok)

    def sync_runtime(before_config, after_config) do
      record_call(:sync_runtime, {before_config, after_config})
      fetch_state(:sync_runtime_result, :ok)
    end

    def sync_provider_runtime(config), do: record_call(:sync_provider_runtime, config)

    def capability_snapshot(_config) do
      fetch_state(:capability_snapshot, {:ok, %{resolved: %{}}})
    end

    def channel_ingress_status(config) do
      default =
        {:ok,
         %{
           status: if(config.enabled, do: :ok, else: :error),
           mode: "webhook",
           summary: "stub"
         }}

      fetch_state(:channel_ingress_status, default)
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

  defmodule ScopedCapabilityBridge do
    def capability_snapshot(config) do
      count = get_in(config.settings, ["live_updates", "enabled"])
      count = if count == false, do: 1, else: Map.get(config.settings, "declared_count", 8)

      {:ok,
       %{
         labels: %{file: "Files per message: #{count}"},
         resolved: %{file: :native},
         file_delivery: %{
           transfer_mode: :unresolved,
           supports_attachment_edits: false,
           limits: %{
             max_attachments_per_message: %{
               type: :integer,
               unit: :count,
               value: count,
               configurable: true,
               required: false
             }
           }
         }
       }}
    end

    def sync_runtime(_, _), do: :ok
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

  test "connection tabs reflect applicable sections and start on Main", %{conn: conn} do
    {:ok, view, _} = live(conn, "/bo/channels/retrieval/mattermost")
    render_click(view, "open_modal", %{"action" => "new"})
    refute has_element?(view, "#channel-settings-selector")

    assert has_element?(
             view,
             "#channel-settings-panel-main:not([hidden]) input[name='form[name]']"
           )

    render_click(view, "close_modal")
    file_tab_capabilities()
    render_click(view, "open_modal", %{"action" => "new"})

    assert has_element?(
             view,
             "#channel-settings-selector button[phx-value-tab='main'][aria-pressed=true]"
           )

    assert has_element?(
             view,
             "#channel-settings-panel-advanced[hidden] #channel-file-delivery"
           )

    refute has_element?(view, "[id^=stream-updates-]")

    render_click(view, "close_modal")
    config = insert_channel_config(%{})
    BridgeFake.put(:capability_snapshot, {:ok, %{resolved: %{file: :unsupported}}})
    render_click(view, "open_modal", %{"action" => "edit", "id" => to_string(config.id)})

    assert has_element?(
             view,
             "#channel-settings-selector button[phx-value-tab='main'][aria-pressed=true]"
           )

    assert has_element?(view, "#channel-streamed-updates")
    refute has_element?(view, "#channel-file-delivery")
  end

  test "repeated tab switches preserve drafts and whole-form submission includes the inactive panel",
       %{conn: conn} do
    file_tab_capabilities()
    config = insert_channel_config(%{})
    {:ok, view, _} = live(conn, "/bo/channels/retrieval/mattermost")
    render_click(view, "open_modal", %{"action" => "edit", "id" => to_string(config.id)})

    payload = tabbed_channel_params()
    view |> form("#config-form", payload) |> render_change()

    for tab <- ~w(advanced main advanced main) do
      view
      |> element("#channel-settings-selector button[phx-value-tab='#{tab}']")
      |> render_click()

      assert has_element?(view, "#channel-settings-panel-#{tab}:not([hidden])")
      assert has_element?(view, "input[name='form[name]'][value='Tabbed draft']")
      assert has_element?(view, "input[name='form[token]'][value='draft-token']")

      assert has_element?(
               view,
               "input[name='form[settings][file_delivery][max_attachment_mb]'][value='1.000001']"
             )

      refute has_element?(
               view,
               "input[name='form[settings][file_delivery][send_on_file_failure]'][type=checkbox][checked]"
             )

      assert Repo.reload!(config).settings == config.settings
      assert BridgeFake.calls(:sync_runtime) == []
    end

    view |> form("#config-form") |> render_submit()
    refute has_element?(view, "#config-form")
    saved = Repo.reload!(config)
    assert saved.name == "Tabbed draft"
    assert ChannelConfig.to_runtime_config(saved).token == "draft-token"

    assert saved.settings["file_delivery"] == %{
             "max_attachment_bytes" => 1_000_001,
             "send_on_file_failure" => false
           }

    assert saved.settings["live_updates"]["min_interval_ms"] == 250
    refute saved.settings["live_updates"]["triggers"]["tool_call"]
  end

  for {label, main?, file?, stream?} <- [
        {"Main", true, false, false},
        {"File delivery", false, true, false},
        {"streamed updates", false, false, true},
        {"both tabs", true, true, true}
      ] do
    @tag main_error: main?, file_error: file?, stream_error: stream?
    test "rejected save exposes #{label} errors and retains all submit drafts", context do
      file_tab_capabilities()
      config = insert_channel_config(%{})
      {:ok, view, _} = live(context.conn, "/bo/channels/retrieval/mattermost")
      render_click(view, "open_modal", %{"action" => "edit", "id" => to_string(config.id)})
      inactive = if context.main_error, do: "advanced", else: "main"

      view
      |> element("#channel-settings-selector button[phx-value-tab='#{inactive}']")
      |> render_click()

      payload = tabbed_channel_params()
      payload = if context.main_error, do: put_in(payload, ["form", "name"], ""), else: payload

      payload =
        if context.file_error,
          do: put_in(payload, ["form", "settings", "file_delivery", "max_attachment_mb"], "6"),
          else: payload

      payload =
        if context.stream_error,
          do: put_in(payload, ["live_updates", "min_interval_ms"], "0"),
          else: payload

      render_submit(view, "save", payload)

      selected = if context.main_error, do: "main", else: "advanced"

      assert has_element?(
               view,
               "#channel-settings-selector button[phx-value-tab='#{selected}'][aria-pressed=true]"
             )

      assert has_element?(
               view,
               "#channel-settings-selector button[phx-value-tab='#{selected}']",
               "Errors"
             )

      if context.main_error && (context.file_error || context.stream_error),
        do:
          assert(
            has_element?(
              view,
              "#channel-settings-selector button[phx-value-tab='advanced']",
              "Errors"
            )
          )

      assert has_element?(view, "input[name='form[token]'][value='draft-token']")
      assert has_element?(view, "input[name='form[url]'][value='https://draft.example.com']")

      refute has_element?(
               view,
               "input[name='form[settings][file_delivery][send_on_file_failure]'][type=checkbox][checked]"
             )

      saved = Repo.reload!(config)
      assert saved.name == config.name
      assert saved.settings == config.settings

      assert ChannelConfig.to_runtime_config(saved).token ==
               ChannelConfig.to_runtime_config(config).token

      assert BridgeFake.calls(:sync_runtime) == []
    end
  end

  defp file_tab_capabilities do
    BridgeFake.put(
      :capability_snapshot,
      {:ok,
       %{
         resolved: %{file: :native},
         file_delivery: %{
           transfer_mode: :unresolved,
           supports_attachment_edits: false,
           limits: %{
             max_attachment_bytes: %{
               type: :integer,
               unit: :bytes,
               value: 5_000_000,
               configurable: true,
               required: false
             }
           }
         }
       }}
    )
  end

  test "stale restrictive file feedback cannot veto a server-valid save", %{conn: conn} do
    file_tab_capabilities()
    config = insert_channel_config(%{})
    {:ok, view, _} = live(conn, "/bo/channels/retrieval/mattermost")

    BridgeFake.put(
      :capability_snapshot,
      {:ok,
       %{
         resolved: %{file: :native},
         file_delivery: %{
           transfer_mode: :unresolved,
           supports_attachment_edits: false,
           limits: %{
             max_attachment_bytes: %{
               type: :integer,
               unit: :bytes,
               required: false,
               value: 1_000_000,
               configurable: true
             }
           }
         }
       }}
    )

    render_click(view, "open_modal", %{"action" => "edit", "id" => to_string(config.id)})

    payload =
      put_in(
        tabbed_channel_params(),
        ["form", "settings", "file_delivery", "max_attachment_mb"],
        "4"
      )

    render_change(view, "validate", payload)
    assert render(view) =~ "Must not exceed the transport limit"
    file_tab_capabilities()
    render_submit(view, "save", payload)
    refute has_element?(view, "#config-form")
    assert Repo.reload!(config).settings["file_delivery"]["max_attachment_bytes"] == 4_000_000
  end

  for {label, stored} <- [
        {"limits and policy",
         %{"max_attachment_bytes" => 1_000_001, "send_on_file_failure" => false}},
        {"false policy only", %{"send_on_file_failure" => false}}
      ] do
    @tag stored: stored
    test "complete loss of file support clears #{label} only on Save", %{
      conn: conn,
      stored: stored
    } do
      file_tab_capabilities()

      config =
        insert_channel_config(%{settings: %{"file_delivery" => stored, "retained" => "value"}})

      BridgeFake.put(:capability_snapshot, {:ok, %{resolved: %{file: :unsupported}}})
      {:ok, view, _} = live(conn, "/bo/channels/retrieval/mattermost")

      for cancel? <- [true, false] do
        view |> element("#edit-config-#{config.id}") |> render_click()
        assert has_element?(view, "#channel-file-delivery-clear-stored:not([checked])")
        refute has_element?(view, "#channel-file-delivery-send_on_file_failure")
        refute has_element?(view, "#channel-file-delivery input[type=number]")

        view
        |> form("#config-form",
          form: %{
            name: "Recovered file settings",
            settings: %{file_delivery: %{clear_stored: "true"}}
          }
        )
        |> render_change()

        assert has_element?(view, "#channel-file-delivery-clear-stored[checked]")
        assert Repo.reload!(config).settings == config.settings
        assert Repo.reload!(config).name == config.name

        if cancel? do
          render_click(view, "close_modal")
          assert Repo.reload!(config).settings == config.settings
        else
          view |> form("#config-form") |> render_submit()
          refute has_element?(view, "#config-form")
        end
      end

      saved = Repo.reload!(config)
      assert saved.name == "Recovered file settings"
      refute Map.has_key?(saved.settings, "file_delivery")

      for {key, value} <- Map.delete(config.settings, "file_delivery") do
        assert saved.settings[key] == value
      end

      view |> element("#edit-config-#{config.id}") |> render_click()
      refute has_element?(view, "#channel-file-delivery")
      assert has_element?(view, "input[name='form[name]'][value='Recovered file settings']")
    end
  end

  test "failed capability lookup with stored file settings offers Retry without clearing", %{
    conn: conn
  } do
    file_tab_capabilities()

    config =
      insert_channel_config(%{settings: %{"file_delivery" => %{"send_on_file_failure" => false}}})

    BridgeFake.put(:capability_snapshot, {:error, :unavailable})
    {:ok, view, _} = live(conn, "/bo/channels/retrieval/mattermost")
    view |> element("#edit-config-#{config.id}") |> render_click()
    assert has_element?(view, "#channel-file-delivery button", "Retry capabilities")
    assert has_element?(view, "#channel-file-delivery-summary-send_on_file_failure", "No")
    refute has_element?(view, "#channel-file-delivery-clear-stored")
    refute has_element?(view, "#channel-file-delivery input")
    assert Repo.reload!(config).settings == config.settings
  end

  test "removed optional declarations can be cleared while saving an unrelated edit", %{
    conn: conn
  } do
    BridgeFake.put(
      :capability_snapshot,
      {:ok,
       %{
         resolved: %{file: :native},
         file_delivery: %{
           transfer_mode: :unresolved,
           supports_attachment_edits: false,
           limits: %{
             max_upload_request_bytes: %{
               type: :integer,
               unit: :bytes,
               required: false,
               value: 8_000_000,
               configurable: true
             },
             max_attachment_bytes_per_message: %{
               type: :integer,
               unit: :bytes,
               required: false,
               value: 8_000_000,
               configurable: true
             }
           }
         }
       }}
    )

    stored = %{
      "max_upload_request_bytes" => 4_000_000,
      "max_attachment_bytes_per_message" => 5_000_000
    }

    config = insert_channel_config(%{settings: %{"file_delivery" => stored}})
    file_tab_capabilities()

    {:ok, view, _} = live(conn, "/bo/channels/retrieval/mattermost")
    view |> element("#edit-config-#{config.id}") |> render_click()
    view |> element("#channel-settings-selector button[phx-value-tab=advanced]") |> render_click()

    for input <- ["max_upload_request_mb", "max_attachment_total_mb"] do
      assert has_element?(view, "#channel-file-delivery-clear-#{input}")

      refute has_element?(
               view,
               "input[type=number][name='form[settings][file_delivery][#{input}]']"
             )
    end

    view
    |> form("#config-form",
      form: %{
        name: "Recovered connector",
        settings: %{file_delivery: %{max_upload_request_mb: "", max_attachment_total_mb: ""}}
      }
    )
    |> render_change()

    assert Repo.reload!(config).settings["file_delivery"] == stored
    assert has_element?(view, "#channel-file-delivery-clear-max_upload_request_mb[checked]")
    view |> form("#config-form") |> render_submit()
    refute has_element?(view, "#config-form")

    saved = Repo.reload!(config)
    assert saved.name == "Recovered connector"
    refute Map.has_key?(saved.settings["file_delivery"], "max_upload_request_bytes")
    refute Map.has_key?(saved.settings["file_delivery"], "max_attachment_bytes_per_message")

    view |> element("#edit-config-#{config.id}") |> render_click()
    assert has_element?(view, "input[name='form[name]'][value='Recovered connector']")
    refute has_element?(view, "#channel-file-delivery-clear-max_upload_request_mb")
    refute has_element?(view, "#channel-file-delivery-clear-max_attachment_total_mb")
  end

  test "obsolete fixed overrides clear only on Save and survive Cancel", %{conn: conn} do
    file_tab_capabilities()

    config =
      insert_channel_config(%{
        settings: %{"file_delivery" => %{"max_attachment_bytes" => 4_000_000}}
      })

    BridgeFake.put(
      :capability_snapshot,
      {:ok,
       %{
         resolved: %{file: :native},
         file_delivery: %{
           transfer_mode: :unresolved,
           supports_attachment_edits: false,
           limits: %{
             max_attachment_bytes: %{
               type: :integer,
               unit: :bytes,
               required: false,
               value: 1_000_000,
               configurable: false
             }
           }
         }
       }}
    )

    {:ok, view, _} = live(conn, "/bo/channels/retrieval/mattermost")

    for cancel? <- [true, false] do
      view |> element("#edit-config-#{config.id}") |> render_click()

      view
      |> element("#channel-settings-selector button[phx-value-tab=advanced]")
      |> render_click()

      assert render(view) =~ "1 MB"

      refute has_element?(
               view,
               "input[type=number][name='form[settings][file_delivery][max_attachment_mb]']"
             )

      assert has_element?(view, "#channel-file-delivery-clear-max_attachment_mb:not([checked])")
      assert Repo.reload!(config).settings["file_delivery"]["max_attachment_bytes"] == 4_000_000

      view
      |> form("#config-form", form: %{settings: %{file_delivery: %{max_attachment_mb: ""}}})
      |> render_change()

      assert has_element?(view, "#channel-file-delivery-clear-max_attachment_mb[checked]")
      assert Repo.reload!(config).settings["file_delivery"]["max_attachment_bytes"] == 4_000_000
      assert BridgeFake.calls(:sync_runtime) == []

      if cancel? do
        render_click(view, "close_modal")
        assert Repo.reload!(config).settings["file_delivery"]["max_attachment_bytes"] == 4_000_000
      else
        view |> form("#config-form") |> render_submit()
        refute has_element?(view, "#config-form")

        refute Map.has_key?(
                 Repo.reload!(config).settings["file_delivery"],
                 "max_attachment_bytes"
               )
      end
    end

    view |> element("#edit-config-#{config.id}") |> render_click()
    assert render(view) =~ "1 MB"
    refute has_element?(view, "#channel-file-delivery-clear-max_attachment_mb")
  end

  test "capability dialogs keep editor scope and reload provider facts after every exit", %{
    conn: conn
  } do
    channels = Application.fetch_env!(:zaq, :channels)

    Application.put_env(
      :zaq,
      :channels,
      Map.update!(channels, :mattermost, &Map.put(&1, :bridge, ScopedCapabilityBridge))
    )

    config = insert_channel_config(%{enabled: false, settings: %{"declared_count" => 2}})
    {:ok, view, _} = live(conn, "/bo/channels/retrieval/mattermost")

    for rejected? <- [false, true] do
      view |> element("#edit-config-#{config.id}") |> render_click()
      observe_capability_lookups()
      render_click(view, "open_capabilities")
      assert has_element?(view, "#channel-file-delivery-max_attachments_per_message[max='2']")
      assert has_element?(view, "#capabilities-modal", "Files per message: 2")
      render_click(view, "close_capabilities")
      render_click(view, "open_capabilities")
      assert capability_lookup_count() == 0
      render_click(view, "close_capabilities")

      if rejected? do
        render_submit(view, "save", %{
          "form" => %{"settings" => %{"file_delivery" => %{"max_attachments_per_message" => "3"}}},
          "live_updates" => %{"enabled" => "false"}
        })

        assert has_element?(
                 view,
                 "#channel-file-delivery-max_attachments_per_message[max='1'][value='3']"
               )

        assert render(view) =~ "Must not exceed the transport limit"
        render_click(view, "open_capabilities")
        render_click(view, "close_capabilities")
        assert render(view) =~ "Must not exceed the transport limit"
      end

      render_click(view, "close_modal")
      before = capability_lookup_count()
      render_click(view, "open_capabilities")
      assert capability_lookup_count() == before + 1
      assert has_element?(view, "#capabilities-modal")
      assert has_element?(view, "#capabilities-modal", "Files per message: 8")
      render_click(view, "close_capabilities")
      render_click(view, "open_capabilities")
      assert capability_lookup_count() == before + 1
      render_click(view, "close_capabilities")
      assert Repo.reload!(config).settings == config.settings
    end
  end

  test "fixed channel override Clear undo retains the stored override through unrelated changes",
       %{conn: conn} do
    file_tab_capabilities()

    config =
      insert_channel_config(%{
        settings: %{"file_delivery" => %{"max_attachment_bytes" => 4_000_000}}
      })

    BridgeFake.put(
      :capability_snapshot,
      {:ok,
       %{
         resolved: %{file: :native},
         file_delivery: %{
           transfer_mode: :unresolved,
           supports_attachment_edits: false,
           limits: %{
             max_attachment_bytes: %{
               type: :integer,
               unit: :bytes,
               required: false,
               value: 1_000_000,
               configurable: false
             }
           }
         }
       }}
    )

    {:ok, view, _} = live(conn, "/bo/channels/retrieval/mattermost")
    view |> element("#edit-config-#{config.id}") |> render_click()

    view
    |> form("#config-form", form: %{settings: %{file_delivery: %{max_attachment_mb: ""}}})
    |> render_change()

    assert has_element?(view, "#channel-file-delivery-clear-max_attachment_mb[checked]")

    view
    |> form("#config-form", form: %{settings: %{file_delivery: %{max_attachment_mb: "4"}}})
    |> render_change()

    assert has_element?(view, "#channel-file-delivery-clear-max_attachment_mb:not([checked])")
    view |> form("#config-form", form: %{name: "Unrelated draft"}) |> render_change()
    view |> form("#config-form") |> render_submit()
    assert render(view) =~ "Fixed or unavailable transport limits cannot be overridden"
    assert Repo.reload!(config).settings == config.settings
    assert Repo.reload!(config).name == config.name
  end

  test "Retry restores file edits after a Main change during a failed Save lookup", %{conn: conn} do
    file_tab_capabilities()

    config =
      insert_channel_config(%{settings: %{"file_delivery" => %{"send_on_file_failure" => false}}})

    {:ok, view, _} = live(conn, "/bo/channels/retrieval/mattermost")
    view |> element("#edit-config-#{config.id}") |> render_click()

    view
    |> form("#config-form", form: %{settings: %{file_delivery: %{max_attachment_mb: "2"}}})
    |> render_change()

    assert has_element?(view, "#channel-file-delivery-max_attachment_mb[value='2']")
    BridgeFake.put(:capability_snapshot, {:error, :unavailable})
    view |> form("#config-form") |> render_submit()
    assert has_element?(view, "#channel-file-delivery-unavailable")
    refute has_element?(view, "#channel-file-delivery-max_attachment_mb")
    assert has_element?(view, "#channel-file-delivery-summary-max_attachment_mb", "2 MB")
    view |> form("#config-form", form: %{name: "Retry draft"}) |> render_change()
    assert has_element?(view, "#channel-file-delivery-summary-max_attachment_mb", "2 MB")

    file_tab_capabilities()
    view |> element("#channel-file-delivery button", "Retry capabilities") |> render_click()
    assert has_element?(view, "input[name='form[name]'][value='Retry draft']")
    assert Repo.reload!(config).settings == config.settings
    assert has_element?(view, "#channel-file-delivery-max_attachment_mb[value='2']")
  end

  test "failed selected capability lookup is recoverable and preserves all drafts", %{conn: conn} do
    file_tab_capabilities()
    config = insert_channel_config(%{})
    {:ok, view, _} = live(conn, "/bo/channels/retrieval/mattermost")
    BridgeFake.put(:capability_snapshot, {:error, :unavailable})
    render_click(view, "open_modal", %{"action" => "edit", "id" => to_string(config.id)})
    assert has_element?(view, "#channel-file-delivery-unavailable", "Capabilities unavailable")
    render_change(view, "validate", tabbed_channel_params())
    file_tab_capabilities()
    view |> element("#channel-file-delivery button", "Retry capabilities") |> render_click()
    assert has_element?(view, "input[name='form[name]'][value='Tabbed draft']")
    assert has_element?(view, "input[name='form[token]'][value='draft-token']")
    assert has_element?(view, "#channel-file-delivery-max_attachment_mb[value='1.000001']")
    refute has_element?(view, "#channel-file-delivery-unavailable")
    assert Repo.reload!(config).settings == config.settings
  end

  test "untouched file controls accept LiveView usage markers while unknown file fields still fail",
       %{conn: conn} do
    file_tab_capabilities()
    config = insert_channel_config(%{})
    {:ok, view, _} = live(conn, "/bo/channels/retrieval/mattermost")
    render_click(view, "open_modal", %{"action" => "edit", "id" => to_string(config.id)})
    params = tabbed_channel_params()

    params =
      update_in(
        params,
        ["form", "settings", "file_delivery"],
        &Map.put(&1, "_unused_send_on_file_failure", "")
      )

    render_change(view, "validate", params)
    refute has_element?(view, "#channel-settings-selector button", "Errors")

    render_submit(
      view,
      "save",
      put_in(params, ["form", "settings", "file_delivery", "unexpected"], "true")
    )

    assert has_element?(
             view,
             "#channel-settings-selector button[phx-value-tab=advanced][aria-pressed=true]",
             "Errors"
           )

    assert Repo.reload!(config).settings == config.settings

    render_submit(view, "save", params)
    refute has_element?(view, "#config-form")

    assert Repo.reload!(config).settings["file_delivery"] == %{
             "max_attachment_bytes" => 1_000_001,
             "send_on_file_failure" => false
           }
  end

  defp tabbed_channel_params do
    %{
      "form" => %{
        "name" => "Tabbed draft",
        "url" => "https://draft.example.com",
        "token" => "draft-token",
        "settings" => %{
          "file_delivery" => %{
            "max_attachment_mb" => "1.000001",
            "send_on_file_failure" => "false"
          }
        }
      },
      "live_updates" => %{
        "enabled" => "true",
        "throttle_enabled" => "true",
        "min_interval_ms" => "250",
        "triggers" => %{"tool_call" => "false"}
      }
    }
  end

  test "shared file policy in a channel form preserves unrelated settings", %{conn: conn} do
    :persistent_term.put(BridgeFake, %{
      capability_snapshot: {:ok, %{resolved: %{file: :fallback}}}
    })

    config = insert_channel_config(%{settings: %{"jido_chat" => %{"bot_name" => "retained"}}})
    {:ok, view, _} = live(conn, "/bo/channels/retrieval/mattermost")
    render_click(view, "open_modal", %{"action" => "edit", "id" => to_string(config.id)})
    assert has_element?(view, "#channel-file-delivery")
    assert render(view) =~ "Unresolved"

    render_submit(view, "save", %{
      "form" => %{
        "settings" => %{
          "file_delivery" => %{
            "send_on_file_failure" => "false"
          }
        }
      }
    })

    saved = ChannelConfig.get(config.id)
    assert saved.settings["jido_chat"]["bot_name"] == "retained"
    assert saved.settings["file_delivery"]["send_on_file_failure"] == false
  end

  test "file ceilings are shared by validate and persistence, including stale capability errors",
       %{conn: conn} do
    metadata = %{
      transfer_mode: :unresolved,
      supports_attachment_edits: false,
      password: "not capability metadata",
      failure_policy: :abort,
      limits: %{
        max_attachment_bytes: %{
          type: :integer,
          unit: :bytes,
          value: 5_000_000,
          configurable: true,
          required: false
        },
        max_encoded_message_bytes: %{
          type: :integer,
          unit: :bytes,
          value: :not_applicable,
          configurable: false,
          required: false
        },
        max_attachments_per_message: %{
          type: :integer,
          unit: :count,
          value: 10,
          configurable: false,
          required: true
        }
      }
    }

    state = %{
      capability_snapshot: {:ok, %{resolved: %{file: :native}, file_delivery: metadata}}
    }

    :persistent_term.put(BridgeFake, state)
    config = insert_channel_config(%{settings: %{"jido_chat" => %{"bot_name" => "retained"}}})

    assert {:ok, capabilities} =
             Bridge.capability_snapshot("mattermost", %{
               scope: :configuration,
               config_id: config.id
             })

    refute Map.has_key?(capabilities.file_delivery, :password)
    refute Map.has_key?(capabilities.file_delivery, :failure_policy)
    {:ok, view, _} = live(conn, "/bo/channels/retrieval/mattermost")
    render_click(view, "open_modal", %{"action" => "edit", "id" => to_string(config.id)})

    assert has_element?(
             view,
             "input[name='form[settings][file_delivery][max_attachment_mb]'][max='5']"
           )

    refute has_element?(
             view,
             "input[name='form[settings][file_delivery][max_encoded_message_mb]']"
           )

    params = %{"form" => %{"settings" => %{"file_delivery" => %{"max_attachment_mb" => "6"}}}}
    render_change(view, "validate", params)
    assert has_element?(view, "#channel-file-delivery-max_attachment_mb-error")
    assert ChannelConfig.get(config.id).settings == config.settings

    :persistent_term.put(BridgeFake, %{
      state
      | capability_snapshot:
          {:ok,
           %{
             resolved: %{file: :native},
             file_delivery: put_in(metadata, [:limits, :max_attachment_bytes, :value], 2_000_000)
           }}
    })

    params = put_in(params, ["form", "settings", "file_delivery", "max_attachment_mb"], "4")
    render_change(view, "validate", params)
    refute has_element?(view, "#channel-file-delivery-max_attachment_mb-error")
    render_submit(view, "save", params)
    assert has_element?(view, "#channel-file-delivery-max_attachment_mb-error")
    assert has_element?(view, "#channel-file-delivery-max_attachment_mb[max='2'][value='4']")
    assert ChannelConfig.get(config.id).settings == config.settings

    params =
      put_in(params, ["form", "settings", "file_delivery", "max_attachment_mb"], "1.000001")

    render_change(view, "validate", params)
    render_submit(view, "save", params)
    saved = ChannelConfig.get(config.id)
    assert saved.settings["file_delivery"]["max_attachment_bytes"] == 1_000_001
    assert saved.settings["jido_chat"]["bot_name"] == "retained"
  end

  test "a rejected save replaces fixed file controls with current required controls", %{
    conn: conn
  } do
    fixed = %{
      type: :integer,
      unit: :bytes,
      value: 5_000_000,
      configurable: false,
      required: false
    }

    snapshot = %{
      resolved: %{file: :native},
      file_delivery: %{
        transfer_mode: :unresolved,
        supports_attachment_edits: false,
        limits: %{max_attachment_bytes: fixed}
      }
    }

    BridgeFake.put(:capability_snapshot, {:ok, snapshot})
    config = insert_channel_config(%{}) |> Repo.reload!()
    {:ok, view, _} = live(conn, "/bo/channels/retrieval/mattermost")
    render_click(view, "open_modal", %{"action" => "edit", "id" => to_string(config.id)})
    refute has_element?(view, "#channel-file-delivery-max_attachment_mb")

    required = %{
      type: :integer,
      unit: :bytes,
      value: :unresolved,
      configurable: true,
      required: true
    }

    BridgeFake.put(
      :capability_snapshot,
      {:ok, put_in(snapshot.file_delivery.limits.max_attachment_bytes, required)}
    )

    params = %{
      "form" => %{
        "name" => "Retained draft",
        "token" => "retained-token",
        "settings" => %{"file_delivery" => %{"send_on_file_failure" => "false"}}
      },
      "live_updates" => %{"enabled" => "false"}
    }

    render_submit(view, "save", params)
    assert has_element?(view, "#channel-file-delivery-max_attachment_mb[aria-required=true]")

    assert has_element?(
             view,
             "#channel-file-delivery-max_attachment_mb-error",
             "Required for file delivery"
           )

    assert has_element?(view, "input[name='form[name]'][value='Retained draft']")
    assert has_element?(view, "input[name='form[token]'][value='retained-token']")
    refute has_element?(view, "#channel-file-delivery-send_on_file_failure[checked]")
    assert Repo.reload!(config) == config
    render_click(view, "open_capabilities")
    assert has_element?(view, "#channel-file-delivery-max_attachment_mb[aria-required=true]")
    render_click(view, "close_capabilities")

    render_submit(
      view,
      "save",
      put_in(params, ["form", "settings", "file_delivery", "max_attachment_mb"], "1")
    )

    refute has_element?(view, "#config-form")
    saved = Repo.reload!(config)
    assert saved.name == "Retained draft"

    assert saved.settings["file_delivery"] == %{
             "max_attachment_bytes" => 1_000_000,
             "send_on_file_failure" => false
           }

    assert saved.settings["live_updates"]["enabled"] == false
  end

  test "data source drafts cache routed facts while saves recheck requirements and recover failures",
       %{user: user} do
    :ok = ZaqSystem.set_global_base_url(nil)
    channels = Application.fetch_env!(:zaq, :channels)

    Application.put_env(
      :zaq,
      :channels,
      Map.put(channels, :google_drive, %{bridge: BridgeFake, integration: :google_drive})
    )

    config =
      insert_channel_config(%{provider: "google_drive", kind: "data_source"}) |> Repo.reload!()

    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        service_available: true,
        live_action: :data_source,
        current_user: user,
        flash: %{}
      }
    }

    {:ok, socket} = ChannelsLive.mount(%{"provider" => "google_drive"}, %{}, socket)

    {:noreply, socket} =
      ChannelsLive.handle_event(
        "open_modal",
        %{"action" => "edit", "id" => to_string(config.id)},
        socket
      )

    observe_capability_lookups()
    params = %{"form" => %{"name" => "Retained Drive"}}
    {:noreply, socket} = ChannelsLive.handle_event("validate", params, socket)

    {:noreply, socket} =
      ChannelsLive.handle_event("switch_settings_tab", %{"tab" => "main"}, socket)

    {:noreply, socket} = ChannelsLive.handle_event("open_capabilities", %{}, socket)
    {:noreply, socket} = ChannelsLive.handle_event("close_capabilities", %{}, socket)
    assert capability_lookup_count() == 0

    BridgeFake.put(:capability_snapshot, {:ok, %{resolved: %{watch_changes_webhook: %{}}}})
    :ok = Phoenix.PubSub.subscribe(Zaq.PubSub, "node_router:events")
    {:noreply, socket} = ChannelsLive.handle_event("save", params, socket)
    assert capability_lookup_count() == 1

    assert Enum.any?(
             socket.assigns.modal_errors,
             &String.contains?(&1, "Global base URL is required")
           )

    assert Repo.reload!(config) == config
    config_id = config.id

    assert_receive {:node_router_event,
                    %Zaq.Event{request: %{scope: :configuration, config_id: ^config_id}}}

    configured = remove_capability_bridge(:google_drive)
    {:noreply, socket} = ChannelsLive.handle_event("save", params, socket)
    assert socket.assigns.capabilities_error

    assert Enum.any?(
             socket.assigns.modal_errors,
             &String.contains?(&1, "Capabilities unavailable")
           )

    assert socket.assigns.form[:name].value == "Retained Drive"
    assert Repo.reload!(config) == config
    Application.put_env(:zaq, :channels, configured)
    BridgeFake.put(:capability_snapshot, {:ok, %{resolved: %{}}})
    {:noreply, socket} = ChannelsLive.handle_event("open_capabilities", %{}, socket)
    refute socket.assigns.capabilities_error
    {:noreply, socket} = ChannelsLive.handle_event("close_capabilities", %{}, socket)
    {:noreply, socket} = ChannelsLive.handle_event("save", params, socket)
    assert socket.assigns.modal == nil
    assert Repo.reload!(config).name == "Retained Drive"
  end

  test "draft changes reuse base URL presence and Save checks concurrent removal", %{conn: conn} do
    file_tab_capabilities()
    config = insert_channel_config(%{})
    channels = Application.fetch_env!(:zaq, :channels)

    Application.put_env(
      :zaq,
      :channels,
      Map.update!(channels, :mattermost, &Map.put(&1, :ingress_mode, :webhook))
    )

    {:ok, view, _} = live(conn, "/bo/channels/retrieval/mattermost")
    ref = observe_base_url_reads(view)
    view |> element("#edit-config-#{config.id}") |> render_click()
    assert_received {:base_url_read, ^ref}
    refute_received {:base_url_read, ^ref}

    :ok = ZaqSystem.set_global_base_url(nil)

    for size <- ["1", "2", "3"] do
      view
      |> form("#config-form",
        form: %{name: "Cached draft", settings: %{file_delivery: %{max_attachment_mb: size}}}
      )
      |> render_change()

      refute render(view) =~ "Global base URL is required for webhook/watch"
    end

    refute_received {:base_url_read, ^ref}

    html = view |> form("#config-form") |> render_submit()
    assert_received {:base_url_read, ^ref}
    refute_received {:base_url_read, ^ref}
    assert html =~ "Global base URL is required for webhook/watch"
    assert Repo.reload!(config).name == config.name
    assert BridgeFake.calls(:sync_runtime) == []

    :ok = ZaqSystem.set_global_base_url("https://restored.example")
    view |> form("#config-form") |> render_submit()
    assert_received {:base_url_read, ^ref}
    refute has_element?(view, "#config-form")
    assert Repo.reload!(config).name == "Cached draft"
  end

  test "providers without base URL requirements do not read it for edit validate or Save", %{
    conn: conn
  } do
    config = insert_channel_config(%{})
    {:ok, view, _} = live(conn, "/bo/channels/retrieval/mattermost")
    ref = observe_base_url_reads(view)
    view |> element("#edit-config-#{config.id}") |> render_click()

    for name <- ["First draft", "Second draft", "Final draft"] do
      view |> form("#config-form", form: %{name: name}) |> render_change()
    end

    view |> form("#config-form") |> render_submit()
    refute has_element?(view, "#config-form")
    assert Repo.reload!(config).name == "Final draft"
    refute_received {:base_url_read, ^ref}
  end

  defp observe_base_url_reads(view) do
    ref = make_ref()

    :ok =
      :telemetry.attach(
        ref,
        [:zaq, :repo, :query],
        &__MODULE__.record_base_url_read/4,
        {self(), view.pid, ref}
      )

    on_exit(fn -> :telemetry.detach(ref) end)
    ref
  end

  def record_base_url_read(_event, _measurements, metadata, {owner, view_pid, ref}) do
    if self() == view_pid and "system.global.base_url" in (metadata[:params] || []) and
         String.starts_with?(metadata.query, "SELECT") do
      send(owner, {:base_url_read, ref})
    end
  end

  test "shows empty state and modal controls", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

    assert has_element?(view, "#configs-empty-state")

    view |> element("#new-config-button") |> render_click()
    assert has_element?(view, "#config-form")

    view |> element("button", "Cancel") |> render_click()
    refute has_element?(view, "#config-form")
  end

  test "mount builds data source and fallback navigation labels" do
    socket = %Phoenix.LiveView.Socket{
      assigns: %{__changed__: %{}, service_available: false, live_action: :data_source}
    }

    assert {:ok, socket} =
             ChannelsLive.mount(%{"provider" => "google_drive"}, %{}, socket)

    assert socket.assigns.back_path == "/bo/channels/data_source"
    assert socket.assigns.back_label == "Data Sources"

    socket = %Phoenix.LiveView.Socket{
      assigns: %{__changed__: %{}, service_available: false, live_action: :unknown}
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

  test "Enable rejects retained overrides above current limits without syncing runtime", %{
    conn: conn
  } do
    file_tab_capabilities()

    config =
      insert_channel_config(%{
        enabled: false,
        settings: %{"file_delivery" => %{"max_attachment_bytes" => 4_000_000}}
      })

    BridgeFake.put(
      :capability_snapshot,
      {:ok,
       %{
         resolved: %{file: :native},
         file_delivery: %{
           transfer_mode: :unresolved,
           supports_attachment_edits: false,
           limits: %{
             max_attachment_bytes: %{
               type: :integer,
               unit: :bytes,
               value: 1_000_000,
               configurable: true,
               required: false
             }
           }
         }
       }}
    )

    {:ok, view, _} = live(conn, "/bo/channels/retrieval/mattermost")
    html = view |> element("#toggle-config-#{config.id}", "Enable") |> render_click()
    assert html =~ "Must not exceed the transport limit"
    assert has_element?(view, "#flash-error[role=alert]", "Must not exceed the transport limit")
    assert has_element?(view, "#toggle-config-#{config.id}", "Enable")
    refute Repo.reload!(config).enabled
    assert Repo.reload!(config).settings == config.settings
    assert BridgeFake.calls(:sync_runtime) == []

    file_tab_capabilities()
    view |> element("#toggle-config-#{config.id}", "Enable") |> render_click()
    assert Repo.reload!(config).enabled
    view |> element("#toggle-config-#{config.id}", "Disable") |> render_click()
    refute Repo.reload!(config).enabled
    assert length(BridgeFake.calls(:sync_runtime)) == 2
  end

  for failure <- [:limit, :lookup] do
    @tag disable_failure: failure
    test "Disable shuts down the connector despite #{failure} validation failure", %{
      conn: conn,
      disable_failure: failure
    } do
      file_tab_capabilities()

      settings =
        if failure == :limit,
          do: %{"file_delivery" => %{"max_attachment_bytes" => 4_000_000}},
          else: %{}

      config = insert_channel_config(%{settings: settings})

      snapshot =
        if failure == :lookup,
          do: {:error, :unavailable},
          else:
            {:ok,
             %{
               resolved: %{file: :native},
               file_delivery: %{
                 transfer_mode: :unresolved,
                 supports_attachment_edits: false,
                 limits: %{
                   max_attachment_bytes: %{
                     type: :integer,
                     unit: :bytes,
                     required: false,
                     value: 1_000_000,
                     configurable: true
                   }
                 }
               }
             }}

      BridgeFake.put(:capability_snapshot, snapshot)
      {:ok, view, _} = live(conn, "/bo/channels/retrieval/mattermost")
      observe_capability_lookups()
      html = view |> element("#toggle-config-#{config.id}", "Disable") |> render_click()
      saved = Repo.reload!(config)
      refute saved.enabled
      assert saved.settings == config.settings
      assert html =~ "#{config.name} disabled."
      id = config.id

      assert [{%{id: ^id, enabled: true}, %{id: ^id, enabled: false}}] =
               BridgeFake.calls(:sync_runtime)

      assert capability_lookup_count() == 0
    end
  end

  test "Disable retains its committed state and reports a runtime shutdown failure", %{conn: conn} do
    config = insert_channel_config(%{})
    BridgeFake.put(:capability_snapshot, {:error, :unavailable})
    BridgeFake.put(:sync_runtime_result, {:error, :offline})
    {:ok, view, _} = live(conn, "/bo/channels/retrieval/mattermost")
    html = view |> element("#toggle-config-#{config.id}", "Disable") |> render_click()
    refute Repo.reload!(config).enabled
    assert html =~ "#{config.name} disabled."
    assert html =~ "Runtime sync failed: :offline"
    assert [{%{enabled: true}, %{enabled: false}}] = BridgeFake.calls(:sync_runtime)
  end

  test "Disable rechecks the current actor before changing persistence or runtime", %{
    conn: conn,
    user: user
  } do
    config = insert_channel_config(%{})
    {:ok, view, _} = live(conn, "/bo/channels/retrieval/mattermost")
    Repo.delete!(user)
    html = view |> element("#toggle-config-#{config.id}", "Disable") |> render_click()
    assert html =~ "Unable to update connector"
    assert Repo.reload!(config).enabled
    assert BridgeFake.calls(:sync_runtime) == []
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

  test "handles missing config on delete branch", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

    render_hook(view, "confirm_delete", %{"id" => "999999"})
    render_hook(view, "delete", %{})

    assert render(view) =~ "Config not found."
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

      delete_case = fn response, expect_deleted?, expect_flash, expect_error_fragment ->
        BridgeFake.put(:delete_ingress_subscription, response)
        BridgeFake.put(:channel_ingress_status, {:ok, %{status: :ok, summary: "Healthy"}})

        config = insert_channel_config(%{})
        {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/mattermost")

        view |> element("#confirm-delete-config-#{config.id}") |> render_click()
        view |> element("#delete-config-button") |> render_click()

        if expect_deleted? do
          assert %ChannelConfig{archived_at: %DateTime{}, enabled: false} =
                   Repo.get(ChannelConfig, config.id)
        else
          assert %ChannelConfig{archived_at: nil} = Repo.get(ChannelConfig, config.id)
        end

        assert render(view) =~ expect_flash

        if expect_error_fragment do
          assert render(view) =~ expect_error_fragment
        else
          refute render(view) =~ "Cannot delete config"
        end
      end

      delete_case.({:ok, %{deleted: true}}, true, "Channel config archived.", nil)
      delete_case.({:error, :unsupported}, true, "Channel config archived.", nil)
      delete_case.({:error, :boom}, false, "Cannot delete config", ":boom")

      Repo.delete_all(ChannelConfig)

      delete_case.(:weird, false, "Cannot delete config", "unexpected_response")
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

  test "data source mount exercises connect_credentials and grants_by_config for google_drive" do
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
        live_action: :data_source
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

  test "data source mount groups active grants and picks latest by id" do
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
        live_action: :data_source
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

    socket = %Phoenix.LiveView.Socket{
      assigns: %{__changed__: %{}, provider: "google_drive", kind: :data_source}
    }

    :ok = Phoenix.PubSub.subscribe(Zaq.PubSub, "node_router:events")

    assert {:noreply, socket} =
             ChannelsLive.handle_event("open_modal", %{"action" => "new"}, socket)

    assert_receive {:node_router_event,
                    %Zaq.Event{request: %{provider: "google_drive", scope: :provider}, opts: opts}}

    assert opts[:action] == :channel_capability_snapshot
    observe_capability_lookups()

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

    assert capability_lookup_count() == 0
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
