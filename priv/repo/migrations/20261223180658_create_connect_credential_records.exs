defmodule Zaq.Repo.Migrations.CreateConnectCredentialRecords do
  use Ecto.Migration

  def up do
    create table(:connect_credential_records) do
      add :credential_id, references(:connect_credentials, on_delete: :delete_all), null: false
      add :namespace, :string, size: 512, null: false
      add :key_digest, :binary, null: false
      add :value_digest, :binary, null: false
      add :ciphertext, :text, null: false

      timestamps(type: :utc_datetime)
    end

    create unique_index(:connect_credential_records, [:credential_id, :namespace, :key_digest],
             name: :credential_records_address_index
           )

    create constraint(:connect_credential_records, :credential_records_protected_digests,
             check: "octet_length(key_digest) = 32 AND octet_length(value_digest) = 32"
           )
  end

  def down do
    execute "LOCK TABLE connect_credential_records IN ACCESS EXCLUSIVE MODE"

    execute """
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM connect_credential_records) THEN
        RAISE EXCEPTION 'Cannot remove populated connector credential records';
      END IF;
    END $$;
    """

    drop table(:connect_credential_records)
  end
end
