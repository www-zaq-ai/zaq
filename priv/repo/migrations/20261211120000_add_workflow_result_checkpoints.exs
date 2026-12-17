defmodule Zaq.Repo.Migrations.AddWorkflowResultCheckpoints do
  use Ecto.Migration

  def change do
    alter table(:workflow_action_results) do
      add :result_checkpoint, :map
    end
  end
end
