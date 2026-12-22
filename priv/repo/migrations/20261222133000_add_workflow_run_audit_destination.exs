defmodule Zaq.Repo.Migrations.AddWorkflowRunAuditDestination do
  use Ecto.Migration

  def change do
    alter table(:workflow_runs) do
      add :audit_destination, :string, default: "database", null: false
    end
  end
end
