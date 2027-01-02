defmodule Zaq.Repo.Migrations.FenceExtensionPermissionPublications do
  use Ecto.Migration

  def up do
    execute "CREATE SEQUENCE extension_provider_publication_generation AS bigint"

    alter table(:extension_provider_contracts) do
      add :publication_generation, :bigint, default: 0, null: false
    end
  end

  def down do
    alter table(:extension_provider_contracts) do
      remove :publication_generation
    end

    execute "DROP SEQUENCE extension_provider_publication_generation"
  end
end
