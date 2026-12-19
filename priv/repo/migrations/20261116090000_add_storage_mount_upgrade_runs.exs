defmodule Zaq.Repo.Migrations.AddStorageMountUpgradeRuns do
  use Ecto.Migration

  def up do
    create table(:storage_mount_upgrade_runs, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :version, :integer, null: false, default: 1
      add :producer_key, :text, null: false
      add :snapshot_fingerprint, :text, null: false
      add :facts, :map, null: false
      add :admin_report_id, references(:notification_admin_reports, on_delete: :restrict)
      timestamps(type: :utc_datetime)
    end

    create unique_index(:storage_mount_upgrade_runs, [:producer_key, :version])

    create constraint(:storage_mount_upgrade_runs, :storage_mount_upgrade_runs_version,
             check: "version = 1"
           )

    create constraint(:storage_mount_upgrade_runs, :storage_mount_upgrade_runs_fingerprint,
             check: "snapshot_fingerprint ~ '^[0-9a-f]{64}$'"
           )

    create constraint(:storage_mount_upgrade_runs, :storage_mount_upgrade_runs_facts,
             check: "jsonb_typeof(facts) = 'object'"
           )
  end

  def down do
    schema = String.replace(prefix() || "public", "\"", "\"\"")

    execute """
    DO $$ BEGIN
      IF EXISTS (SELECT 1 FROM "#{schema}".storage_mount_upgrade_runs) THEN
        RAISE EXCEPTION 'cannot remove recorded mount-upgrade facts';
      END IF;
    END $$;
    """

    drop table(:storage_mount_upgrade_runs)
  end
end
