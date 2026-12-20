for {module, filename} <- [
      {Zaq.Repo.Migrations.CreateNotificationLogs, "20260322155641_create_notification_logs.exs"},
      {Zaq.Repo.Migrations.AddDurableAdminReports,
       "20261115140000_add_durable_admin_reports.exs"},
      {Zaq.Repo.Migrations.AddStorageMountUpgradeRuns,
       "20261116090000_add_storage_mount_upgrade_runs.exs"}
    ] do
  unless Code.ensure_loaded?(module) do
    Code.require_file(Path.expand("../../../../priv/repo/migrations/#{filename}", __DIR__))
  end
end

defmodule Zaq.Storage.MountUpgrade.RunMigrationTest do
  use Zaq.DataCase, async: false

  alias Zaq.Repo.Migrations.{
    AddDurableAdminReports,
    AddStorageMountUpgradeRuns,
    CreateNotificationLogs
  }

  alias Zaq.Storage.MountUpgrade.Run

  @prefix "mount_upgrade_run_migration"
  @version 20_261_116_090_000
  @opts [prefix: @prefix, log: false, migration_lock: false]

  setup do
    Repo.query!("CREATE SCHEMA #{@prefix}")
    :ok = Ecto.Migrator.up(Repo, 20_260_322_155_641, CreateNotificationLogs, @opts)
    :ok = Ecto.Migrator.up(Repo, 20_261_115_140_000, AddDurableAdminReports, @opts)
    :ok = Ecto.Migrator.up(Repo, @version, AddStorageMountUpgradeRuns, @opts)
    :ok
  end

  test "empty rollback retains the Engine report schema" do
    assert :ok = Ecto.Migrator.down(Repo, @version, AddStorageMountUpgradeRuns, @opts)

    assert [["notification_admin_reports"]] =
             Repo.query!(
               "SELECT table_name FROM information_schema.tables WHERE table_schema = $1 AND table_name = 'notification_admin_reports'",
               [@prefix]
             ).rows
  end

  test "rollback refuses loss of structured facts in the migration's own schema" do
    run =
      %Run{}
      |> change(
        producer_key: "storage-mount-identity/v1",
        snapshot_fingerprint: String.duplicate("a", 64),
        facts: %{"original" => "complete facts"}
      )
      |> Repo.insert!(prefix: @prefix)

    assert_raise Postgrex.Error, ~r/cannot remove recorded mount-upgrade facts/, fn ->
      Ecto.Migrator.down(Repo, @version, AddStorageMountUpgradeRuns, @opts)
    end

    assert Repo.get!(Run, run.id, prefix: @prefix).facts == %{"original" => "complete facts"}
  end
end
