defmodule Zaq.Ingestion.JobReconciliationTest do
  use Zaq.DataCase, async: true

  alias Zaq.Ingestion.{
    IngestChunkJob,
    IngestChunkWorker,
    IngestJob,
    IngestJobInput,
    IngestWorker,
    JobReconciliation
  }

  alias Zaq.Oban.JobTracking

  test "does not finalize before Oban acknowledges the last worker" do
    run = %IngestJob{id: Ecto.UUID.generate()}
    {:ok, file} = JobTracking.insert_root(IngestWorker.new(IngestWorker.args(run.id)), nil, false)
    JobTracking.set_retention_hold(file.id, true)
    Repo.insert!(%IngestJobInput{root_job_id: file.id, payload: %{"markdown" => "Private input"}})

    run =
      run
      |> IngestJob.changeset(%{file_path: "file.md", status: "processing", total_chunks: 2})
      |> Ecto.Changeset.put_change(:root_job_id, file.id)
      |> Repo.insert!()

    children =
      for index <- [1, 2] do
        chunk =
          %IngestChunkJob{}
          |> IngestChunkJob.changeset(%{
            ingest_job_id: run.id,
            chunk_index: index,
            chunk_payload: %{"content" => "prepared"}
          })
          |> Repo.insert!()

        {"index_chunk", IngestChunkWorker.new(IngestChunkWorker.args(chunk)),
         fn worker -> IngestChunkJob.link_worker(chunk, worker) end}
      end

    :ok = JobTracking.expand(file.id, children)
    set_state(file.id, "completed")

    [first, second] =
      Repo.all(
        from c in IngestChunkJob, where: c.ingest_job_id == ^run.id, order_by: c.chunk_index
      )

    set_state(first.oban_job_id, "discarded")
    set_state(second.oban_job_id, "executing")
    assert :ok = JobReconciliation.reconcile(run.id)
    assert %{status: "processing", completed_at: nil} = Repo.get!(IngestJob, run.id)

    second |> IngestChunkJob.changeset(%{indexed_at: DateTime.utc_now()}) |> Repo.update!()
    set_state(second.oban_job_id, "discarded")
    assert :ok = JobReconciliation.reconcile(run.id)

    assert %{status: "completed_with_errors", ingested_chunks: 1, failed_chunk_indices: [1]} =
             finished = Repo.get!(IngestJob, run.id)

    assert :ok = JobReconciliation.reconcile(run.id)
    assert Repo.get!(IngestJob, run.id).completed_at == finished.completed_at

    assert {:ok, nil} = JobTracking.prune(DateTime.add(DateTime.utc_now(), 1, :day))
    refute Repo.get(Oban.Job, file.id)
    refute Repo.get(IngestJobInput, file.id)
    assert Repo.get!(IngestChunkJob, first.id).oban_job_id == nil
    assert :ok = JobReconciliation.reconcile(run.id)
    assert Repo.get!(IngestJob, run.id) == finished
  end

  defp set_state(id, state) do
    Repo.get!(Oban.Job, id) |> Ecto.Changeset.change(state: state) |> Repo.update!()
  end
end
