defmodule Zaq.Ingestion.IngestJob do
  @moduledoc """
  Ecto schema for tracking document ingestion jobs.
  Each job represents the processing of a single document file, with fields to track status, errors, and results.

  ## Statuses

  - `pending` — job is queued, not yet started
  - `processing` — job is actively being processed
  - `completed` — all chunks ingested successfully
  - `completed_with_errors` — processing finished but some chunks failed after max retries
  - `failed` — job aborted due to a fatal error (e.g. dimension mismatch, DB connection failure)
  - `cancelled` — job was explicitly cancelled by a user or operator
  """
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @statuses ~w(pending processing completed completed_with_errors failed cancelled)
  @modes ~w(async)

  schema "ingest_jobs" do
    field :file_path, :string
    field :status, :string, default: "pending"
    field :error, :string
    field :mode, :string, default: "async"
    field :started_at, :utc_datetime_usec
    field :completed_at, :utc_datetime_usec
    field :chunks_count, :integer, default: 0
    field :total_chunks, :integer, default: 0
    field :ingested_chunks, :integer, default: 0
    field :failed_chunks, :integer, default: 0
    field :failed_chunk_indices, {:array, :integer}, default: []
    field :document_id, :integer
    field :volume_name, :string
    field :source_record, :map
    field :root_job_id, :integer
    field :index_input, :map, redact: true
    field :preparation_progress, :map

    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  def statuses, do: @statuses
  def modes, do: @modes

  def changeset(job, attrs) do
    job
    |> cast(attrs, [
      :file_path,
      :status,
      :error,
      :mode,
      :started_at,
      :completed_at,
      :chunks_count,
      :total_chunks,
      :ingested_chunks,
      :failed_chunks,
      :failed_chunk_indices,
      :document_id,
      :volume_name,
      :source_record,
      :index_input,
      :preparation_progress
    ])
    |> validate_required([:file_path, :status, :mode])
    |> validate_inclusion(:status, @statuses)
    |> validate_inclusion(:mode, @modes)
  end
end
