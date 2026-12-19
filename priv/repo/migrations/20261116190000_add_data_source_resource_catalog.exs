defmodule Zaq.Repo.Migrations.AddDataSourceResourceCatalog do
  use Ecto.Migration

  def up do
    create table(:data_source_resources, primary_key: false) do
      add :provider, :string, primary_key: true, null: false

      add :config_id, references(:channel_configs, on_delete: :restrict),
        primary_key: true,
        null: false

      add :native_id, :text, primary_key: true, null: false
      add :kind, :string, null: false
      add :parent_ids, {:array, :text}
      add :root, :boolean, null: false, default: false
      add :complete, :boolean, null: false, default: false
      add :revision, :text, null: false
      add :deleted_at, :utc_datetime
      timestamps(type: :utc_datetime)
    end

    create constraint(:data_source_resources, :data_source_resources_kind,
             check: "kind IN ('file', 'folder')"
           )

    create constraint(:data_source_resources, :data_source_resources_shape,
             check: """
             (NOT root OR (kind = 'folder' AND parent_ids IS NOT DISTINCT FROM ARRAY[]::text[]))
             AND (NOT complete OR (parent_ids IS NOT NULL AND (root OR cardinality(parent_ids) > 0)))
             AND (root OR parent_ids IS DISTINCT FROM ARRAY[]::text[])
             AND (deleted_at IS NULL OR NOT complete)
             """
           )
  end

  def down do
    schema = String.replace(prefix() || "public", "\"", "\"\"")

    execute """
    DO $$ BEGIN
      IF EXISTS (SELECT 1 FROM "#{schema}".data_source_resources) THEN
        RAISE EXCEPTION 'cannot remove recorded data-source resource facts';
      END IF;
    END $$;
    """

    drop table(:data_source_resources)
  end
end
