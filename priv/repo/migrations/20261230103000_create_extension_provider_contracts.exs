defmodule Zaq.Repo.Migrations.CreateExtensionProviderContracts do
  use Ecto.Migration

  def change do
    create table(:extension_provider_contracts, primary_key: false) do
      add :id, :integer, primary_key: true
      add :contracts, :map, null: false, default: %{}
    end

    create constraint(:extension_provider_contracts, :extension_provider_contracts_id_check,
             check: "id = 1"
           )
  end
end
