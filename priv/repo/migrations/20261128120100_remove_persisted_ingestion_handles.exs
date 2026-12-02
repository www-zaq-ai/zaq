defmodule Zaq.Repo.Migrations.RemovePersistedIngestionHandles do
  use Ecto.Migration

  def up do
    execute("""
    UPDATE documents
    SET metadata = metadata - 'materialization_handle'
    WHERE source LIKE 'data_source/%' AND metadata ? 'materialization_handle'
    """)

    execute("""
    UPDATE ingest_jobs
    SET source_record = source_record - 'materialization_handle'
    WHERE file_path LIKE 'data_source/%' AND source_record ? 'materialization_handle'
    """)
  end

  def down, do: :ok
end
