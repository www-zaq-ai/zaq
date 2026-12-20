defmodule Zaq.Engine.Notifications.AdminReportConcurrencyTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  import Zaq.AccountsFixtures

  alias Ecto.Adapters.SQL.Sandbox
  alias Zaq.Accounts
  alias Zaq.Engine.Notifications
  alias Zaq.Engine.Notifications.{AdminReport, NotificationLog}
  alias Zaq.Repo

  test "concurrent record and publish retries create one immutable report and receipt per user" do
    Sandbox.unboxed_run(Repo, fn ->
      admin = admin_fixture()
      key = "concurrent-#{Ecto.UUID.generate()}"

      on_exit(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          report_ids = Repo.all(from r in AdminReport, where: r.report_key == ^key, select: r.id)
          Repo.delete_all(from l in NotificationLog, where: l.admin_report_id in ^report_ids)
          Repo.delete_all(from r in AdminReport, where: r.id in ^report_ids)
          Accounts.delete_user(admin)
        end)
      end)

      tasks =
        for _runner <- 1..4 do
          Task.async(fn ->
            Sandbox.unboxed_run(Repo, fn ->
              {:ok, report} =
                Notifications.record_admin_report(
                  key,
                  %{subject: "Report", body: "Complete list"},
                  skip_permissions: true
                )

              {:ok, result} =
                Notifications.publish_admin_report(report.id,
                  skip_permissions: true,
                  deliver: false
                )

              {report.id, result.notification_log_ids}
            end)
          end)
        end

      results = Enum.map(tasks, &Task.await(&1, 15_000))
      assert length(Enum.uniq(results)) == 1
      [{report_id, ids} | _] = results
      assert Repo.aggregate(from(r in AdminReport, where: r.report_key == ^key), :count) == 1

      assert Repo.aggregate(
               from(l in NotificationLog,
                 where: l.admin_report_id == ^report_id and l.recipient_ref_id == ^admin.id
               ),
               :count
             ) == 1

      assert Enum.sort(ids) ==
               Enum.sort(
                 Repo.all(
                   from l in NotificationLog,
                     where: l.admin_report_id == ^report_id,
                     select: l.id
                 )
               )
    end)
  end
end
