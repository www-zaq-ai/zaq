defmodule Zaq.Repo.Migrations.CreatePolicyVisibilityAudits do
  use Ecto.Migration

  def change do
    create table(:policy_visibility_audits) do
      add :grant_id, :bigint, null: false
      add :actor_id, :bigint, null: false
      add :operation, :string, null: false
      add :scope, :string, null: false
      add :resource_type, :text, null: false
      add :resource_id, :text
      add :person_id, :bigint
      add :team_id, :bigint
      timestamps(type: :utc_datetime, updated_at: false)
    end

    create unique_index(:policy_visibility_audits, [:grant_id, :operation])
  end
end
