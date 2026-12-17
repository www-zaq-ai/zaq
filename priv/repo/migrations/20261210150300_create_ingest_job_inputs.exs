defmodule Zaq.Repo.Migrations.CreateIngestJobInputs do
  use Ecto.Migration

  def change do
    create table(:ingest_job_inputs, primary_key: false) do
      add :root_job_id, references(:oban_jobs, type: :bigint, on_delete: :delete_all),
        primary_key: true

      add :payload, :map, null: false
    end
  end
end
