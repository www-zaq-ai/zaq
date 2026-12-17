defmodule Zaq.Ingestion.IngestJobInput do
  @moduledoc "Private source bytes or prepared Markdown retained with a tracked ingestion root."

  use Ecto.Schema

  @primary_key {:root_job_id, :integer, autogenerate: false}
  schema "ingest_job_inputs" do
    field :payload, :map, redact: true
  end
end
