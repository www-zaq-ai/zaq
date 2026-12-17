defmodule Zaq.Repo.Migrations.LinkIngestChunkObanJobs do
  use Ecto.Migration

  def up do
    alter table(:ingest_chunk_jobs) do
      add :oban_job_id, references(:oban_jobs, type: :bigint, on_delete: :nilify_all)
    end

    flush()

    execute """
    UPDATE ingest_chunk_jobs AS chunk
    SET oban_job_id = (
      SELECT worker.id FROM oban_jobs AS worker
      WHERE worker.worker = 'Zaq.Ingestion.IngestChunkWorker'
        AND worker.meta->>'tracking_version' = '1'
        AND worker.meta->>'parent_job_id' = run.root_job_id::text
        AND worker.args->>'version' = '2'
        AND worker.args->>'job_id' = run.id::text
        AND worker.args->>'chunk_job_id' = chunk.id::text
    )
    FROM ingest_jobs AS run
    WHERE chunk.ingest_job_id = run.id AND run.root_job_id IS NOT NULL
    """

    create unique_index(:ingest_chunk_jobs, [:oban_job_id])

    create index(:oban_jobs, [:id],
             name: :oban_jobs_retention_hold_index,
             where: "meta->>'retention_hold' = 'true'"
           )

    execute """
    UPDATE oban_jobs AS worker
    SET meta = jsonb_set(worker.meta, '{retention_hold}', 'true')
    FROM ingest_jobs AS run
    WHERE worker.id = run.root_job_id
      AND worker.worker = 'Zaq.Ingestion.IngestWorker'
      AND worker.meta->>'tracking_version' = '1'
      AND worker.args->>'version' = '2'
      AND run.status IN ('pending', 'processing')
    """
  end

  def down do
    drop index(:oban_jobs, [:id], name: :oban_jobs_retention_hold_index)

    alter table(:ingest_chunk_jobs) do
      remove :oban_job_id
    end
  end
end
