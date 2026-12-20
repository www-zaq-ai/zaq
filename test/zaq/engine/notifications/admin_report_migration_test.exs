unless Code.ensure_loaded?(Zaq.Repo.Migrations.CreateNotificationLogs) do
  Code.require_file(
    "../../../../priv/repo/migrations/20260322155641_create_notification_logs.exs",
    __DIR__
  )
end

unless Code.ensure_loaded?(Zaq.Repo.Migrations.AddDurableAdminReports) do
  Code.require_file(
    "../../../../priv/repo/migrations/20261115140000_add_durable_admin_reports.exs",
    __DIR__
  )
end

defmodule Zaq.Engine.Notifications.AdminReportMigrationTest do
  use Zaq.DataCase, async: false

  alias Zaq.Engine.Notifications.AdminReport
  alias Zaq.Repo.Migrations.{AddDurableAdminReports, CreateNotificationLogs}

  @prefix "admin_report_migration"
  @version 20_261_115_140_000
  @opts [prefix: @prefix, log: false, migration_lock: false]

  setup do
    Repo.query!("CREATE SCHEMA #{@prefix}")
    :ok = Ecto.Migrator.up(Repo, 20_260_322_155_641, CreateNotificationLogs, @opts)
    :ok = Ecto.Migrator.up(Repo, @version, AddDurableAdminReports, @opts)
    :ok
  end

  test "an empty migration rolls back without changing ordinary notification logs" do
    assert :ok = Ecto.Migrator.down(Repo, @version, AddDurableAdminReports, @opts)

    assert [["notification_logs"]] =
             Repo.query!(
               "SELECT table_name FROM information_schema.tables WHERE table_schema = $1 AND table_name = 'notification_logs'",
               [@prefix]
             ).rows
  end

  test "rollback refuses to discard durable report text in the migration's own schema" do
    report =
      %AdminReport{}
      |> change(%{report_key: "retained", subject: "Report", body: "Full list"})
      |> Repo.insert!(prefix: @prefix)

    assert_raise Postgrex.Error, ~r/Refusing to discard persisted admin reports/, fn ->
      Ecto.Migrator.down(Repo, @version, AddDurableAdminReports, @opts)
    end

    assert Repo.get!(AdminReport, report.id, prefix: @prefix).body == "Full list"
  end
end
