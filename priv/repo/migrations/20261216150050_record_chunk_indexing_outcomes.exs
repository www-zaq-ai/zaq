defmodule Zaq.Repo.Migrations.RecordChunkIndexingOutcomes do
  use Ecto.Migration

  def up do
    alter table(:ingest_chunk_jobs) do
      add :indexed_at, :utc_datetime_usec
    end

    flush()

    execute """
    DO $$
    BEGIN
      IF EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = current_schema()
          AND table_name = 'ingest_chunk_jobs' AND column_name = 'status'
      ) THEN
        UPDATE ingest_chunk_jobs SET indexed_at = updated_at WHERE status = 'completed';
      END IF;

      IF to_regclass('chunks') IS NOT NULL THEN
        UPDATE ingest_chunk_jobs AS prepared
        SET indexed_at = prepared.updated_at
        FROM ingest_jobs AS run
        JOIN documents AS document ON document.id = run.document_id
        JOIN chunks AS indexed ON indexed.document_id = document.id
        WHERE prepared.ingest_job_id = run.id
          AND document.chunk_refresh_id = run.id
          AND indexed.chunk_index = prepared.chunk_index
          AND prepared.indexed_at IS NULL;
      END IF;
    END
    $$
    """
  end

  def down do
    alter table(:ingest_chunk_jobs) do
      remove :indexed_at
    end
  end
end
