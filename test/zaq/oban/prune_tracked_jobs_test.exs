defmodule Zaq.Oban.PruneTrackedJobsTest do
  use Zaq.DataCase, async: true

  import Ecto.Query

  alias Oban.Job
  alias Zaq.Ingestion.{IngestWorker, ReconcileJobsWorker}
  alias Zaq.Oban.{JobTracking, PruneTrackedJobs}

  test "default retention removes an old completed root and preserves a recent one" do
    now = DateTime.utc_now()
    old_root = insert_completed_root(DateTime.add(now, -40, :day))
    recent_root = insert_completed_root(DateTime.add(now, -20, :day))

    assert :ok = PruneTrackedJobs.perform(%Job{args: %{}})

    refute Repo.get(Job, old_root.id)
    assert Repo.get(Job, recent_root.id)
  end

  test "maintenance deletes one batch and persists a continuation before pruning the remainder" do
    cutoff = ~U[2025-01-31 00:00:00.000000Z]
    expired_at = DateTime.add(cutoff, -1, :second)
    bulk_ids = insert_expired_reconciliation_jobs(expired_at)

    extra_expired =
      Repo.insert!(%Job{
        worker: Oban.Worker.to_string(PruneTrackedJobs),
        queue: "default",
        state: "cancelled",
        args: %{},
        cancelled_at: expired_at
      })

    assert extra_expired.id > Enum.max(bulk_ids)

    at_cutoff =
      Repo.insert!(%Job{
        worker: Oban.Worker.to_string(ReconcileJobsWorker),
        queue: "default",
        state: "completed",
        args: %{},
        completed_at: cutoff
      })

    available =
      Repo.insert!(%Job{
        worker: Oban.Worker.to_string(ReconcileJobsWorker),
        queue: "default",
        state: "available",
        args: %{}
      })

    unrelated =
      Repo.insert!(%Job{
        worker: Oban.Worker.to_string(IngestWorker),
        queue: "default",
        state: "completed",
        args: %{},
        completed_at: expired_at
      })

    maintenance_args = %{
      "cutoff" => DateTime.to_iso8601(cutoff),
      "maintenance" => true
    }

    assert :ok = PruneTrackedJobs.perform(%Job{args: maintenance_args})

    refute Repo.exists?(from job in Job, where: job.id in ^bulk_ids)
    assert Repo.get(Job, extra_expired.id)
    assert Repo.get(Job, at_cutoff.id)
    assert Repo.get(Job, available.id)
    assert Repo.get(Job, unrelated.id)

    assert [continuation] =
             Oban.Testing.all_enqueued(repo: Repo, worker: PruneTrackedJobs)

    assert is_integer(continuation.id)
    assert continuation.args == maintenance_args

    assert :ok = PruneTrackedJobs.perform(continuation)

    refute Repo.get(Job, extra_expired.id)
    assert Repo.get(Job, at_cutoff.id)
    assert Repo.get(Job, available.id)
    assert Repo.get(Job, unrelated.id)

    assert [persisted_continuation] =
             Oban.Testing.all_enqueued(repo: Repo, worker: PruneTrackedJobs)

    assert persisted_continuation.id == continuation.id
  end

  test "inline continuation without a persisted ID returns prune_insert_busy" do
    cutoff = ~U[2025-01-31 00:00:00.000000Z]
    expired_at = DateTime.add(cutoff, -1, :second)
    bulk_ids = insert_expired_reconciliation_jobs(expired_at)

    maintenance_args = %{
      "cutoff" => DateTime.to_iso8601(cutoff),
      "maintenance" => true
    }

    result =
      Oban.Testing.with_testing_mode(:inline, fn ->
        PruneTrackedJobs.perform(%Job{args: maintenance_args})
      end)

    assert result == {:error, :prune_insert_busy}
    refute Repo.exists?(from job in Job, where: job.id in ^bulk_ids)
    assert Oban.Testing.all_enqueued(repo: Repo, worker: PruneTrackedJobs) == []
  end

  defp insert_completed_root(completed_at) do
    {:ok, job} =
      IngestWorker.new(%{"job_id" => Ecto.UUID.generate()})
      |> JobTracking.insert_root(nil, false)

    job
    |> Ecto.Changeset.change(state: "completed", completed_at: completed_at)
    |> Repo.update!()
  end

  defp insert_expired_reconciliation_jobs(expired_at) do
    rows =
      Enum.map(1..1_000, fn _ ->
        %{
          worker: Oban.Worker.to_string(ReconcileJobsWorker),
          queue: "default",
          state: "completed",
          args: %{},
          completed_at: expired_at
        }
      end)

    {_count, inserted} = Repo.insert_all(Job, rows, returning: [:id])
    Enum.map(inserted, & &1.id)
  end
end
