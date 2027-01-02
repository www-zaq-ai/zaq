defmodule Zaq.Repo.Migrations.UnifyPeoplePermissions do
  use Ecto.Migration

  @legacy_keys "'access_profile', 'edit_profile', 'manage_credentials', 'access_message_history', 'share_conversations'"
  @definition_index :people_permission_grants_definition_unique

  def up do
    create table(:people_permissions) do
      add :source, :string, null: false
      add :key, :string, size: 128, null: false
      add :label, :string, size: 128, null: false
      add :description, :string, size: 512, null: false
      add :category, :string, size: 128, null: false
      add :display_order, :bigint, null: false
      add :available, :boolean, null: false
      timestamps(type: :utc_datetime)
    end

    create constraint(:people_permissions, :people_permissions_source_identity,
             check: """
             (source = 'native' AND available AND key ~ '^[a-z][a-z0-9_]*$') OR
             (source = 'gateway' AND key ~ '^gateway([.][a-z][a-z0-9_]{0,31}){2,7}$')
             """
           )

    create constraint(:people_permissions, :people_permissions_order_range,
             check: "display_order BETWEEN 0 AND 4294967295"
           )

    create unique_index(:people_permissions, [:source, :key])

    execute """
    INSERT INTO people_permissions
      (source, key, label, description, category, display_order, available, inserted_at, updated_at)
    SELECT 'native', key, label, '', 'People', display_order, true, now(), now()
    FROM (VALUES
      ('access_profile', 'Access profile', 0),
      ('edit_profile', 'Edit profile', 1),
      ('manage_credentials', 'Manage credentials', 2),
      ('access_message_history', 'Access message history', 3),
      ('share_conversations', 'Share conversations', 4)
    ) AS native(key, label, display_order)
    """

    alter table(:people_permission_grants) do
      add :permission_id, references(:people_permissions, on_delete: :delete_all)
    end

    execute """
    UPDATE people_permission_grants AS g
    SET permission_id = definition.id
    FROM people_permissions AS definition
    WHERE definition.source = 'native' AND definition.key = g.permission
    """

    execute "ALTER TABLE people_permission_grants ALTER COLUMN permission_id SET NOT NULL"

    create unique_index(:people_permission_grants, [:scope_id, :permission_id],
             name: @definition_index
           )

    create index(:people_permission_grants, [:permission_id])

    drop index(:people_permission_grants, [:scope_id, :permission],
           name: :people_permission_grants_team_unique
         )

    drop constraint(:people_permission_grants, :people_permission_grants_permission_check)

    alter table(:people_permission_grants) do
      remove :permission
    end
  end

  def down do
    execute "LOCK TABLE people_permission_grants, people_permissions IN ACCESS EXCLUSIVE MODE"

    execute fn ->
      if repo().query!(
           "SELECT 1 FROM people_permissions WHERE source <> 'native' OR key NOT IN (#{@legacy_keys}) LIMIT 1"
         ).num_rows > 0 do
        raise Ecto.MigrationError,
              "Cannot downgrade the unified People permission catalog: it contains definitions the legacy schema cannot represent"
      end
    end

    alter table(:people_permission_grants) do
      add :permission, :string
    end

    execute """
    UPDATE people_permission_grants AS g
    SET permission = definition.key
    FROM people_permissions AS definition
    WHERE g.permission_id = definition.id
    """

    execute "ALTER TABLE people_permission_grants ALTER COLUMN permission SET NOT NULL"

    create constraint(:people_permission_grants, :people_permission_grants_permission_check,
             check: "permission IN (#{@legacy_keys})"
           )

    create unique_index(:people_permission_grants, [:scope_id, :permission],
             where: "scope_type = 'team'",
             name: :people_permission_grants_team_unique
           )

    drop index(:people_permission_grants, [:scope_id, :permission_id], name: @definition_index)
    drop index(:people_permission_grants, [:permission_id])

    alter table(:people_permission_grants) do
      remove :permission_id
    end

    drop table(:people_permissions)
  end
end
