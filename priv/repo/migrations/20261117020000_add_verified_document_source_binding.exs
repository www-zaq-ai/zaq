defmodule Zaq.Repo.Migrations.AddVerifiedDocumentSourceBinding do
  use Ecto.Migration

  def up do
    alter table(:documents) do
      add :source_policy_type, :text
      add :source_policy_id, :text
      add :source_kind, :text
      add :source_provider, :text
      add :source_config_id, :text
      add :source_native_id, :text
    end

    create constraint(:documents, :documents_verified_source_binding,
             check: """
             (source_policy_type IS NULL AND source_policy_id IS NULL AND source_kind IS NULL
              AND source_provider IS NULL AND source_config_id IS NULL AND source_native_id IS NULL)
             OR
             (source_policy_type IS NOT NULL AND source_policy_id IS NOT NULL
              AND source_kind IS NOT NULL AND source_kind = 'file'
              AND source_provider IS NOT NULL AND source_config_id IS NOT NULL AND source_native_id IS NOT NULL
              AND source_policy_type IN ('storage_entry', 'data_source')
              AND source_provider IN ('disk', 'google_drive', 'sharepoint')
              AND octet_length(source_policy_id) BETWEEN 1 AND 2337
              AND octet_length(source_provider) BETWEEN 1 AND 255
              AND octet_length(source_native_id) BETWEEN 1 AND 2048
              AND source_config_id ~ '^[1-9][0-9]{0,18}$'
              AND source_config_id::numeric <= 9223372036854775807)
             """
           )
  end

  def down do
    schema = String.replace(prefix() || "public", "\"", "\"\"")

    execute """
    DO $$ BEGIN
      IF EXISTS (SELECT 1 FROM "#{schema}".documents WHERE source_policy_type IS NOT NULL
                 OR source_policy_id IS NOT NULL OR source_kind IS NOT NULL
                 OR source_provider IS NOT NULL OR source_config_id IS NOT NULL
                 OR source_native_id IS NOT NULL) THEN
        RAISE EXCEPTION 'cannot remove verified document source bindings';
      END IF;
    END $$;
    """

    drop constraint(:documents, :documents_verified_source_binding)

    alter table(:documents) do
      remove :source_policy_type
      remove :source_policy_id
      remove :source_kind
      remove :source_provider
      remove :source_config_id
      remove :source_native_id
    end
  end
end
