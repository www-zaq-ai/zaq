defmodule Zaq.Repo.Migrations.CreateExtensionProviderContracts do
  use Ecto.Migration

  def change do
    create table(:extension_provider_contracts, primary_key: false) do
      add :owner, :uuid, primary_key: true
      add :contracts, :map, null: false, default: %{}
    end
  end
end
