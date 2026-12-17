defmodule Zaq.Repo.Migrations.AddTrackedIngestJobInput do
  use Ecto.Migration

  def change do
    alter table(:ingest_jobs) do
      add :root_job_id, :bigint
      add :index_input, :map
    end

    create unique_index(:ingest_jobs, [:root_job_id])
  end
end
