defmodule Zaq.Repo.Migrations.RemoveMirroredIngestionState do
  use Ecto.Migration

  def up do
    execute """
    UPDATE ingest_jobs
    SET total_chunks = CASE WHEN total_chunks = 0 THEN coalesce(chunks_count, 0) ELSE total_chunks END,
        ingested_chunks = greatest(ingested_chunks, coalesce(chunks_count, 0))
    WHERE coalesce(chunks_count, 0) > ingested_chunks
       OR (total_chunks = 0 AND coalesce(chunks_count, 0) > 0)
    """

    execute """
    UPDATE ingest_jobs AS run
    SET failed_chunk_indices = errors.indices,
        failed_chunks = cardinality(errors.indices)
    FROM (
      SELECT ingest_job_id,
             coalesce(array_agg(chunk_index ORDER BY chunk_index) FILTER (
               WHERE status = 'failed_final' AND indexed_at IS NULL
             ), '{}') AS indices
      FROM ingest_chunk_jobs
      GROUP BY ingest_job_id
    ) AS errors
    WHERE run.id = errors.ingest_job_id
    """

    execute """
    UPDATE ingest_chunk_jobs AS chunk
    SET document_id = run.document_id
    FROM ingest_jobs AS run
    WHERE run.id = chunk.ingest_job_id AND run.document_id IS NOT NULL AND chunk.document_id IS NULL
    """

    drop index(:ingest_chunk_jobs, [:status])

    alter table(:ingest_chunk_jobs) do
      remove :status
      remove :attempts
    end

    alter table(:ingest_jobs) do
      remove :chunks_count
    end
  end

  def down do
    alter table(:ingest_jobs) do
      add :chunks_count, :integer, default: 0
    end

    alter table(:ingest_chunk_jobs) do
      add :status, :string, default: "pending", null: false
      add :attempts, :integer, default: 0, null: false
    end

    create index(:ingest_chunk_jobs, [:status])

    flush()

    execute "UPDATE ingest_jobs SET chunks_count = ingested_chunks"

    execute """
    UPDATE ingest_chunk_jobs AS chunk
    SET status = CASE
          WHEN chunk.chunk_index = ANY(run.failed_chunk_indices) THEN 'failed_final'
          WHEN chunk.indexed_at IS NOT NULL THEN 'completed'
          ELSE 'pending'
        END
    FROM ingest_jobs AS run
    WHERE run.id = chunk.ingest_job_id
    """
  end
end
