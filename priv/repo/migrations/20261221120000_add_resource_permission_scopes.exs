defmodule Zaq.Repo.Migrations.AddResourcePermissionScopes do
  use Ecto.Migration

  def up do
    alter table(:resource_permissions) do
      add :scope, :string, null: false, default: "resource"
      modify :resource_id, :string, null: true
    end

    create constraint(:resource_permissions, :resource_permissions_scope_check,
             check: """
             (scope = 'resource' AND resource_id IS NOT NULL)
             OR (scope = 'resource_type' AND resource_id IS NULL AND person_id IS NULL
                 AND team_id IS NOT NULL AND source_key = 'manual'
                 AND access_rights = ARRAY['read']::varchar[]
                 AND resource_type IN ('person', 'user', 'ai_provider_credential',
                                       'channel_config', 'incoming_message_routing_rule'))
             """
           )

    create unique_index(:resource_permissions, [:resource_type, :team_id],
             where: "scope = 'resource_type'",
             name: :uix_resource_perm_team_type
           )
  end

  def down do
    execute "LOCK TABLE resource_permissions IN ACCESS EXCLUSIVE MODE"

    execute """
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM resource_permissions WHERE scope = 'resource_type') THEN
        RAISE EXCEPTION 'Revoke type-wide resource grants before rolling back their schema';
      END IF;
    END
    $$;
    """

    drop index(:resource_permissions, [:resource_type, :team_id],
           name: :uix_resource_perm_team_type
         )

    drop constraint(:resource_permissions, :resource_permissions_scope_check)

    alter table(:resource_permissions) do
      modify :resource_id, :string, null: false
      remove :scope
    end
  end
end
