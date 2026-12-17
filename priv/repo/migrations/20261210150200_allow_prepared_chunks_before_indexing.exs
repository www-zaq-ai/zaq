defmodule Zaq.Repo.Migrations.AllowPreparedChunksBeforeIndexing do
  use Ecto.Migration

  def up do
    execute "ALTER TABLE ingest_chunk_jobs ALTER COLUMN document_id DROP NOT NULL"
  end

  def down do
    execute "DELETE FROM ingest_chunk_jobs WHERE document_id IS NULL"
    execute "ALTER TABLE ingest_chunk_jobs ALTER COLUMN document_id SET NOT NULL"
  end
end
