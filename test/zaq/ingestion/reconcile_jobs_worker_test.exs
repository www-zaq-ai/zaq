defmodule Zaq.Ingestion.ReconcileJobsWorkerTest do
  use Zaq.DataCase, async: true

  import Ecto.Query

  alias Zaq.Ingestion.{IngestJob, IngestWorker, ReconcileJobsWorker}
  alias Zaq.Oban.JobTracking

  test "rejects an invalid enqueue ID without inserting a job" do
    assert {:error, :invalid_ingest_job_id} = ReconcileJobsWorker.enqueue("not-a-uuid")
    refute Repo.exists?(worker_query())
  end

  test "rejects an enqueue result without a persisted job ID" do
    id = Ecto.UUID.generate()

    assert {:error, :reconciliation_insert_busy} =
             Oban.Testing.with_testing_mode(:inline, fn ->
               ReconcileJobsWorker.enqueue(id)
             end)

    refute Repo.exists?(worker_query())
  end

  test "continues a full reconciliation page from its persisted cursor" do
    runs = Enum.map(1..101, fn _ -> create_eligible_run() end)
    {hundredth, hundredth_root} = Enum.at(runs, 99)
    {last, _last_root} = List.last(runs)

    assert :ok = ReconcileJobsWorker.perform(%Oban.Job{args: %{}})
    [continuation] = Repo.all(worker_query())
    assert is_integer(continuation.id)
    assert continuation.queue == "ingestion_reconciliation"
    assert continuation.args == %{"after_root_id" => hundredth_root.id}
    assert %{status: "failed", completed_at: %DateTime{}} = Repo.get!(IngestJob, hundredth.id)
    assert Repo.get!(Oban.Job, hundredth_root.id).meta["retention_hold"] == false
    assert %{status: "processing", completed_at: nil} = Repo.get!(IngestJob, last.id)
    {_last, last_root} = List.last(runs)
    assert Repo.get!(Oban.Job, last_root.id).meta["retention_hold"] == true

    assert :ok = ReconcileJobsWorker.perform(continuation)
    assert %{status: "failed", completed_at: %DateTime{}} = Repo.get!(IngestJob, last.id)
    assert Repo.get!(Oban.Job, last_root.id).meta["retention_hold"] == false
    assert [^continuation] = Repo.all(worker_query())
  end

  test "returns busy when a full page cannot persist its continuation" do
    runs = Enum.map(1..100, fn _ -> create_eligible_run() end)
    {last, last_root} = List.last(runs)

    assert {:error, :reconciliation_insert_busy} =
             Oban.Testing.with_testing_mode(:inline, fn ->
               ReconcileJobsWorker.perform(%Oban.Job{args: %{}})
             end)

    assert Repo.all(worker_query()) == []
    assert %{status: "failed", completed_at: %DateTime{}} = Repo.get!(IngestJob, last.id)
    assert Repo.get!(Oban.Job, last_root.id).meta["retention_hold"] == false
  end

  test "stops a page when projecting a malformed run fails" do
    {first, first_root} = create_eligible_run()
    {malformed, malformed_root} = create_eligible_run()
    {later, later_root} = create_eligible_run()

    Repo.get!(IngestJob, malformed.id)
    |> Ecto.Changeset.change(file_path: "")
    |> Repo.update!()

    assert {:error, %Ecto.Changeset{valid?: false} = error} =
             ReconcileJobsWorker.perform(%Oban.Job{args: %{}})

    assert error.data.id == malformed.id
    assert errors_on(error).file_path == ["can't be blank"]
    assert %{status: "failed", completed_at: %DateTime{}} = Repo.get!(IngestJob, first.id)
    assert Repo.get!(Oban.Job, first_root.id).meta["retention_hold"] == false
    assert %{status: "processing", completed_at: nil} = Repo.get!(IngestJob, malformed.id)
    assert Repo.get!(Oban.Job, malformed_root.id).meta["retention_hold"] == true
    assert %{status: "processing", completed_at: nil} = Repo.get!(IngestJob, later.id)
    assert Repo.get!(Oban.Job, later_root.id).meta["retention_hold"] == true
    assert Repo.all(worker_query()) == []
  end

  defp create_eligible_run do
    run =
      %IngestJob{}
      |> IngestJob.changeset(%{file_path: "file.md", status: "processing"})
      |> Repo.insert!()

    {:ok, root} =
      JobTracking.insert_root(IngestWorker.new(IngestWorker.args(run.id)), nil, false)

    :ok = JobTracking.set_retention_hold(root.id, true)

    root =
      Repo.get!(Oban.Job, root.id)
      |> Ecto.Changeset.change(state: "discarded")
      |> Repo.update!()

    run =
      run
      |> Ecto.Changeset.change(root_job_id: root.id)
      |> Repo.update!()

    {run, root}
  end

  defp worker_query do
    from job in Oban.Job, where: job.worker == ^Oban.Worker.to_string(ReconcileJobsWorker)
  end
end
