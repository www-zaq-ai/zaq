defmodule Zaq.Repo.Migrations.AddWorkflowLock do
  use Ecto.Migration

  def change do
    alter table(:workflows) do
      add :locked, :boolean, null: false, default: false
    end
  end
end
