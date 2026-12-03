defmodule Zaq.Repo.Migrations.AddHttpAuthorizationScheme do
  use Ecto.Migration

  def change do
    alter table(:http_credential_providers) do
      add :authorization_scheme, :string
      add :access_scope, :string, null: false, default: "shared"
    end

    alter table(:connect_credentials) do
      add :access_scope, :string, null: false, default: "shared"
    end
  end
end
