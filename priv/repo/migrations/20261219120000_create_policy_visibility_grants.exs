defmodule Zaq.Repo.Migrations.CreatePolicyVisibilityGrants do
  use Ecto.Migration

  def change do
    create table(:policy_visibility_grants) do
      add :scope, :string, null: false
      add :resource_type, :text, null: false
      add :resource_id, :text
      add :person_id, references(:people, on_delete: :delete_all)
      add :team_id, references(:teams, on_delete: :delete_all)
      timestamps(type: :utc_datetime)
    end

    create constraint(:policy_visibility_grants, :policy_visibility_grants_scope_check,
             check: """
             (scope = 'resource' AND resource_id IS NOT NULL AND num_nonnulls(person_id, team_id) = 1)
             OR (scope = 'resource_type' AND resource_id IS NULL AND person_id IS NULL AND team_id IS NOT NULL)
             """
           )

    create unique_index(:policy_visibility_grants, [:person_id, :resource_type, :resource_id],
             where: "scope = 'resource' AND person_id IS NOT NULL",
             name: :policy_visibility_grants_person_resource_unique
           )

    create unique_index(:policy_visibility_grants, [:team_id, :resource_type, :resource_id],
             where: "scope = 'resource' AND team_id IS NOT NULL",
             name: :policy_visibility_grants_team_resource_unique
           )

    create unique_index(:policy_visibility_grants, [:team_id, :resource_type],
             where: "scope = 'resource_type'",
             name: :policy_visibility_grants_team_type_unique
           )
  end
end
