defmodule Zaq.Ingestion.ObanTelemetryDatabaseFailureTest do
  use Zaq.DataCase, async: false

  alias Zaq.Ingestion.{IngestWorker, ObanTelemetry, ReconcileJobsWorker}

  test "logs when reconciliation scheduling raises a PostgreSQL error" do
    job_id = Ecto.UUID.generate()

    worker = %Oban.Job{
      worker: Oban.Worker.to_string(IngestWorker),
      args: IngestWorker.args(job_id),
      meta: %{"tracking_version" => 1}
    }

    Repo.query!("SAVEPOINT ingestion_telemetry_write_failure", [], sandbox_subtransaction: false)

    try do
      Repo.query!("SET LOCAL transaction_read_only = on", [], sandbox_subtransaction: false)
      assert [["on"]] = Repo.query!("SHOW transaction_read_only", []).rows

      log =
        ExUnit.CaptureLog.capture_log([level: :warning], fn ->
          assert :ok =
                   ObanTelemetry.handle_event(
                     [:oban, :job, :stop],
                     %{},
                     %{job: worker, state: :success},
                     nil
                   )
        end)

      assert log =~ "Could not schedule ingestion job reconciliation"

      assert [] ==
               Repo.query!(
                 "SELECT id FROM oban_jobs WHERE worker = $1 AND args->>'ingest_job_id' = $2",
                 [Oban.Worker.to_string(ReconcileJobsWorker), job_id]
               ).rows
    after
      Repo.query!("ROLLBACK TO SAVEPOINT ingestion_telemetry_write_failure", [],
        sandbox_subtransaction: false
      )

      Repo.query!("RELEASE SAVEPOINT ingestion_telemetry_write_failure", [],
        sandbox_subtransaction: false
      )
    end
  end
end
