defmodule Zaq.Repo.Migrations.AddStorageMountIdentity do
  use Ecto.Migration

  def up do
    create table(:storage_mounts, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :root_path, :text, null: false

      timestamps(type: :utc_datetime)
    end

    create unique_index(:storage_mounts, [:root_path])

    alter table(:storage_entries) do
      add :mount_id, references(:storage_mounts, type: :binary_id, on_delete: :restrict)
    end

    drop index(:storage_entries, [:volume, :relative_path],
           name: :storage_entries_active_path_index
         )

    create unique_index(:storage_entries, [:volume, :relative_path],
             where: "deleted_at IS NULL AND mount_id IS NULL",
             name: :storage_entries_active_path_index
           )

    create unique_index(:storage_entries, [:mount_id, :relative_path],
             where: "deleted_at IS NULL AND mount_id IS NOT NULL",
             name: :storage_entries_active_mount_path_index
           )

    create unique_index(:storage_entries, [:id, :mount_id])

    execute """
    ALTER TABLE #{qualified_table("storage_entries")}
    ADD CONSTRAINT storage_entries_parent_mount_fkey
    FOREIGN KEY (parent_id, mount_id)
    REFERENCES #{qualified_table("storage_entries")} (id, mount_id)
    DEFERRABLE INITIALLY IMMEDIATE
    """
  end

  def down do
    execute """
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM #{qualified_table("storage_entries")} WHERE mount_id IS NOT NULL) THEN
        RAISE EXCEPTION 'Cannot discard populated Storage mount ownership; restore a coordinated backup';
      END IF;
    END $$;
    """

    execute """
    ALTER TABLE #{qualified_table("storage_entries")}
    DROP CONSTRAINT storage_entries_parent_mount_fkey
    """

    drop index(:storage_entries, [:id, :mount_id])

    drop index(:storage_entries, [:mount_id, :relative_path],
           name: :storage_entries_active_mount_path_index
         )

    drop index(:storage_entries, [:volume, :relative_path],
           name: :storage_entries_active_path_index
         )

    alter table(:storage_entries) do
      remove :mount_id
    end

    create unique_index(:storage_entries, [:volume, :relative_path],
             where: "deleted_at IS NULL",
             name: :storage_entries_active_path_index
           )

    drop table(:storage_mounts)
  end

  defp qualified_table(name) do
    schema = String.replace(prefix() || "public", "\"", "\"\"")
    "\"#{schema}\".\"#{name}\""
  end
end
