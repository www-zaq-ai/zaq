defmodule Zaq.Repo.Migrations.AddHttpAuthorizationScheme do
  use Ecto.Migration

  def change do
    alter table(:http_credential_providers) do
      add :authorization_scheme, :string
      add :gateway_managed, :boolean, null: false, default: false
    end

    alter table(:connect_credentials) do
      add :gateway_managed, :boolean, null: false, default: false
    end
  end
end
