defmodule Zaq.Ingestion.IngestChunkJob do
  @moduledoc """
  Prepared chunk and indexing diagnostic for a file ingestion run.
  Oban owns the linked worker's execution state. The document association
  ensures deletion of a document also deletes its prepared chunk payloads.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias Zaq.Repo

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "ingest_chunk_jobs" do
    field :document_id, :integer
    field :oban_job_id, :integer
    field :chunk_index, :integer
    field :chunk_payload, :map
    field :indexed_at, :utc_datetime_usec
    field :error, :string

    belongs_to :ingest_job, Zaq.Ingestion.IngestJob

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(chunk_job, attrs) do
    chunk_job
    |> cast(attrs, [
      :ingest_job_id,
      :document_id,
      :oban_job_id,
      :chunk_index,
      :chunk_payload,
      :indexed_at,
      :error
    ])
    |> validate_required([:ingest_job_id, :chunk_index, :chunk_payload])
    |> unique_constraint([:ingest_job_id, :chunk_index])
  end

  @doc "Associates a prepared chunk with its published Oban worker."
  def link_worker(chunk, %Oban.Job{id: id}) do
    case chunk |> change(oban_job_id: id) |> Repo.update() do
      {:ok, _chunk} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  def upsert_many(ingest_job_id, document_id, indexed_chunks) do
    now = DateTime.utc_now()

    rows =
      Enum.map(indexed_chunks, fn {chunk_payload, chunk_index} ->
        %{
          ingest_job_id: ingest_job_id,
          document_id: document_id,
          chunk_index: chunk_index,
          chunk_payload: Map.drop(chunk_payload, [:embedding_input, "embedding_input"]),
          error: nil,
          inserted_at: now,
          updated_at: now
        }
      end)

    Enum.each(Enum.chunk_every(rows, 500), fn batch ->
      Repo.insert_all(
        __MODULE__,
        batch,
        on_conflict: {:replace, [:chunk_payload, :error, :updated_at]},
        conflict_target: [:ingest_job_id, :chunk_index]
      )
    end)
  end
end
