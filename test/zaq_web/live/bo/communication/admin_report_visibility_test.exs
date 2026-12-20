defmodule ZaqWeb.Live.BO.Communication.AdminReportVisibilityTest do
  use ZaqWeb.ConnCase

  import Mox
  import Phoenix.LiveViewTest
  import Zaq.AccountsFixtures

  alias Zaq.Accounts
  alias Zaq.Engine.Notifications
  alias Zaq.Engine.Notifications.NotificationLog
  alias Zaq.Event
  alias Zaq.Ingestion.Document
  alias Zaq.Permissions
  alias Zaq.Repo
  alias Zaq.Storage.{EntryCatalog, StorageEntry}
  alias Zaq.Storage.MountUpgrade.Executor

  setup :verify_on_exit!

  test "a real cutover report is readable by shared BO staff with Engine but no Channels", %{
    conn: conn
  } do
    engine = Map.fetch!(Zaq.NodeRouter.supervisor_map(), :engine)
    stub(Zaq.NodeRouterMock, :find_node, fn supervisor -> if supervisor == engine, do: node() end)

    stub(Zaq.NodeRouterMock, :dispatch, fn %Event{next_hop: %{destination: :engine}, opts: opts} =
                                             event ->
      true = Keyword.fetch!(opts, :action) in [:list_notification_logs, :get_notification_log]
      Zaq.NodeRouter.dispatch(event)
    end)

    admin = admin_fixture()
    staff = staff_fixture()
    {:ok, staff} = Accounts.change_password(staff, %{password: "StrongPass1!"})
    {:ok, source} = EntryCatalog.ensure("report-#{Ecto.UUID.generate()}", "retained.md", :file)
    {:ok, _} = Permissions.grant_public(%StorageEntry{id: source.id})

    {:ok, doc} =
      Document.insert_new(%{
        source: "data_source/disk/removed/#{source.id}",
        content: "retained bytes"
      })

    {:ok, _} = Permissions.grant_public(doc)

    opts = [
      skip_permissions: true,
      offline: true,
      writers_stopped: true,
      backup_confirmed: true,
      deliver: false
    ]

    {:ok, preview} = Executor.preview(opts)
    {:ok, result} = Executor.execute(preview.fingerprint, opts)
    assert {:ok, %{notification_log_ids: [log_id]}} = result.publication
    assert Repo.get!(NotificationLog, log_id).recipient_ref_id == admin.id
    refute Permissions.public?(doc)
    conn = init_test_session(conn, %{user_id: staff.id})
    {:ok, view, _html} = live(conn, ~p"/bo/channels/notifications/logs")
    html = view |> element("button[phx-value-id='#{log_id}']") |> render_click()
    assert html =~ "Storage mount identity upgrade report"
    assert html =~ source.id
    assert html =~ "retained.md"
    assert html =~ "Affected storage entries: 2"
    assert html =~ "Indexed documents: 1"
  end

  test "a nonrecipient BO user can read the complete saved report through the existing shared log",
       %{conn: conn} do
    engine = Map.fetch!(Zaq.NodeRouter.supervisor_map(), :engine)
    stub(Zaq.NodeRouterMock, :find_node, fn supervisor -> if supervisor == engine, do: node() end)

    stub(Zaq.NodeRouterMock, :dispatch, fn %Event{next_hop: %{destination: :engine}, opts: opts} =
                                             event ->
      true = Keyword.fetch!(opts, :action) in [:list_notification_logs, :get_notification_log]
      Zaq.NodeRouter.dispatch(event)
    end)

    admin = admin_fixture()
    staff = staff_fixture()
    {:ok, staff} = Accounts.change_password(staff, %{password: "StrongPass1!"})

    body =
      Enum.map_join(
        1..600,
        "\n",
        &"entry-#{&1} | old UUID | root candidates | multiple_roots | 0 grants"
      ) <>
        "\n<script data-upgrade-probe>not executable</script>"

    {:ok, report} =
      Notifications.record_admin_report(
        Ecto.UUID.generate(),
        %{subject: "Source ownership review", body: body},
        skip_permissions: true
      )

    {:ok, published} =
      Notifications.publish_admin_report(report.id, skip_permissions: true, deliver: false)

    [log_id] = published.notification_log_ids
    assert Repo.get!(NotificationLog, log_id).recipient_ref_id == admin.id
    refute staff.id == admin.id

    conn = init_test_session(conn, %{user_id: staff.id})
    {:ok, view, _html} = live(conn, ~p"/bo/channels/notifications/logs")
    html = view |> element("button[phx-value-id='#{log_id}']") |> render_click()
    assert html =~ "Source ownership review"
    for n <- 1..600, do: assert(html =~ "entry-#{n} | old UUID")
    assert html =~ "&lt;script data-upgrade-probe&gt;"
    refute has_element?(view, "script[data-upgrade-probe]")
  end
end
