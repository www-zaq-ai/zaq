defmodule Zaq.Ingestion.JobReconciliationTest do
  use Zaq.DataCase, async: true
  use ExUnitProperties

  alias Zaq.Ingestion.{
    IngestChunkJob,
    IngestChunkWorker,
    IngestJob,
    IngestJobInput,
    IngestWorker,
    JobReconciliation
  }

  alias Zaq.Oban.JobTracking

  test "rolls back a completed summary when its persisted mode is invalid" do
    {run, root} =
      insert_run(%{
        file_path: "invalid-summary-#{Ecto.UUID.generate()}.md",
        status: "processing",
        total_chunks: 1
      })

    set_state(root.id, "completed")

    assert {1, _} =
             Repo.update_all(
               from(job in IngestJob, where: job.id == ^run.id),
               set: [mode: ""]
             )

    before_call = Repo.get!(IngestJob, run.id)
    run_id = run.id
    Phoenix.PubSub.subscribe(Zaq.PubSub, "ingestion:jobs")

    assert {:error, %Ecto.Changeset{valid?: false} = rejected} =
             JobReconciliation.reconcile(run.id)

    assert {"can't be blank", [validation: :required]} = Keyword.fetch!(rejected.errors, :mode)

    assert Repo.get!(IngestJob, run.id) == before_call
    assert Repo.get!(Oban.Job, root.id).meta["retention_hold"] == true
    refute_received {:job_updated, %IngestJob{id: ^run_id}}
  end

  property "preserves failed summaries while any tracked chunk remains active" do
    Phoenix.PubSub.subscribe(Zaq.PubSub, "ingestion:jobs")

    check all(
            active_state <- member_of(["available", "scheduled", "executing", "retryable"]),
            max_runs: 12
          ) do
      completed_at = ~U[2025-01-01 00:00:00Z]

      {run, root} =
        insert_run(%{
          file_path: "failed-summary-#{Ecto.UUID.generate()}.md",
          status: "failed",
          error: "Preparation aborted",
          total_chunks: 2,
          ingested_chunks: 0,
          failed_chunks: 0,
          failed_chunk_indices: [],
          completed_at: completed_at
        })

      children =
        for index <- [1, 2] do
          chunk =
            %IngestChunkJob{}
            |> Ecto.Changeset.change(%{
              ingest_job_id: run.id,
              chunk_index: index,
              chunk_payload: %{"content" => "prepared"}
            })
            |> Repo.insert!()

          {"index_chunk", IngestChunkWorker.new(IngestChunkWorker.args(chunk)),
           fn worker -> IngestChunkJob.link_worker(chunk, worker) end}
        end

      :ok = JobTracking.expand(root.id, children)
      set_state(root.id, "completed")

      [completed, active] =
        Repo.all(
          from c in IngestChunkJob, where: c.ingest_job_id == ^run.id, order_by: c.chunk_index
        )

      set_state(completed.oban_job_id, "completed")
      set_state(active.oban_job_id, active_state)

      before_reconcile = Repo.get!(IngestJob, run.id)
      run_id = run.id
      assert :ok = JobReconciliation.reconcile(run.id)
      assert summary(Repo.get!(IngestJob, run.id)) == summary(before_reconcile)
      assert Repo.get!(Oban.Job, root.id).meta["retention_hold"] == true
      refute_received {:job_updated, %IngestJob{id: ^run_id}}

      assert :ok = JobReconciliation.reconcile(run.id)
      assert summary(Repo.get!(IngestJob, run.id)) == summary(before_reconcile)
      assert Repo.get!(Oban.Job, root.id).meta["retention_hold"] == true
      refute_received {:job_updated, %IngestJob{id: ^run_id}}
    end
  end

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
          |> Ecto.Changeset.change(%{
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

    second |> Ecto.Changeset.change(indexed_at: DateTime.utc_now()) |> Repo.update!()
    set_state(second.oban_job_id, "discarded")
    assert :ok = JobReconciliation.reconcile(run.id)

    assert %{status: "completed_with_errors", ingested_chunks: 1, failed_chunk_indices: [1]} =
             finished = Repo.get!(IngestJob, run.id)

    assert :ok = JobReconciliation.reconcile(run.id)
    assert Repo.get!(IngestJob, run.id).completed_at == finished.completed_at

    assert {:ok, nil} = JobTracking.prune(DateTime.add(DateTime.utc_now(), 1, :day), 0)
    refute Repo.get(Oban.Job, file.id)
    refute Repo.get(IngestJobInput, file.id)
    assert Repo.get!(IngestChunkJob, first.id).oban_job_id == nil
    assert :ok = JobReconciliation.reconcile(run.id)
    assert Repo.get!(IngestJob, run.id) == finished
  end

  defp set_state(id, state) do
    Repo.get!(Oban.Job, id) |> Ecto.Changeset.change(state: state) |> Repo.update!()
  end

  defp insert_run(attrs) do
    run_id = Ecto.UUID.generate()
    {:ok, root} = JobTracking.insert_root(IngestWorker.new(IngestWorker.args(run_id)), nil, false)
    JobTracking.set_retention_hold(root.id, true)

    run =
      %IngestJob{id: run_id}
      |> IngestJob.changeset(attrs)
      |> Ecto.Changeset.put_change(:root_job_id, root.id)
      |> Repo.insert!()

    {run, root}
  end

  defp summary(run) do
    Map.take(run, [
      :status,
      :error,
      :total_chunks,
      :ingested_chunks,
      :failed_chunks,
      :failed_chunk_indices,
      :completed_at
    ])
  end
end
