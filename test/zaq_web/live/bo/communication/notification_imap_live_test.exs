defmodule ZaqWeb.Live.BO.Communication.NotificationImapLiveTest do
  use ZaqWeb.ConnCase

  import Mox
  import Phoenix.LiveViewTest
  import Zaq.ChannelCapabilityFixtures
  import Zaq.AccountsFixtures
  import ZaqWeb.RoutingRulesHelpers

  test "capability failures retry on open and recovered snapshots stay cached", %{conn: conn} do
    channels = remove_capability_bridge(:email)
    observe_capability_lookups()
    {:ok, view, _} = live(conn, "/bo/channels/retrieval/email/imap")
    assert capability_lookup_count() == 2

    view |> element("[data-testid='channel-capabilities-trigger']") |> render_click()
    assert has_element?(view, "#capabilities-modal", "Capabilities unavailable")
    assert capability_lookup_count() == 3
    view |> element("[data-testid='channel-capabilities-close']") |> render_click()
    refute has_element?(view, "#capabilities-modal")

    Application.put_env(:zaq, :channels, channels)
    view |> element("[data-testid='channel-capabilities-trigger']") |> render_click()
    assert has_element?(view, "#capabilities-modal li", "Mode: imap_idle")
    refute has_element?(view, "#capabilities-modal", "Capabilities unavailable")
    assert capability_lookup_count() == 4

    view |> element("[data-testid='channel-capabilities-close']") |> render_click()
    view |> element("[data-testid='channel-capabilities-trigger']") |> render_click()
    assert has_element?(view, "#capabilities-modal li", "Mode: imap_idle")
    assert capability_lookup_count() == 4
  end

  import Zaq.SystemConfigFixtures

  alias Zaq.Accounts
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Engine.IncomingMessageRouting
  alias Zaq.Repo

  defmodule RouterStubOk do
    def list_mailboxes("email:imap", _config), do: {:ok, ["INBOX", "Support", "Sales"]}
    def sync_provider_runtime(%{provider: "email:imap"}), do: :ok
  end

  defmodule RouterStubSlow do
    def list_mailboxes("email:imap", _config) do
      Process.sleep(120)
      {:ok, ["INBOX", "Support"]}
    end

    def sync_provider_runtime(%{provider: "email:imap"}), do: :ok
  end

  defmodule RouterStubError do
    def list_mailboxes("email:imap", _config), do: {:error, :auth_failed}
    def sync_provider_runtime(%{provider: "email:imap"}), do: :ok
  end

  defmodule RouterStubConnectError do
    def list_mailboxes("email:imap", _config), do: {:error, {:connect_failed, :econnrefused}}
    def sync_provider_runtime(%{provider: "email:imap"}), do: :ok
  end

  defmodule RouterStubListError do
    def list_mailboxes("email:imap", _config), do: {:error, {:list_mailboxes_failed, :timeout}}
    def sync_provider_runtime(%{provider: "email:imap"}), do: :ok
  end

  defmodule RouterStubRaise do
    def list_mailboxes("email:imap", _config), do: raise("boom")
    def sync_provider_runtime(%{provider: "email:imap"}), do: :ok
  end

  defmodule RouterStubExit do
    def list_mailboxes("email:imap", _config), do: exit(:killed)
    def sync_provider_runtime(%{provider: "email:imap"}), do: :ok
  end

  defmodule RouterStubSyncError do
    def list_mailboxes("email:imap", _config), do: {:ok, ["INBOX"]}
    def sync_provider_runtime(%{provider: "email:imap"}), do: {:error, :sync_failed}
  end

  defmodule RouterStubSyncNil do
    def list_mailboxes("email:imap", _config), do: {:ok, ["INBOX"]}
    def sync_provider_runtime(%{provider: "email:imap"}), do: nil
  end

  defmodule NodeRouterDispatchStub do
    def dispatch(%Zaq.Event{request: %{module: module, function: function, args: args}} = event) do
      %{event | response: apply(module, function, args)}
    end

    def dispatch(%Zaq.Event{next_hop: %{destination: destination}} = event)
        when destination != :channels do
      Zaq.NodeRouter.dispatch(event)
    end

    def dispatch(%Zaq.Event{opts: opts} = event) do
      if Keyword.get(opts, :action) != :email_connector_settings do
        if pid = Process.whereis(:notification_imap_dispatch_observer) do
          send(pid, {:notification_imap_dispatch_called, event})
        end
      end

      response =
        case Keyword.get(opts, :action) do
          :sync_provider_runtime ->
            :ok

          :list_mailboxes ->
            {:ok, ["INBOX", "Support", "Sales"]}
        end

      %{event | response: response}
    end

    def call(_role, _mod, _fun, _args), do: {:error, :unexpected_call_path}
  end

  defmodule StatusSaveErrorDispatchStub do
    def dispatch(%Zaq.Event{opts: opts, request: %{op: :save}} = event) do
      if Keyword.get(opts, :action) == :email_connector_settings do
        %{event | response: {:error, :engine_unavailable}}
      else
        NodeRouterDispatchStub.dispatch(event)
      end
    end

    def dispatch(event), do: NodeRouterDispatchStub.dispatch(event)
  end

  setup :verify_on_exit!

  setup %{conn: conn} do
    original_node_router = Application.get_env(:zaq, :notification_imap_node_router_module)

    Application.put_env(:zaq, :notification_imap_node_router_module, NodeRouterDispatchStub)

    on_exit(fn ->
      if is_nil(original_node_router) do
        Application.delete_env(:zaq, :notification_imap_node_router_module)
      else
        Application.put_env(:zaq, :notification_imap_node_router_module, original_node_router)
      end
    end)

    user = user_fixture(%{username: "testadmin", role: role_fixture(%{name: "admin"})})
    {:ok, user} = Accounts.change_password(user, %{password: "StrongPass1!"})

    conn = init_test_session(conn, %{user_id: user.id})
    stub(Zaq.NodeRouterMock, :find_node, fn _supervisor -> :channels@localhost end)

    %{conn: conn, user: user}
  end

  test "mounts IMAP form", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/email/imap")

    assert has_element?(view, "#imap-config-form")
    assert has_element?(view, "#imap-selected-mailboxes")
    assert has_element?(view, "button[phx-click='activate']")
  end

  test "multiple IMAP accounts require explicit connector selection", %{conn: conn} do
    insert_smtp_enabled()
    first = insert_imap_channel(%{name: "First inbox", url: "first.example.com"})

    second =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        name: "Second inbox",
        provider: "email:imap",
        kind: "retrieval",
        url: "second.example.com",
        token: "imap-secret",
        enabled: false,
        settings: %{
          "imap" => %{"username" => "second@example.com", "selected_mailboxes" => ["INBOX"]}
        }
      })
      |> Repo.insert!()

    {:ok, view, _} = live(conn, ~p"/bo/channels/retrieval/email/imap")
    refute has_element?(view, "#imap-config-form")
    assert has_element?(view, "#imap-connector-#{first.id}")

    view
    |> element("#imap-connector-#{second.id} [phx-click='select_connector']")
    |> render_click()

    assert has_element?(
             view,
             "#imap-config-form input[name='imap_config[url]'][value='second.example.com']"
           )
  end

  test "unknown connector selection retains the current connector", %{conn: conn} do
    channel = insert_imap_channel(%{url: "current.example.com"})
    {:ok, view, _} = live(conn, ~p"/bo/channels/retrieval/email/imap")

    render_hook(view, "select_connector", %{"id" => "nonexistent"})

    assert render(view) =~ "Connector not found."

    assert has_element?(
             view,
             "#imap-config-form input[name='imap_config[url]'][value='current.example.com']"
           )

    assert Repo.get!(ChannelConfig, channel.id).url == "current.example.com"
  end

  test "a stale routing save reports a conflict without affecting saved IMAP settings", %{
    conn: conn
  } do
    agent = create_conversation_agent(true, "imap-routing-denied")

    channel =
      insert_imap_channel(%{
        settings: %{
          "imap" => %{"username" => "zaq@example.com", "selected_mailboxes" => ["INBOX"]}
        }
      })

    {:ok, view, _} = live(conn, ~p"/bo/channels/retrieval/email/imap")

    render_hook(view, "save", %{
      "imap_config" => %{
        "url" => "saved.example.com",
        "username" => "zaq@example.com",
        "password" => "secret",
        "selected_mailboxes" => ["INBOX"]
      }
    })

    scope = %{channel_config_id: channel.id}
    editor = routing_editor(view, "imap-connector-routing-#{channel.id}")
    add_always(editor, agent.id)
    assert {:ok, other_rule} = IncomingMessageRouting.upsert_rule(scope, %{routing_mode: :none})
    assert render_click(editor, "save_rules") =~ "These rules changed since you opened them"

    assert Repo.get!(ChannelConfig, channel.id).url == "saved.example.com"
    assert IncomingMessageRouting.list_rules(scope) == [other_rule]
    assert has_element?(view, "#save-status-ok")
  end

  test "activate reports status save errors and leaves connector disabled", %{conn: conn} do
    previous = Application.get_env(:zaq, :notification_imap_node_router_module)
    Application.put_env(:zaq, :notification_imap_node_router_module, StatusSaveErrorDispatchStub)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:zaq, :notification_imap_node_router_module, previous),
        else: Application.delete_env(:zaq, :notification_imap_node_router_module)
    end)

    channel =
      insert_imap_channel(%{
        url: "imap.example.com",
        settings: %{
          "imap" => %{"username" => "zaq@example.com", "selected_mailboxes" => ["INBOX"]}
        }
      })

    {:ok, view, _} = live(conn, ~p"/bo/channels/retrieval/email/imap")
    view |> element("button[phx-click='activate']") |> render_click()

    refute Repo.get!(ChannelConfig, channel.id).enabled
    assert render(view) =~ "Failed to update IMAP status."
    assert has_element?(view, "#save-status-error")
  end

  test "routing read failure renders mailbox routing fallback without changing stored rule", %{
    conn: conn
  } do
    agent = create_conversation_agent(true, "imap-routing-read")

    channel =
      insert_imap_channel(%{
        settings: %{
          "imap" => %{"username" => "zaq@example.com", "selected_mailboxes" => ["INBOX"]}
        }
      })

    assert {:ok, _rule} =
             IncomingMessageRouting.upsert_rule(
               %{channel_config_id: channel.id, topic_id: "INBOX"},
               %{routing_mode: :agent, configured_agent_id: agent.id}
             )

    {:ok, view, _} = live(conn, ~p"/bo/channels/retrieval/email/imap")

    assert has_element?(view, "#imap-config-form")

    channel
    |> Ecto.Changeset.change(archived_at: DateTime.utc_now() |> DateTime.truncate(:second))
    |> Repo.update!()

    routing_editor(view, mailbox_routing_id(channel, "INBOX"))
    assert render(view) =~ "Could not load routing rules for this scope."
    refute render(view) =~ "Save rules"

    assert IncomingMessageRouting.get_rule(%{channel_config_id: channel.id, topic_id: "INBOX"}).configured_agent_id ==
             agent.id
  end

  test "partial save payload preserves existing routing defaults", %{conn: conn} do
    agent = create_conversation_agent(true, "imap-partial-save")

    channel =
      insert_imap_channel(%{
        settings: %{
          "imap" => %{"username" => "zaq@example.com", "selected_mailboxes" => ["INBOX"]}
        }
      })

    assert {:ok, _rule} =
             IncomingMessageRouting.upsert_rule(
               %{channel_config_id: channel.id},
               %{routing_mode: :agent, configured_agent_id: agent.id}
             )

    assert {:ok, _rule} =
             IncomingMessageRouting.upsert_rule(
               %{channel_config_id: channel.id, topic_id: "INBOX"},
               %{routing_mode: :agent, configured_agent_id: agent.id}
             )

    {:ok, view, _} = live(conn, ~p"/bo/channels/retrieval/email/imap")

    render_hook(view, "save", %{
      "imap_config" => %{
        "url" => "partial.example.com",
        "username" => "zaq@example.com",
        "password" => "secret",
        "selected_mailboxes" => ["INBOX"]
      }
    })

    assert has_element?(view, "#save-status-ok")

    assert IncomingMessageRouting.get_rule(%{channel_config_id: channel.id}).configured_agent_id ==
             agent.id

    assert IncomingMessageRouting.get_rule(%{channel_config_id: channel.id, topic_id: "INBOX"}).configured_agent_id ==
             agent.id
  end

  test "selected IMAP inbox persists an explicit SMTP reply connector", %{conn: conn} do
    insert_smtp_enabled()
    smtp = ChannelConfig.get_by_provider("email:smtp")
    imap = insert_imap_channel(%{name: "Shared inbox", enabled: true})
    {:ok, view, _} = live(conn, ~p"/bo/channels/retrieval/email/imap")

    assert has_element?(view, "#imap-reply-smtp-select option[value='#{smtp.id}']")

    view
    |> element("#imap-config-form")
    |> render_submit(%{
      "imap_config" => %{
        "url" => "imap.example.com",
        "username" => "zaq@example.com",
        "password" => "imap-secret",
        "selected_mailboxes" => ["INBOX"],
        "smtp_config_id" => to_string(smtp.id)
      }
    })

    assert Repo.get!(ChannelConfig, imap.id).settings["imap"]["smtp_config_id"] == smtp.id

    view
    |> element("#imap-config-form")
    |> render_submit(%{
      "imap_config" => %{
        "url" => "imap.example.com",
        "username" => "zaq@example.com",
        "password" => "imap-secret",
        "selected_mailboxes" => ["INBOX"],
        "smtp_config_id" => to_string(imap.id)
      }
    })

    assert Repo.get!(ChannelConfig, imap.id).settings["imap"]["smtp_config_id"] == smtp.id
    assert render(view) =~ "invalid_smtp_connector"
  end

  test "routing controls require a saved IMAP connector", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/email/imap")
    assert render(view) =~ "Save the connector before configuring its routing rules."
    refute has_element?(view, "#imap-mailbox-routing")

    channel = insert_imap_channel(%{settings: %{"imap" => %{"selected_mailboxes" => ["INBOX"]}}})
    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/email/imap")
    assert has_element?(view, "#imap-connector-routing-#{channel.id}", "0 rules")
    assert has_element?(view, "##{mailbox_routing_id(channel, "INBOX")}", "0 rules")
  end

  test "agent routing options exclude conversation-disabled agents", %{conn: conn} do
    enabled_agent = create_conversation_agent(true, "imap-enabled")
    disabled_agent = create_conversation_agent(false, "imap-disabled")
    channel = insert_imap_channel(%{})
    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/email/imap")
    editor = routing_editor(view, "imap-connector-routing-#{channel.id}")
    html = render_click(editor, "new_rule")
    assert html =~ enabled_agent.name
    refute html =~ disabled_agent.name
  end

  test "mailbox assignment controls track selected mailboxes only", %{conn: conn} do
    channel = insert_imap_channel(%{settings: %{"imap" => %{"selected_mailboxes" => ["INBOX"]}}})
    Application.put_env(:zaq, :notification_imap_router_module, RouterStubOk)

    on_exit(fn ->
      Application.delete_env(:zaq, :notification_imap_router_module)
    end)

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/email/imap")

    view
    |> element("#imap-config-form")
    |> render_change(%{
      "imap_config" => %{
        "url" => "imap.example.com",
        "username" => "zaq@example.com",
        "password" => "secret",
        "selected_mailboxes" => ["INBOX"]
      }
    })

    view |> element("#load-imap-mailboxes") |> render_click()

    assert_eventually(fn ->
      has_element?(view, "#imap-selected-mailboxes option[value='Support']")
    end)

    assert has_element?(view, "##{mailbox_routing_id(channel, "INBOX")}")
    refute has_element?(view, "##{mailbox_routing_id(channel, "Support")}")

    view
    |> element("#imap-config-form")
    |> render_change(%{
      "imap_config" => %{
        "url" => "imap.example.com",
        "username" => "zaq@example.com",
        "password" => "secret",
        "selected_mailboxes" => ["INBOX", "Support"]
      }
    })

    refute has_element?(view, "##{mailbox_routing_id(channel, "Support")}")

    view
    |> element("#imap-config-form")
    |> render_change(%{
      "imap_config" => %{
        "url" => "imap.example.com",
        "username" => "zaq@example.com",
        "password" => "secret",
        "selected_mailboxes" => ["INBOX"]
      }
    })

    refute has_element?(view, "##{mailbox_routing_id(channel, "Support")}")
  end

  test "save persists IMAP provider configuration", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/email/imap")

    view
    |> element("#imap-config-form")
    |> render_submit(%{
      "imap_config" => %{
        "enabled" => "false",
        "url" => "imap.example.com",
        "port" => "993",
        "ssl_depth" => "3",
        "ssl" => "true",
        "username" => "zaq@example.com",
        "password" => "secret",
        "selected_mailboxes" => ["INBOX", "Support"],
        "mark_as_read" => "true",
        "poll_interval" => "30000",
        "idle_timeout" => "1500000"
      }
    })

    channel = ChannelConfig.get_any_by_provider("email:imap")
    assert channel
    assert channel.url == "imap.example.com"
    assert channel.settings["imap"]["username"] == "zaq@example.com"
    assert channel.settings["imap"]["ssl_depth"] == 3
    assert channel.settings["imap"]["selected_mailboxes"] == ["INBOX", "Support"]
    assert has_element?(view, "#save-status-ok")

    {:ok, reloaded_view, _html} = live(conn, ~p"/bo/channels/retrieval/email/imap")

    assert has_element?(
             reloaded_view,
             "#imap-config-form input[name='imap_config[username]'][value='zaq@example.com']"
           )
  end

  test "Add Config creates and selects a distinct named IMAP connector", %{conn: conn} do
    original = insert_imap_channel(%{name: "Original IMAP", enabled: false})
    original = Repo.get!(ChannelConfig, original.id)
    {:ok, view, _} = live(conn, ~p"/bo/channels/retrieval/email/imap")
    view |> element("#new-imap-config") |> render_click()

    view
    |> element("#imap-config-form")
    |> render_submit(%{
      "imap_config" => %{
        "connector_name" => "Second IMAP",
        "url" => "second.example.com",
        "port" => "993",
        "username" => "second@example.com",
        "password" => "test-secret"
      }
    })

    assert has_element?(view, "#save-status-ok")
    second = Repo.get_by!(ChannelConfig, name: "Second IMAP")
    assert second.id != original.id
    assert Repo.get!(ChannelConfig, original.id) == original

    view
    |> element("#imap-config-form")
    |> render_submit(%{"imap_config" => %{"url" => "edited.example.com"}})

    assert Repo.get!(ChannelConfig, second.id).url == "edited.example.com"
    assert length(ChannelConfig.list_by_provider("email:imap")) == 2
  end

  test "save accepts blank optional username and parses positive strings", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/email/imap")

    view
    |> element("#imap-config-form")
    |> render_submit(%{
      "imap_config" => %{
        "enabled" => "false",
        "url" => "imap.example.com",
        "port" => "1143",
        "ssl_depth" => "2",
        "ssl" => "false",
        "username" => "",
        "password" => "secret",
        "selected_mailboxes" => ["INBOX"],
        "mark_as_read" => "false",
        "poll_interval" => "45000",
        "idle_timeout" => "900000"
      }
    })

    channel = ChannelConfig.get_any_by_provider("email:imap")
    assert channel.url == "imap.example.com"
    assert channel.settings["imap"]["username"] == nil
    assert channel.settings["imap"]["port"] == 1143
    assert channel.settings["imap"]["ssl_depth"] == 2
    assert channel.settings["imap"]["poll_interval"] == 45_000
    assert channel.settings["imap"]["idle_timeout"] == 900_000
  end

  test "mount renders persisted mailbox NONE routing and parses persisted numeric strings", %{
    conn: conn
  } do
    channel =
      insert_imap_channel(%{
        settings: %{
          "imap" => %{
            "username" => "zaq@example.com",
            "port" => "1143",
            "ssl_depth" => "2",
            "poll_interval" => "45000",
            "idle_timeout" => "900000",
            "selected_mailboxes" => ["INBOX"]
          }
        }
      })

    IncomingMessageRouting.upsert_rule(
      %{channel_config_id: channel.id, topic_id: "INBOX"},
      %{routing_mode: :none}
    )

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/email/imap")

    assert has_element?(view, "#imap-config-form input[name='imap_config[port]'][value='1143']")
    assert has_element?(view, "#imap-config-form input[name='imap_config[ssl_depth]'][value='2']")

    assert has_element?(
             view,
             "#imap-config-form input[name='imap_config[poll_interval]'][value='45000']"
           )

    assert has_element?(
             view,
             "#imap-config-form input[name='imap_config[idle_timeout]'][value='900000']"
           )

    id = mailbox_routing_id(channel, "INBOX")
    assert has_element?(view, "##{id}", "1 rule")
    routing_editor(view, id)
    assert render(view) =~ "Default eligibility → None"
  end

  test "mailbox routing remains exact when IMAP saves with stale routing params and invalid stored settings",
       %{conn: conn} do
    insert_smtp_enabled()
    enabled_agent = create_conversation_agent(true, "imap-save-enabled")
    disabled_agent = create_conversation_agent(false, "imap-save-disabled")

    channel =
      insert_imap_channel(%{
        token: "bogus-encrypted-token",
        settings: %{
          "imap" => %{
            "username" => "zaq@example.com",
            "port" => "bad",
            "ssl_depth" => "bad",
            "poll_interval" => "bad",
            "idle_timeout" => "bad",
            "selected_mailboxes" => ["INBOX"]
          }
        }
      })

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/email/imap")

    assert has_element?(view, "#imap-config-form input[name='imap_config[port]'][value='993']")

    view
    |> element("#imap-config-form")
    |> render_submit(%{
      "imap_config" => %{
        "enabled" => "false",
        "url" => "imap.example.com",
        "port" => "993",
        "ssl_depth" => "3",
        "ssl" => "true",
        "username" => "zaq@example.com",
        "password" => "secret",
        "provider_default_agent_id" => to_string(disabled_agent.id),
        "mailbox_agent_ids" => %{
          "" => to_string(disabled_agent.id),
          "INBOX" => to_string(enabled_agent.id),
          "Support" => "bad"
        },
        "selected_mailboxes" => ["INBOX"],
        "mark_as_read" => "true",
        "poll_interval" => "30000",
        "idle_timeout" => "1500000"
      }
    })

    updated = Repo.get!(ChannelConfig, channel.id)
    assert IncomingMessageRouting.list_rules(%{channel_config_id: updated.id}) == []

    assert IncomingMessageRouting.list_rules(%{channel_config_id: updated.id, topic_id: "INBOX"}) ==
             []

    refute has_element?(view, "##{mailbox_routing_id(channel, "Support")}")

    editor = routing_editor(view, mailbox_routing_id(channel, "INBOX"))
    add_always(editor, enabled_agent.id)
    render_click(editor, "save_rules")

    assert %{routing_mode: :agent, configured_agent_id: configured_agent_id} =
             IncomingMessageRouting.get_rule(%{channel_config_id: updated.id, topic_id: "INBOX"})

    assert configured_agent_id == enabled_agent.id
    assert get_in(updated.settings, ["imap", "agent_routing"]) == nil
  end

  test "save ignores malformed mailbox params and leaves connector routing to its modal", %{
    conn: conn
  } do
    enabled_agent = create_conversation_agent(true, "imap-default-enabled")

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/email/imap")

    view
    |> element("#imap-config-form")
    |> render_submit(%{
      "imap_config" => %{
        "enabled" => "false",
        "url" => "imap.example.com",
        "port" => "993",
        "ssl_depth" => "3",
        "ssl" => "true",
        "username" => "zaq@example.com",
        "password" => "secret",
        "provider_default_agent_id" => to_string(enabled_agent.id),
        "mailbox_agent_ids" => "bad",
        "selected_mailboxes" => ["INBOX"],
        "mark_as_read" => "true",
        "poll_interval" => "30000",
        "idle_timeout" => "1500000"
      }
    })

    channel = ChannelConfig.get_any_by_provider("email:imap")
    scope = %{channel_config_id: channel.id}
    assert IncomingMessageRouting.list_rules(scope) == []
    editor = routing_editor(view, "imap-connector-routing-#{channel.id}")
    add_always(editor, enabled_agent.id)
    render_click(editor, "save_rules")

    assert [%{routing_mode: :agent, configured_agent_id: agent_id}] =
             IncomingMessageRouting.list_rules(scope)

    assert agent_id == enabled_agent.id

    assert IncomingMessageRouting.get_rule(%{channel_config_id: channel.id, topic_id: "INBOX"}) ==
             nil

    assert get_in(channel.settings, ["imap", "agent_routing"]) == nil
  end

  test "routing saves independent None and agent rules for persisted mailboxes", %{conn: conn} do
    enabled_agent = create_conversation_agent(true, "imap-mailbox-none-enabled")

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/email/imap")

    view
    |> element("#imap-config-form")
    |> render_submit(%{
      "imap_config" => %{
        "enabled" => "false",
        "url" => "imap.example.com",
        "port" => "993",
        "ssl_depth" => "3",
        "ssl" => "true",
        "username" => "zaq@example.com",
        "password" => "secret",
        "mailbox_agent_ids" => %{
          "" => to_string(enabled_agent.id),
          "INBOX" => "__none__",
          "Support" => to_string(enabled_agent.id)
        },
        "selected_mailboxes" => ["INBOX", "Support"],
        "mark_as_read" => "true",
        "poll_interval" => "30000",
        "idle_timeout" => "1500000"
      }
    })

    channel = ChannelConfig.get_any_by_provider("email:imap")

    assert has_element?(view, "#save-status-ok")
    assert IncomingMessageRouting.get_rule(%{channel_config_id: channel.id}) == nil

    for {mailbox, destination} <- [{"INBOX", :none}, {"Support", enabled_agent.id}] do
      editor = routing_editor(view, mailbox_routing_id(channel, mailbox))
      add_always(editor, destination)
      render_click(editor, "save_rules")
      render_click(editor, "close_rules")
    end

    assert %{routing_mode: :none, configured_agent_id: nil} =
             IncomingMessageRouting.get_rule(%{
               channel_config_id: channel.id,
               topic_id: "INBOX"
             })

    assert %{routing_mode: :agent, configured_agent_id: configured_agent_id} =
             IncomingMessageRouting.get_rule(%{
               channel_config_id: channel.id,
               topic_id: "Support"
             })

    assert configured_agent_id == enabled_agent.id
  end

  defp mailbox_routing_id(channel, mailbox) do
    "imap-mailbox-routing-#{channel.id}-#{Base.url_encode64(mailbox, padding: false)}"
  end

  # Unreachable missed lines from the current public LiveView contract:
  # - 116 and 147 require persist_imap_config/2 to return {:error, reason} where reason is not
  #   an %Ecto.Changeset{}.
  # - 295 and 301 are defensive private clauses after normalization already guarantees sanitized
  #   mailbox choices.
  # - 343 requires mailbox rule persistence to fail after choice validation without an injectable
  #   seam.
  # - 509 requires decrypt_token/1 to receive an encrypted-looking invalid token, but corrupt DB
  #   values normalize to nil before that function sees them.

  test "handle_info formats generic binary and atom reasons", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/email/imap")

    send(view.pid, {:load_mailboxes_result, %{}, ["INBOX"], {:error, "plain failure"}})
    assert_eventually(fn -> render(view) =~ "plain failure" end)

    send(view.pid, {:load_mailboxes_result, %{}, ["INBOX"], {:error, :plain_atom}})
    assert_eventually(fn -> render(view) =~ "plain_atom" end)
  end

  test "load mailboxes updates multiselect options", %{conn: conn} do
    Application.put_env(:zaq, :notification_imap_router_module, RouterStubOk)

    on_exit(fn ->
      Application.delete_env(:zaq, :notification_imap_router_module)
    end)

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/email/imap")

    view
    |> element("#imap-config-form")
    |> render_change(%{
      "imap_config" => %{
        "url" => "imap.example.com",
        "username" => "zaq@example.com",
        "password" => "secret",
        "selected_mailboxes" => ["INBOX"]
      }
    })

    view |> element("#load-imap-mailboxes") |> render_click()

    assert_eventually(fn ->
      has_element?(view, "#imap-mailboxes-status-ok", "Mailboxes loaded")
    end)

    assert_eventually(fn ->
      has_element?(view, "#imap-selected-mailboxes option[value='Support']")
    end)
  end

  test "load mailboxes uses NodeRouter dispatch when channels module is default API", %{
    conn: conn
  } do
    previous_router = Application.get_env(:zaq, :notification_imap_router_module)
    previous_node_router = Application.get_env(:zaq, :notification_imap_node_router_module)

    Application.delete_env(:zaq, :notification_imap_router_module)
    Application.put_env(:zaq, :notification_imap_node_router_module, NodeRouterDispatchStub)
    Process.register(self(), :notification_imap_dispatch_observer)

    on_exit(fn ->
      if is_nil(previous_router) do
        Application.delete_env(:zaq, :notification_imap_router_module)
      else
        Application.put_env(:zaq, :notification_imap_router_module, previous_router)
      end

      if is_nil(previous_node_router) do
        Application.delete_env(:zaq, :notification_imap_node_router_module)
      else
        Application.put_env(:zaq, :notification_imap_node_router_module, previous_node_router)
      end

      if Process.whereis(:notification_imap_dispatch_observer) == self() do
        Process.unregister(:notification_imap_dispatch_observer)
      end
    end)

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/email/imap")

    view
    |> element("#imap-config-form")
    |> render_change(%{
      "imap_config" => %{
        "url" => "imap.example.com",
        "username" => "zaq@example.com",
        "password" => "secret",
        "selected_mailboxes" => ["INBOX"]
      }
    })

    view |> element("#load-imap-mailboxes") |> render_click()

    assert_receive {:notification_imap_dispatch_called, event}
    assert event.opts[:action] == :list_mailboxes
    assert event.request.provider == "email:imap"

    assert_eventually(fn ->
      has_element?(view, "#imap-mailboxes-status-ok", "Mailboxes loaded")
    end)

    assert_eventually(fn ->
      has_element?(view, "#imap-selected-mailboxes option[value='Support']")
    end)
  end

  test "load mailboxes shows clean connection error", %{conn: conn} do
    Application.put_env(:zaq, :notification_imap_router_module, RouterStubError)

    on_exit(fn ->
      Application.delete_env(:zaq, :notification_imap_router_module)
    end)

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/email/imap")

    view
    |> element("#imap-config-form")
    |> render_change(%{
      "imap_config" => %{
        "url" => "imap.example.com",
        "username" => "zaq@example.com",
        "password" => "secret",
        "selected_mailboxes" => ["INBOX"]
      }
    })

    view |> element("#load-imap-mailboxes") |> render_click()

    assert_eventually(fn -> has_element?(view, "#imap-mailboxes-status-error") end)
    assert_eventually(fn -> render(view) =~ "Connection failed while loading IMAP mailboxes" end)
  end

  test "mailbox load error is preserved across validate events", %{conn: conn} do
    Application.put_env(:zaq, :notification_imap_router_module, RouterStubError)

    on_exit(fn ->
      Application.delete_env(:zaq, :notification_imap_router_module)
    end)

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/email/imap")

    view
    |> element("#imap-config-form")
    |> render_change(%{
      "imap_config" => %{
        "url" => "imap.example.com",
        "username" => "zaq@example.com",
        "password" => "secret",
        "selected_mailboxes" => ["INBOX"]
      }
    })

    view |> element("#load-imap-mailboxes") |> render_click()

    assert_eventually(fn -> has_element?(view, "#imap-mailboxes-status-error") end)
    assert_eventually(fn -> render(view) =~ "Connection failed while loading IMAP mailboxes" end)

    view
    |> element("#imap-config-form")
    |> render_change(%{
      "imap_config" => %{
        "url" => "imap.example.com",
        "username" => "zaq@example.com",
        "password" => "secret",
        "port" => "994",
        "selected_mailboxes" => ["INBOX"]
      }
    })

    assert_eventually(fn -> has_element?(view, "#imap-mailboxes-status-error") end)
    assert_eventually(fn -> render(view) =~ "Connection failed while loading IMAP mailboxes" end)
  end

  test "load mailboxes shows validation error when connection fields are missing", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/email/imap")

    view |> element("#load-imap-mailboxes") |> render_click()

    assert has_element?(view, "#imap-mailboxes-status-error")
    assert render(view) =~ "IMAP URL is required before loading mailboxes"
  end

  test "load mailboxes validates missing username and password", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/email/imap")

    view
    |> element("#imap-config-form")
    |> render_change(%{
      "imap_config" => %{
        "url" => "imap.example.com",
        "username" => "",
        "password" => "",
        "selected_mailboxes" => ["INBOX"]
      }
    })

    view |> element("#load-imap-mailboxes") |> render_click()

    assert has_element?(view, "#imap-mailboxes-status-error")
    assert render(view) =~ "IMAP username is required before loading mailboxes"

    view
    |> element("#imap-config-form")
    |> render_change(%{
      "imap_config" => %{
        "url" => "imap.example.com",
        "username" => "zaq@example.com",
        "password" => "",
        "selected_mailboxes" => ["INBOX"]
      }
    })

    view |> element("#load-imap-mailboxes") |> render_click()

    assert has_element?(view, "#imap-mailboxes-status-error")
    assert render(view) =~ "IMAP password is required before loading mailboxes"
  end

  test "load mailboxes maps connect_failed errors", %{conn: conn} do
    Application.put_env(:zaq, :notification_imap_router_module, RouterStubConnectError)

    on_exit(fn ->
      Application.delete_env(:zaq, :notification_imap_router_module)
    end)

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/email/imap")

    view
    |> element("#imap-config-form")
    |> render_change(%{
      "imap_config" => %{
        "url" => "imap.example.com",
        "username" => "zaq@example.com",
        "password" => "secret",
        "selected_mailboxes" => ["INBOX"]
      }
    })

    view |> element("#load-imap-mailboxes") |> render_click()

    assert_eventually(fn -> render(view) =~ "Unable to connect to IMAP server" end)
    assert_eventually(fn -> render(view) =~ "Connection refused. Check URL and port." end)
  end

  test "load mailboxes maps list_mailboxes_failed errors", %{conn: conn} do
    Application.put_env(:zaq, :notification_imap_router_module, RouterStubListError)

    on_exit(fn ->
      Application.delete_env(:zaq, :notification_imap_router_module)
    end)

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/email/imap")

    view
    |> element("#imap-config-form")
    |> render_change(%{
      "imap_config" => %{
        "url" => "imap.example.com",
        "username" => "zaq@example.com",
        "password" => "secret",
        "selected_mailboxes" => ["INBOX"]
      }
    })

    view |> element("#load-imap-mailboxes") |> render_click()

    assert_eventually(fn -> render(view) =~ "Unable to load mailboxes from IMAP server" end)
    assert_eventually(fn -> render(view) =~ "Connection timed out." end)
  end

  test "load mailboxes handles raised exceptions in adapter call", %{conn: conn} do
    Application.put_env(:zaq, :notification_imap_router_module, RouterStubRaise)

    on_exit(fn ->
      Application.delete_env(:zaq, :notification_imap_router_module)
    end)

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/email/imap")

    view
    |> element("#imap-config-form")
    |> render_change(%{
      "imap_config" => %{
        "url" => "imap.example.com",
        "username" => "zaq@example.com",
        "password" => "secret",
        "selected_mailboxes" => ["INBOX"]
      }
    })

    view |> element("#load-imap-mailboxes") |> render_click()

    assert_eventually(fn -> render(view) =~ "Connection failed while loading IMAP mailboxes" end)
    assert_eventually(fn -> render(view) =~ "boom" end)
  end

  test "load mailboxes handles exit signals in adapter call", %{conn: conn} do
    Application.put_env(:zaq, :notification_imap_router_module, RouterStubExit)

    on_exit(fn ->
      Application.delete_env(:zaq, :notification_imap_router_module)
    end)

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/email/imap")

    view
    |> element("#imap-config-form")
    |> render_change(%{
      "imap_config" => %{
        "url" => "imap.example.com",
        "username" => "zaq@example.com",
        "password" => "secret",
        "selected_mailboxes" => ["INBOX"]
      }
    })

    view |> element("#load-imap-mailboxes") |> render_click()

    assert_eventually(fn -> render(view) =~ "Connection failed while loading IMAP mailboxes" end)
    assert_eventually(fn -> render(view) =~ "killed" end)
  end

  test "load mailboxes with slow adapter still resolves and updates options", %{conn: conn} do
    Application.put_env(:zaq, :notification_imap_router_module, RouterStubSlow)

    on_exit(fn ->
      Application.delete_env(:zaq, :notification_imap_router_module)
    end)

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/email/imap")

    view
    |> element("#imap-config-form")
    |> render_change(%{
      "imap_config" => %{
        "url" => "imap.example.com",
        "username" => "zaq@example.com",
        "password" => "secret",
        "selected_mailboxes" => ["INBOX"]
      }
    })

    _ = view |> element("#load-imap-mailboxes") |> render_click()

    assert_eventually(fn ->
      has_element?(view, "#imap-mailboxes-status-ok", "Mailboxes loaded")
    end)

    assert_eventually(fn ->
      has_element?(view, "#imap-selected-mailboxes option[value='Support']")
    end)
  end

  test "save shows changeset errors for invalid enabled config", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/email/imap")

    view
    |> element("#imap-config-form")
    |> render_submit(%{
      "imap_config" => %{
        "enabled" => "true",
        "url" => "",
        "port" => "993",
        "ssl_depth" => "3",
        "ssl" => "true",
        "username" => "",
        "password" => "",
        "selected_mailboxes" => [],
        "mark_as_read" => "true",
        "poll_interval" => "30000",
        "idle_timeout" => "1500000"
      }
    })

    assert has_element?(view, "#save-status-error")
  end

  test "save shows runtime sync flash when sync fails", %{conn: conn} do
    Application.put_env(:zaq, :notification_imap_router_module, RouterStubSyncError)

    on_exit(fn ->
      Application.delete_env(:zaq, :notification_imap_router_module)
    end)

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/email/imap")

    view
    |> element("#imap-config-form")
    |> render_submit(%{
      "imap_config" => %{
        "enabled" => "false",
        "url" => "imap.example.com",
        "port" => "993",
        "ssl_depth" => "3",
        "ssl" => "true",
        "username" => "zaq@example.com",
        "password" => "secret",
        "selected_mailboxes" => ["INBOX"],
        "mark_as_read" => "true",
        "poll_interval" => "30000",
        "idle_timeout" => "1500000"
      }
    })

    assert_eventually(fn -> render(view) =~ "IMAP runtime sync failed" end)
  end

  test "activate toggles enabled state", %{conn: conn} do
    insert_smtp_enabled()

    channel =
      insert_imap_channel(%{
        enabled: false,
        settings: %{
          "imap" => %{"username" => "zaq@example.com", "selected_mailboxes" => ["INBOX"]}
        }
      })

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/email/imap")

    view |> element("button[phx-click='activate']") |> render_click()
    assert Repo.get!(ChannelConfig, channel.id).enabled

    view |> element("button[phx-click='activate']") |> render_click()
    refute Repo.get!(ChannelConfig, channel.id).enabled
  end

  test "activate shows changeset error when enabling invalid config", %{conn: conn} do
    insert_imap_channel(%{
      enabled: false,
      settings: %{"imap" => %{"selected_mailboxes" => ["INBOX"]}}
    })

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/email/imap")

    view |> element("button[phx-click='activate']") |> render_click()

    assert has_element?(view, "#save-status-error")
    assert render(view) =~ "is required when IMAP is enabled"
  end

  test "activate shows runtime sync flash when sync fails", %{conn: conn} do
    Application.put_env(:zaq, :notification_imap_router_module, RouterStubSyncError)

    on_exit(fn ->
      Application.delete_env(:zaq, :notification_imap_router_module)
    end)

    insert_smtp_enabled()

    insert_imap_channel(%{
      enabled: false,
      url: "imap.example.com",
      settings: %{
        "imap" => %{
          "username" => "zaq@example.com",
          "selected_mailboxes" => ["INBOX"]
        }
      }
    })

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/email/imap")

    view |> element("button[phx-click='activate']") |> render_click()

    assert_eventually(fn -> render(view) =~ "IMAP runtime sync failed" end)
  end

  test "activate keeps success path when sync returns nil", %{conn: conn} do
    Application.put_env(:zaq, :notification_imap_router_module, RouterStubSyncNil)

    on_exit(fn ->
      Application.delete_env(:zaq, :notification_imap_router_module)
    end)

    insert_smtp_enabled()

    insert_imap_channel(%{
      enabled: false,
      url: "imap.example.com",
      settings: %{
        "imap" => %{
          "username" => "zaq@example.com",
          "selected_mailboxes" => ["INBOX"]
        }
      }
    })

    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/email/imap")

    view |> element("button[phx-click='activate']") |> render_click()

    assert has_element?(view, "button[phx-click='activate']", "Deactivate")
  end

  test "ignores unrelated info messages", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/bo/channels/retrieval/email/imap")
    send(view.pid, :unknown_message)
    assert render(view) =~ "IMAP Settings"
  end

  defp insert_imap_channel(attrs) do
    defaults = %{
      name: "Email IMAP",
      kind: "retrieval",
      url: "imap.example.com",
      token: "imap-secret",
      enabled: false,
      settings: %{
        "imap" => %{
          "username" => "zaq@example.com",
          "selected_mailboxes" => ["INBOX"]
        }
      }
    }

    {:ok, channel} =
      ChannelConfig.upsert_by_provider("email:imap", Map.merge(defaults, attrs))

    channel
  end

  defp insert_smtp_enabled do
    {:ok, _smtp} =
      ChannelConfig.upsert_by_provider("email:smtp", %{
        name: "Email SMTP",
        kind: "retrieval",
        enabled: true,
        settings: %{"relay" => "smtp.example.com", "port" => "587"}
      })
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
        name: "IMAP #{name_suffix} #{:erlang.unique_integer([:positive])}",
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

  defp assert_eventually(fun, attempts \\ 20)

  defp assert_eventually(_fun, 0), do: flunk("condition not met in time")

  defp assert_eventually(fun, attempts) do
    if fun.() do
      assert true
    else
      Process.sleep(20)
      assert_eventually(fun, attempts - 1)
    end
  end
end
