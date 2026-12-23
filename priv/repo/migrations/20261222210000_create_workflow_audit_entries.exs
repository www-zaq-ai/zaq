defmodule Zaq.Repo.Migrations.CreateWorkflowAuditEntries do
  use Ecto.Migration

  def change do
    create table(:workflow_audit_entries, primary_key: false) do
      add :run_id, :binary_id, primary_key: true
      add :sequence, :bigint, primary_key: true
      add :workflow_id, references(:workflows, type: :binary_id), null: false
      add :incarnation, :binary_id, null: false
      add :changes, {:array, :map}, null: false
      add :recorded_at, :utc_datetime_usec, null: false
    end

    create index(:workflow_audit_entries, [:workflow_id])
  end
end
