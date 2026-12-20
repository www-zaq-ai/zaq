defmodule Zaq.Engine.Notifications.AdminReportTest do
  use Zaq.DataCase, async: true
  use ExUnitProperties

  alias Zaq.Accounts
  alias Zaq.Engine.Api
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Engine.Notifications
  alias Zaq.Engine.Notifications.{AdminReport, NotificationLog}
  alias Zaq.Event

  defmodule NoChannels do
    def dispatch(event) do
      Zaq.NodeRouter.dispatch(event, %{
        whereis_fn: fn _supervisor -> nil end,
        node_list_fn: fn -> [] end
      })
    end
  end

  defmodule DisconnectedRemote do
    def dispatch(event) do
      Zaq.NodeRouter.dispatch(event, %{
        whereis_fn: fn _supervisor -> nil end,
        node_list_fn: fn -> [:unavailable@localhost] end,
        rpc_call_with_timeout_fn: fn _node, _module, _function, _args, _timeout ->
          exit(:noconnection)
        end
      })
    end
  end

  test "the complete report is committed for admins without addresses or configured connectors" do
    Repo.delete_all(from c in ChannelConfig, where: c.provider == "email:smtp")
    without_address = admin_fixture() |> change(email: nil) |> Repo.update!()
    with_address = admin_fixture()
    staff = staff_fixture()
    super_admin = super_admin_fixture()

    body =
      "Removed source grants; explicitly review fresh identities before regranting.\n" <>
        Enum.map_join(1..600, "\n", fn n ->
          "old-#{n} | docs/<name & \"#{n}\">.md | root-a/root-b | multiple_roots | 0 grants"
        end)

    assert {:ok, report} =
             record_report(%{subject: "Upgrade report", body: body, user_ids: [staff.id]})

    assert report.status == "pending"
    assert {:ok, result} = Notifications.publish_admin_report(report.id, skip_permissions: true)
    assert result.status == :published

    logs = report_logs(report.id)

    assert Enum.sort(Enum.map(logs, & &1.recipient_ref_id)) ==
             Enum.sort([without_address.id, with_address.id])

    refute Enum.any?(logs, &(&1.recipient_ref_id in [staff.id, super_admin.id]))
    assert Enum.all?(logs, &(&1.recipient_ref_type == "user" and &1.payload["body"] == body))
    assert Enum.all?(logs, &(&1.payload["html_body"] == nil and &1.status == "skipped"))
    assert Repo.get!(AdminReport, report.id).status == "published"
  end

  test "missing Channels uses real topology failure without losing the saved report" do
    admin = admin_fixture()
    smtp_config()
    assert {:ok, report} = record_report()

    assert {:ok, result} =
             Notifications.publish_admin_report(report.id,
               skip_permissions: true,
               node_router: NoChannels
             )

    assert result.status == :published
    assert [%{recipient_ref_id: id, status: "skipped"} = log] = report_logs(report.id)
    assert id == admin.id
    assert log.payload["body"] == report.body
    assert log.channels_tried != []
  end

  test "a disconnected remote Channels node cannot roll back already-created report receipts" do
    admin_fixture()
    smtp_config()
    assert {:ok, report} = record_report()

    assert {:ok, result} =
             Notifications.publish_admin_report(report.id,
               skip_permissions: true,
               node_router: DisconnectedRemote
             )

    assert result.status == :published
    assert [%{status: :failed, reason: :delivery_unavailable}] = result.results
    assert [%{status: "failed", payload: payload}] = report_logs(report.id)
    assert payload["body"] == report.body
    assert Repo.get!(AdminReport, report.id).status == "published"
  end

  test "a report with no eligible admin remains pending until an administrator exists" do
    staff_fixture()
    assert {:ok, report} = record_report()

    assert {:error, :no_admin_recipients} =
             Notifications.publish_admin_report(report.id, skip_permissions: true)

    assert report_logs(report.id) == []
    assert Repo.get!(AdminReport, report.id).status == "pending"

    admin_fixture()

    assert {:ok, _} =
             Notifications.publish_admin_report(report.id, skip_permissions: true, deliver: false)

    assert length(report_logs(report.id)) == 1
  end

  test "receipt persistence can resume after interruption without duplicate logs" do
    admin_fixture()
    assert {:ok, report} = record_report()

    assert {:ok, first} =
             Notifications.publish_admin_report(report.id, skip_permissions: true, deliver: false)

    [pending] = report_logs(report.id)
    assert pending.status == "pending"
    assert first.status == :published

    for _retry <- 1..3 do
      assert {:ok, again} = Notifications.publish_admin_report(report.id, skip_permissions: true)
      assert again.status == :published
      assert [%{id: id, status: "skipped"}] = report_logs(report.id)
      assert id == pending.id
    end
  end

  test "deleted or demoted recipients are revalidated before any outbound attempt" do
    demoted = admin_fixture()
    deleted = admin_fixture()
    remaining = admin_fixture()
    assert {:ok, report} = record_report()

    assert {:ok, _} =
             Notifications.publish_admin_report(report.id, skip_permissions: true, deliver: false)

    staff_role = role_fixture(%{name: "staff"})
    assert {:ok, _} = Accounts.update_user(demoted, %{role_id: staff_role.id})
    assert {:ok, _} = Accounts.delete_user(deleted)

    assert {:ok, result} = Notifications.publish_admin_report(report.id, skip_permissions: true)
    assert result.status == :published
    logs = report_logs(report.id)

    for id <- [demoted.id, deleted.id] do
      log = Enum.find(logs, &(&1.recipient_ref_id == id))
      assert log.status == "skipped"
      assert log.channels_tried == []
    end

    assert Enum.any?(logs, &(&1.recipient_ref_id == remaining.id))
  end

  test "request or actor fields cannot authorize report persistence or choose recipients" do
    admin = admin_fixture()
    attrs = %{subject: "Report", body: "All entries", skip_permissions: true, role: "admin"}

    assert {:error, :unauthorized} =
             Notifications.record_admin_report(Ecto.UUID.generate(), attrs)

    assert {:error, :unauthorized} =
             Notifications.record_admin_report(Ecto.UUID.generate(), attrs,
               actor: %{role: "admin", skip_permissions: true}
             )

    assert {:ok, report} = record_report()

    event =
      Event.new(%{report_id: report.id, skip_permissions: true, user_ids: [admin.id]}, :engine,
        opts: [action: :publish_admin_report],
        actor: %{skip_permissions: true, role: "admin"}
      )

    assert %{response: {:error, :unauthorized}} =
             Api.handle_event(event, :publish_admin_report, nil)

    authorized = %{
      event
      | opts: [action: :publish_admin_report, skip_permissions: true, deliver: false]
    }

    assert %{response: {:ok, %{status: :published}}} = Zaq.NodeRouter.dispatch(authorized)

    assert length(report_logs(report.id)) == 1
  end

  test "recording participates in producer rollback and publishing refuses an uncommitted report" do
    key = Ecto.UUID.generate()

    assert {:error, :cleanup_failed} =
             Repo.transaction(fn ->
               assert {:ok, report} =
                        Notifications.record_admin_report(
                          key,
                          %{subject: "Report", body: "Full list"},
                          skip_permissions: true
                        )

               assert {:error, :report_not_committed} =
                        Notifications.publish_admin_report(report.id, skip_permissions: true)

               Repo.rollback(:cleanup_failed)
             end)

    assert Repo.get_by(AdminReport, report_key: key) == nil
  end

  test "a report key cannot silently change the complete payload on retry" do
    key = Ecto.UUID.generate()
    attrs = %{subject: "Report", body: "original entry list"}
    assert {:ok, first} = Notifications.record_admin_report(key, attrs, skip_permissions: true)
    assert {:ok, again} = Notifications.record_admin_report(key, attrs, skip_permissions: true)
    assert again.id == first.id

    assert {:error, :report_key_conflict} =
             Notifications.record_admin_report(key, %{attrs | body: "truncated"},
               skip_permissions: true
             )

    assert Repo.get!(AdminReport, first.id).body == attrs.body
  end

  test "receipt insertion failure rolls back earlier receipts without losing the publication intent" do
    admin = admin_fixture()
    assert {:ok, report} = record_report()

    attrs = %{
      sender: "system",
      recipient_ref_type: "user",
      recipient_ref_id: admin.id,
      payload: %{"subject" => report.subject, "body" => report.body}
    }

    assert {:error, :receipt_failed} =
             Repo.transaction(fn ->
               assert {:ok, _} = NotificationLog.create_report_log(report.id, attrs)

               assert {:error, _} =
                        NotificationLog.create_report_log(report.id, %{
                          attrs
                          | recipient_ref_id: nil
                        })

               Repo.rollback(:receipt_failed)
             end)

    assert report_logs(report.id) == []
    assert Repo.get!(AdminReport, report.id).status == "pending"

    assert {:ok, _} =
             Notifications.publish_admin_report(report.id, skip_permissions: true, deliver: false)

    assert length(report_logs(report.id)) == 1
  end

  property "report text is lossless and exact retries retain its persisted identity" do
    check all(text <- string(:printable, min_length: 1, max_length: 1000), max_runs: 12) do
      key = Ecto.UUID.generate()
      attrs = %{subject: "Report", body: text}
      assert {:ok, first} = Notifications.record_admin_report(key, attrs, skip_permissions: true)
      assert {:ok, second} = Notifications.record_admin_report(key, attrs, skip_permissions: true)
      assert second.id == first.id
      assert second.body == text
    end
  end

  defp record_report(
         attrs \\ %{subject: "Report", body: "All affected entries including zero grants"}
       ) do
    Notifications.record_admin_report(Ecto.UUID.generate(), attrs, skip_permissions: true)
  end

  defp report_logs(report_id) do
    Repo.all(
      from l in NotificationLog,
        where: l.admin_report_id == ^report_id,
        order_by: l.recipient_ref_id
    )
  end

  defp smtp_config do
    %ChannelConfig{}
    |> ChannelConfig.changeset(%{
      name: "Report SMTP",
      provider: "email:smtp",
      kind: "retrieval",
      url: "smtp://localhost",
      token: "synthetic-report-token",
      enabled: true
    })
    |> Repo.insert!()
  end
end
