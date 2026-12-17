defmodule Zaq.Ingestion.SyncSourcePermissionsWorkerTest do
  use Zaq.DataCase, async: true
  use Oban.Testing, repo: Zaq.Repo

  alias Zaq.Ingestion.SyncSourcePermissionsWorker

  test "a queued retry succeeds when its canonical source is no longer indexed" do
    source = "data_source/disk/92/missing-#{System.unique_integer([:positive])}"

    Oban.Testing.with_testing_mode(:manual, fn ->
      assert :ok = SyncSourcePermissionsWorker.enqueue(source)

      assert [job] =
               all_enqueued(
                 worker: SyncSourcePermissionsWorker,
                 queue: :default,
                 args: %{"source" => source}
               )

      assert job.args == %{"source" => source}
      # Persisted queued jobs have not yet been claimed, so mark this test's
      # in-memory copy as attempted before using Oban's executor helper.
      job = %{job | attempt: 1, attempted_at: DateTime.utc_now()}
      assert :ok = perform_job(job)
    end)
  end

  test "a malformed persisted source surfaces the Ingestion error" do
    assert {:error, :invalid_source} =
             perform_job(SyncSourcePermissionsWorker, %{"source" => "legacy/local-file.md"})
  end
end
