defmodule ZaqWeb.Live.BO.Communication.NotificationLogsLiveTest do
  use ZaqWeb.ConnCase

  import Mox
  import Phoenix.LiveViewTest
  import Zaq.AccountsFixtures

  setup :verify_on_exit!

  alias Zaq.Engine.Notifications.NotificationLog
  alias Zaq.Event
  alias Zaq.Repo

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp log_fixture(attrs \\ %{}) do
    defaults = %{
      sender: "system",
      payload: %{"subject" => "Hello", "body" => "World"}
    }

    {:ok, log} = NotificationLog.create_log(Map.merge(defaults, attrs))
    log
  end

  defp authed_conn(conn) do
    stub(Zaq.NodeRouterMock, :find_node, fn _supervisor -> :channels@localhost end)
    stub_engine_reads()
    user = user_fixture()
    {:ok, user} = Zaq.Accounts.change_password(user, %{password: "StrongPass1!"})
    init_test_session(conn, %{user_id: user.id})
  end

  defp stub_engine_reads do
    stub(Zaq.NodeRouterMock, :dispatch, fn %Event{next_hop: %{destination: :engine}, opts: opts} =
                                             event ->
      true = Keyword.fetch!(opts, :action) in [:list_notification_logs, :get_notification_log]
      Zaq.NodeRouter.dispatch(event)
    end)
  end

  # ---------------------------------------------------------------------------
  # Tests
  # ---------------------------------------------------------------------------

  describe "mount" do
    test "mounts at /bo/channels/notifications/logs with valid session", %{conn: conn} do
      conn = authed_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/bo/channels/notifications/logs")
      assert html =~ "Notification Logs"
    end

    test "redirects to login without session", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/bo/login"}}} =
               live(conn, ~p"/bo/channels/notifications/logs")
    end

    test "renders saved logs and details with Engine available and Channels missing", %{
      conn: conn
    } do
      engine = Map.fetch!(Zaq.NodeRouter.supervisor_map(), :engine)

      stub(Zaq.NodeRouterMock, :find_node, fn supervisor ->
        if supervisor == engine, do: node()
      end)

      stub_engine_reads()

      log =
        log_fixture(%{
          recipient_name: "Saved recipient",
          payload: %{"subject" => "Undelivered report", "body" => "Complete saved report"}
        })

      user = user_fixture()
      {:ok, user} = Zaq.Accounts.change_password(user, %{password: "StrongPass1!"})
      conn = init_test_session(conn, %{user_id: user.id})

      {:ok, view, html} = live(conn, ~p"/bo/channels/notifications/logs")

      refute html =~ "Service Unavailable"
      assert html =~ "Saved recipient"
      html = view |> element("button[phx-value-id='#{log.id}']") |> render_click()
      assert html =~ "Undelivered report"
      assert html =~ "Complete saved report"
    end

    test "renders service unavailable when Engine is missing even if Channels is available", %{
      conn: conn
    } do
      channels = Map.fetch!(Zaq.NodeRouter.supervisor_map(), :channels)

      stub(Zaq.NodeRouterMock, :find_node, fn supervisor ->
        if supervisor == channels, do: node()
      end)

      user = user_fixture()
      {:ok, user} = Zaq.Accounts.change_password(user, %{password: "StrongPass1!"})
      conn = init_test_session(conn, %{user_id: user.id})
      {:ok, _view, html} = live(conn, ~p"/bo/channels/notifications/logs")
      assert html =~ "Service Unavailable"
      assert html =~ "Engine"
    end
  end

  describe "empty state" do
    test "shows empty state when no logs exist", %{conn: conn} do
      conn = authed_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/bo/channels/notifications/logs")
      assert html =~ "No notifications sent yet"
    end
  end

  describe "read failures" do
    test "an oversized filter reports an input error without pretending Engine is down", %{
      conn: conn
    } do
      log_fixture(%{recipient_name: "Current recipient"})
      {:ok, view, _html} = live(authed_conn(conn), ~p"/bo/channels/notifications/logs")

      html =
        view
        |> element("input[phx-keyup='filter_recipient']")
        |> render_keyup(%{"value" => String.duplicate("a", 257)})

      assert html =~ "Invalid notification log filters or page"
      assert html =~ "Current recipient"
      refute html =~ "Service Unavailable"
    end

    test "malformed and deleted modal IDs do not crash the page", %{conn: conn} do
      log = log_fixture()
      {:ok, view, _html} = live(authed_conn(conn), ~p"/bo/channels/notifications/logs")
      html = render_click(view, "view_log", %{"id" => "not-an-id"})
      assert html =~ "Notification log is no longer available"
      Repo.delete!(log)
      html = render_click(view, "view_log", %{"id" => to_string(log.id)})
      assert html =~ "Notification log is no longer available"
      refute html =~ "Service Unavailable"
    end

    test "an Engine RPC failure after mount hides stale list and modal content", %{conn: conn} do
      log =
        log_fixture(%{
          payload: %{"subject" => "Selected report", "body" => "Stale report details"}
        })

      {:ok, view, _html} = live(authed_conn(conn), ~p"/bo/channels/notifications/logs")
      html = view |> element("button[phx-value-id='#{log.id}']") |> render_click()
      assert html =~ "Stale report details"
      stub(Zaq.NodeRouterMock, :find_node, fn _supervisor -> nil end)
      owner = self()

      expect(Zaq.NodeRouterMock, :dispatch, fn %Event{
                                                 next_hop: %{destination: :engine},
                                                 opts: opts
                                               } = event ->
        send(owner, {:engine_read_options, opts})

        Zaq.NodeRouter.dispatch(event, %{
          whereis_fn: fn _supervisor -> nil end,
          node_list_fn: fn -> [:unavailable_engine@localhost] end,
          rpc_call_with_timeout_fn: fn _node, _module, _function, _args, _timeout ->
            send(owner, :engine_rpc_disconnected)
            exit(:noconnection)
          end
        })
      end)

      html =
        view
        |> element("input[phx-keyup='filter_recipient']")
        |> render_keyup(%{"value" => "changed"})

      assert html =~ "Service Unavailable"
      assert html =~ "Engine"
      refute html =~ "Stale report details"
      assert_received :engine_rpc_disconnected
      assert_received {:engine_read_options, opts}
      assert opts[:action] == :list_notification_logs
      assert opts[:confidential] == true
    end

    test "a failed detail read hides previously selected report content", %{conn: conn} do
      log =
        log_fixture(%{payload: %{"subject" => "Report", "body" => "Previously selected content"}})

      {:ok, view, _html} = live(authed_conn(conn), ~p"/bo/channels/notifications/logs")

      assert view |> element("button[phx-value-id='#{log.id}']") |> render_click() =~
               "Previously selected content"

      stub(Zaq.NodeRouterMock, :find_node, fn _supervisor -> nil end)
      owner = self()

      expect(Zaq.NodeRouterMock, :dispatch, fn %Event{
                                                 next_hop: %{destination: :engine},
                                                 request: %{id: id}
                                               } = event ->
        send(owner, {:requested_log, id, event.opts[:action]})
        Zaq.NodeRouter.dispatch(event, %{whereis_fn: fn _ -> nil end, node_list_fn: fn -> [] end})
      end)

      html = view |> element("button[phx-value-id='#{log.id}']") |> render_click()
      assert html =~ "Service Unavailable"
      refute html =~ "Previously selected content"
      expected_id = to_string(log.id)
      assert_received {:requested_log, ^expected_id, :get_notification_log}
    end

    test "an account deleted after mount cannot retain access through cached BO identity", %{
      conn: conn
    } do
      conn = authed_conn(conn)
      user = Zaq.Accounts.get_user!(get_session(conn, :user_id))
      log_fixture(%{recipient_name: "Protected saved recipient"})
      {:ok, view, html} = live(conn, ~p"/bo/channels/notifications/logs")
      assert html =~ "Protected saved recipient"
      assert {:ok, _} = Zaq.Accounts.delete_user(user)

      html =
        view
        |> element("input[phx-keyup='filter_recipient']")
        |> render_keyup(%{"value" => "saved"})

      assert html =~ "Service Unavailable"
      refute html =~ "Protected saved recipient"
    end
  end

  describe "log table" do
    test "lists sender and recipient name", %{conn: conn} do
      log_fixture(%{sender: "knowledge_gap", recipient_name: "Alice"})
      conn = authed_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/bo/channels/notifications/logs")
      assert html =~ "knowledge_gap"
      assert html =~ "Alice"
    end

    test "shows status badge", %{conn: conn} do
      {:ok, log} =
        NotificationLog.create_log(%{
          sender: "system",
          payload: %{"subject" => "S", "body" => "B"}
        })

      NotificationLog.transition_status(log, "sent")

      conn = authed_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/bo/channels/notifications/logs")
      assert html =~ "sent"
    end

    test "shows ✓ badge for successful channel attempt", %{conn: conn} do
      {:ok, log} =
        NotificationLog.create_log(%{
          sender: "system",
          payload: %{"subject" => "S", "body" => "B"}
        })

      NotificationLog.append_attempt(log.id, "email", :ok)

      conn = authed_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/bo/channels/notifications/logs")
      assert html =~ "✓"
      assert html =~ "email"
    end

    test "shows ✗ badge for failed channel attempt", %{conn: conn} do
      {:ok, log} =
        NotificationLog.create_log(%{
          sender: "system",
          payload: %{"subject" => "S", "body" => "B"}
        })

      NotificationLog.append_attempt(log.id, "email", {:error, :smtp_down})

      conn = authed_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/bo/channels/notifications/logs")
      assert html =~ "✗"
    end
  end

  describe "view more modal" do
    test "clicking view more opens modal with subject and body", %{conn: conn} do
      {:ok, log} =
        NotificationLog.create_log(%{
          sender: "system",
          payload: %{"subject" => "My Subject", "body" => "My Body Text"}
        })

      conn = authed_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/bo/channels/notifications/logs")

      html =
        view
        |> element("button[phx-value-id='#{log.id}']")
        |> render_click()

      assert html =~ "My Subject"
      assert html =~ "My Body Text"
    end

    test "modal shows the threading anchor of a sent email", %{conn: conn} do
      log = log_fixture(%{recipient_ref_type: "person", recipient_ref_id: 1})
      {:ok, _sent} = NotificationLog.transition_status(log, "sent")

      :ok =
        NotificationLog.record_threading(log, "Lead outreach", %{
          message_id: "zaq-child@acme.test",
          in_reply_to: "zaq-parent@acme.test",
          references: ["zaq-root@acme.test", "zaq-parent@acme.test"],
          thread_id: "zaq-root@acme.test"
        })

      conn = authed_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/bo/channels/notifications/logs")

      html =
        view
        |> element("button[phx-value-id='#{log.id}']")
        |> render_click()

      assert html =~ "Threading"
      assert html =~ "zaq-child@acme.test"
      assert html =~ "zaq-parent@acme.test"
      assert html =~ "zaq-root@acme.test"
      assert html =~ "Lead outreach"
    end

    test "modal marks a first send as the thread root", %{conn: conn} do
      log = log_fixture(%{recipient_ref_type: "person", recipient_ref_id: 1})
      {:ok, _sent} = NotificationLog.transition_status(log, "sent")

      :ok =
        NotificationLog.record_threading(log, "Lead outreach", %{
          message_id: "zaq-first@acme.test",
          in_reply_to: nil,
          references: [],
          thread_id: "zaq-first@acme.test"
        })

      conn = authed_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/bo/channels/notifications/logs")

      html =
        view
        |> element("button[phx-value-id='#{log.id}']")
        |> render_click()

      assert html =~ "thread root (first send)"
    end

    test "modal omits the threading section when the send has no anchor", %{conn: conn} do
      log = log_fixture()

      conn = authed_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/bo/channels/notifications/logs")

      html =
        view
        |> element("button[phx-value-id='#{log.id}']")
        |> render_click()

      refute html =~ "Threading"
    end

    test "closing modal hides payload", %{conn: conn} do
      log_fixture()
      conn = authed_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/bo/channels/notifications/logs")

      log = Repo.one!(NotificationLog)

      view
      |> element("button[phx-value-id='#{log.id}']")
      |> render_click()

      html =
        view
        |> element("button[phx-click='close_modal']")
        |> render_click()

      refute html =~ "Notification Details"
    end

    test "modal renders html preview when html_body is present", %{conn: conn} do
      {:ok, log} =
        NotificationLog.create_log(%{
          sender: "system",
          payload: %{"subject" => "HTML Subject", "html_body" => "<h1>Hello HTML</h1>"}
        })

      conn = authed_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/bo/channels/notifications/logs")

      html =
        view
        |> element("button[phx-value-id='#{log.id}']")
        |> render_click()

      assert html =~ "HTML Preview"
      assert html =~ "<iframe"
      refute html =~ "Plain Text"
    end

    test "modal renders html and plain text sections when both are present", %{conn: conn} do
      {:ok, log} =
        NotificationLog.create_log(%{
          sender: "system",
          payload: %{
            "subject" => "Multipart Subject",
            "html_body" => "<p>Rich body</p>",
            "body" => "Plain fallback"
          }
        })

      conn = authed_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/bo/channels/notifications/logs")

      html =
        view
        |> element("button[phx-value-id='#{log.id}']")
        |> render_click()

      assert html =~ "HTML Preview"
      assert html =~ "Plain Text"
      assert html =~ "Plain fallback"
    end

    test "modal renders single-attempt delivery card", %{conn: conn} do
      {:ok, log} =
        NotificationLog.create_log(%{
          sender: "system",
          payload: %{"subject" => "S", "body" => "B"}
        })

      NotificationLog.append_attempt(log.id, "email", :ok)

      conn = authed_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/bo/channels/notifications/logs")

      html =
        view
        |> element("button[phx-value-id='#{log.id}']")
        |> render_click()

      assert html =~ "Delivery Attempts"
      assert html =~ "email"
      refute html =~ "Fallback"
    end

    test "modal renders multi-attempt delivery thread with primary and fallback", %{conn: conn} do
      {:ok, log} =
        NotificationLog.create_log(%{
          sender: "system",
          payload: %{"subject" => "S", "body" => "B"}
        })

      NotificationLog.append_attempt(log.id, "email", {:error, :smtp_down})
      NotificationLog.append_attempt(log.id, "mattermost", :ok)

      conn = authed_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/bo/channels/notifications/logs")

      html =
        view
        |> element("button[phx-value-id='#{log.id}']")
        |> render_click()

      assert html =~ "Delivery Attempts"
      assert html =~ "Primary"
      assert html =~ "Fallback"
      assert html =~ "smtp_down"
      assert html =~ "mattermost"
    end
  end

  describe "pagination" do
    test "previous page reloads the first page after advancing", %{conn: conn} do
      Enum.each(1..21, fn i -> log_fixture(%{sender: "return-page-#{i}"}) end)
      {:ok, view, _html} = live(authed_conn(conn), ~p"/bo/channels/notifications/logs")

      assert view |> element("button", "Next →") |> render_click() =~ "Page 2 of 2"
      html = view |> element("button", "← Prev") |> render_click()
      assert html =~ "Page 1 of 2"
      assert html =~ "21 total"
      refute html =~ "Service Unavailable"
    end

    test "shows total count", %{conn: conn} do
      Enum.each(1..3, fn i ->
        log_fixture(%{sender: "sender_#{i}"})
      end)

      conn = authed_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/bo/channels/notifications/logs")
      assert html =~ "3 total"
    end

    test "next page navigates forward", %{conn: conn} do
      # Insert 21 logs to exceed the per_page of 20
      Enum.each(1..21, fn i ->
        log_fixture(%{sender: "sender_#{i}"})
      end)

      conn = authed_conn(conn)
      {:ok, view, html} = live(conn, ~p"/bo/channels/notifications/logs")
      assert html =~ "Page 1 of 2"

      html = view |> element("button", "Next →") |> render_click()
      assert html =~ "Page 2 of 2"
    end

    test "prev page is disabled on first page", %{conn: conn} do
      log_fixture()
      conn = authed_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/bo/channels/notifications/logs")
      assert html =~ "← Prev"
    end

    test "next page click on last page is a no-op", %{conn: conn} do
      Enum.each(1..21, fn i ->
        log_fixture(%{sender: "sender_#{i}"})
      end)

      conn = authed_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/bo/channels/notifications/logs")

      view |> element("button", "Next →") |> render_click()
      html = render_click(view, "next_page", %{})

      assert html =~ "Page 2 of 2"
    end

    test "prev page click on first page is a no-op", %{conn: conn} do
      Enum.each(1..3, fn i ->
        log_fixture(%{sender: "sender_#{i}"})
      end)

      conn = authed_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/bo/channels/notifications/logs")

      html = render_click(view, "prev_page", %{})

      assert html =~ "Page 1 of 1"
    end
  end

  describe "filters" do
    test "recipient filter narrows logs and resets pagination to first page", %{conn: conn} do
      Enum.each(1..21, fn i ->
        recipient = if i == 21, do: "Alice", else: "Other#{i}"
        log_fixture(%{sender: "sender_#{i}", recipient_name: recipient})
      end)

      conn = authed_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/bo/channels/notifications/logs")

      view |> element("button", "Next →") |> render_click()
      assert render(view) =~ "Page 2 of 2"

      html =
        view
        |> element("input[phx-keyup='filter_recipient']")
        |> render_keyup(%{"value" => "Alice"})

      assert html =~ "Alice"
      refute html =~ "Other1"
      assert html =~ "Page 1 of 1"
      assert html =~ "1 total"
    end

    test "blank recipient filter returns full list", %{conn: conn} do
      log_fixture(%{sender: "one", recipient_name: "Alice"})
      log_fixture(%{sender: "two", recipient_name: "Bob"})

      conn = authed_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/bo/channels/notifications/logs")

      html =
        view
        |> element("input[phx-keyup='filter_recipient']")
        |> render_keyup(%{"value" => ""})

      assert html =~ "Alice"
      assert html =~ "Bob"
      assert html =~ "2 total"
    end
  end

  describe "timezone rendering" do
    test "log timestamps are shifted by configured timezone", %{conn: conn} do
      conn = authed_conn(conn)

      {:ok, log} =
        NotificationLog.create_log(%{sender: "tz_check", payload: %{"t" => "z"}})

      known = ~U[2026-06-15 12:00:00Z]

      log
      |> Ecto.Changeset.change()
      |> Ecto.Changeset.put_change(:inserted_at, known)
      |> Repo.update!()

      Zaq.TimezoneTestHelpers.stub_system_timezone("GMT+03:00")

      {:ok, _view, html} = live(conn, ~p"/bo/channels/notifications/logs")
      assert html =~ "15:00"
    end
  end

  describe "status rendering" do
    test "renders sent failed skipped and pending statuses", %{conn: conn} do
      {:ok, sent} =
        NotificationLog.create_log(%{
          sender: "system",
          payload: %{"subject" => "S1", "body" => "B1"}
        })

      {:ok, failed} =
        NotificationLog.create_log(%{
          sender: "system",
          payload: %{"subject" => "S2", "body" => "B2"}
        })

      {:ok, skipped} =
        NotificationLog.create_log(%{
          sender: "system",
          payload: %{"subject" => "S3", "body" => "B3"}
        })

      {:ok, _pending} =
        NotificationLog.create_log(%{
          sender: "system",
          payload: %{"subject" => "S4", "body" => "B4"}
        })

      {:ok, _} = NotificationLog.transition_status(sent, "sent")
      {:ok, _} = NotificationLog.transition_status(failed, "failed")
      {:ok, _} = NotificationLog.transition_status(skipped, "skipped")

      conn = authed_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/bo/channels/notifications/logs")

      assert html =~ "sent"
      assert html =~ "failed"
      assert html =~ "skipped"
      assert html =~ "pending"
    end
  end
end
