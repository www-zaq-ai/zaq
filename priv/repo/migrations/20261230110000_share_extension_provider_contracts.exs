defmodule Zaq.Repo.Migrations.ShareExtensionProviderContracts do
  use Ecto.Migration

  def up do
    execute "LOCK TABLE extension_provider_contracts IN ACCESS EXCLUSIVE MODE"

    # Conflicting historical digests reserve the key/version without choosing a winner.
    execute """
    CREATE TEMP TABLE shared_provider_pins ON COMMIT DROP AS
    SELECT key, CASE WHEN min(digest) = max(digest) THEN min(digest) ELSE 'conflict' END AS digest
    FROM extension_provider_contracts, LATERAL jsonb_each_text(contracts) AS pin(key, digest)
    GROUP BY key
    """

    execute "DELETE FROM extension_provider_contracts"

    execute """
    ALTER TABLE extension_provider_contracts
      DROP COLUMN owner,
      ADD COLUMN id integer PRIMARY KEY CHECK (id = 1)
    """

    execute """
    INSERT INTO extension_provider_contracts (id, contracts)
    SELECT 1, COALESCE(jsonb_object_agg(key, digest), '{}'::jsonb) FROM shared_provider_pins
    """
  end

  def down do
    raise "Shared provider contract pins cannot be split back into installation owners"
  end
end
