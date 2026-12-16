defmodule Zaq.Ingestion.IngestChunkJobTest do
  use Zaq.DataCase, async: true

  alias Zaq.Ingestion.{IngestChunkJob, IngestJob}

  test "returns an invalid chunk changeset without persisting the worker link" do
    run =
      %IngestJob{}
      |> IngestJob.changeset(%{
        file_path: "chunk-link-#{Ecto.UUID.generate()}.md",
        total_chunks: 1
      })
      |> Repo.insert!()

    chunk =
      %IngestChunkJob{}
      |> Ecto.Changeset.change(%{
        ingest_job_id: run.id,
        chunk_index: 1,
        chunk_payload: %{"content" => "prepared"}
      })
      |> Repo.insert!()

    invalid =
      chunk
      |> Ecto.Changeset.change()
      |> Ecto.Changeset.add_error(:chunk_payload, "is invalid")

    assert {:error, %Ecto.Changeset{valid?: false} = rejected} =
             IngestChunkJob.link_worker(invalid, %Oban.Job{id: 123})

    assert errors_on(rejected) == %{chunk_payload: ["is invalid"]}
    assert Ecto.Changeset.get_change(rejected, :oban_job_id) == 123
    assert Repo.get!(IngestChunkJob, chunk.id).oban_job_id == nil
  end
end
