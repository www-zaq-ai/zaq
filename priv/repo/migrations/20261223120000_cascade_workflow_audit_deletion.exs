defmodule Zaq.Repo.Migrations.CascadeWorkflowAuditDeletion do
  use Ecto.Migration

  def change do
    alter table(:workflow_audit_entries) do
      modify :workflow_id, references(:workflows, type: :binary_id, on_delete: :delete_all),
        from: references(:workflows, type: :binary_id)
    end
  end
end
