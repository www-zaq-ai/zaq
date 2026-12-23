defmodule Zaq.Repo.Migrations.AddWorkflowRunOwnership do
  use Ecto.Migration

  def change do
    alter table(:workflow_runs) do
      add :execution_attempt, :uuid
    end
  end
end
