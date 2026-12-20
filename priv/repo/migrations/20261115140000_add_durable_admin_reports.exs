defmodule Zaq.Repo.Migrations.AddDurableAdminReports do
  use Ecto.Migration

  def up do
    create table(:notification_admin_reports) do
      add :version, :integer, null: false, default: 1
      add :report_key, :text, null: false
      add :subject, :text, null: false
      add :body, :text, null: false
      add :status, :string, null: false, default: "pending"
      timestamps(type: :utc_datetime)
    end

    create unique_index(:notification_admin_reports, [:version, :report_key])

    create constraint(:notification_admin_reports, :admin_report_status,
             check: "status IN ('pending', 'published')"
           )

    alter table(:notification_logs) do
      add :admin_report_id, references(:notification_admin_reports, on_delete: :restrict)
    end

    create unique_index(
             :notification_logs,
             [:admin_report_id, :recipient_ref_type, :recipient_ref_id],
             name: :notification_admin_report_recipient,
             where: "admin_report_id IS NOT NULL"
           )

    create constraint(:notification_logs, :admin_report_user_recipient,
             check:
               "admin_report_id IS NULL OR (recipient_ref_type IS NOT NULL AND recipient_ref_type = 'user' AND recipient_ref_id IS NOT NULL AND recipient_ref_id > 0)"
           )
  end

  def down do
    schema = String.replace(prefix() || "public", "\"", "\"\"")

    execute """
    DO $$ BEGIN
      IF EXISTS (SELECT 1 FROM "#{schema}".notification_admin_reports) THEN
        RAISE EXCEPTION 'Refusing to discard persisted admin reports; preserve their audit data before rollback';
      END IF;
    END $$;
    """

    drop constraint(:notification_logs, :admin_report_user_recipient)

    drop index(:notification_logs, [:admin_report_id, :recipient_ref_type, :recipient_ref_id],
           name: :notification_admin_report_recipient
         )

    alter table(:notification_logs) do
      remove :admin_report_id
    end

    drop table(:notification_admin_reports)
  end
end
