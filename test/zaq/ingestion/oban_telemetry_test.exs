defmodule Zaq.Ingestion.ObanTelemetryTest do
  use Zaq.DataCase, async: true

  alias Zaq.Ingestion.{IngestJob, IngestWorker, ObanTelemetry, ReconcileJobsWorker}
  alias Zaq.Oban.JobTracking
  alias Zaq.TestSupport.IndexingFixtures

  test "coalesces terminal events and publishes the committed result" do
    Phoenix.PubSub.subscribe(Zaq.PubSub, "ingestion:jobs")
    {run, worker} = create_run()
    id = run.id

    notify(worker, :discard)
    notify(worker, :discard)

    assert Repo.get!(IngestJob, id).status == "processing"
    assert %{"ingest_job_id" => ^id} = Repo.one!(ReconcileJobsWorker |> worker_query()).args

    IndexingFixtures.drain_reconciliation()
    assert_receive {:job_updated, %{id: ^id, status: "failed", error: error, completed_at: at}}
    assert error =~ "Preparation stopped"
    assert %DateTime{} = at
    assert Repo.get!(Oban.Job, worker.id).meta["retention_hold"] == false
  end

  test "ignores unrelated workers and nonterminal results" do
    {_run, worker} = create_run()
    notify(%{worker | worker: "Other.Worker"}, :discard)
    notify(worker, :snoozed)
    refute Repo.exists?(worker_query(ReconcileJobsWorker))
  end

  test "logs when enqueue rejects an invalid tracked job ID" do
    {_run, worker} = create_run()
    invalid_worker = %{worker | args: Map.put(worker.args, "job_id", "not-a-uuid")}

    log =
      ExUnit.CaptureLog.capture_log([level: :warning], fn ->
        assert :ok = notify(invalid_worker, :discard)
      end)

    assert log =~ "Could not schedule ingestion job reconciliation"
    refute Repo.exists?(worker_query(ReconcileJobsWorker))
  end

  test "recovers a discard with no telemetry and preserves a recorded failure reason" do
    {run, worker} = create_run(%{status: "failed", error: "Existing failure"})
    assert :ok = ReconcileJobsWorker.perform(%Oban.Job{args: %{}})

    assert %{status: "failed", error: "Existing failure", completed_at: %DateTime{}} =
             Repo.get!(IngestJob, run.id)

    assert Repo.get!(Oban.Job, worker.id).meta["retention_hold"] == false
  end

  defp create_run(attrs \\ %{}) do
    run =
      %IngestJob{}
      |> IngestJob.changeset(Map.merge(%{file_path: "file.md", status: "processing"}, attrs))
      |> Repo.insert!()

    {:ok, worker} =
      JobTracking.insert_root(IngestWorker.new(IngestWorker.args(run.id)), nil, false)

    JobTracking.set_retention_hold(worker.id, true)

    worker =
      Repo.get!(Oban.Job, worker.id)
      |> Ecto.Changeset.change(state: "discarded")
      |> Repo.update!()

    {run |> Ecto.Changeset.change(root_job_id: worker.id) |> Repo.update!(), worker}
  end

  defp notify(worker, state) do
    ObanTelemetry.handle_event([:oban, :job, :exception], %{}, %{job: worker, state: state}, nil)
  end

  defp worker_query(module) do
    from job in Oban.Job, where: job.worker == ^Oban.Worker.to_string(module)
  end
end
