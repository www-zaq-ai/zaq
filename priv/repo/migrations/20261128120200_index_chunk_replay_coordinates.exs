defmodule Zaq.Repo.Migrations.IndexChunkReplayCoordinates do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def up do
    if chunks_exist?() do
      if invalid_index?("chunks_document_id_chunk_index_index") do
        drop_if_exists index(:chunks, [:document_id, :chunk_index], concurrently: true)
      end

      create_if_not_exists index(:chunks, [:document_id, :chunk_index], concurrently: true)
      drop_if_exists index(:chunks, [:document_id], concurrently: true)
    end
  end

  def down do
    if chunks_exist?() do
      if invalid_index?("chunks_document_id_index") do
        drop_if_exists index(:chunks, [:document_id], concurrently: true)
      end

      create_if_not_exists index(:chunks, [:document_id], concurrently: true)
      drop_if_exists index(:chunks, [:document_id, :chunk_index], concurrently: true)
    end
  end

  defp invalid_index?(name) do
    %{rows: [[invalid?]]} =
      Ecto.Adapters.SQL.query!(
        repo(),
        """
        SELECT EXISTS (
          SELECT 1 FROM pg_index WHERE indexrelid = to_regclass($1) AND NOT indisvalid
        )
        """,
        ["public." <> name]
      )

    invalid?
  end

  defp chunks_exist? do
    %{rows: [[exists?]]} =
      Ecto.Adapters.SQL.query!(repo(), "SELECT to_regclass('public.chunks') IS NOT NULL", [])

    exists?
  end
end
