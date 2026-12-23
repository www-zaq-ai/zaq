defmodule Zaq.Repo.Migrations.AddTriggerExecutionSettings do
  use Ecto.Migration

  def change do
    alter table(:triggers) do
      add :execution_mode, :string, null: false, default: "persisted"
      add :audit_destination, :string
    end
  end
end
