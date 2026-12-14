defmodule Zaq.Oban.JobTrackingTest do
  use Zaq.DataCase, async: true

  alias Zaq.AccountsFixtures
  alias Zaq.Ingestion.{IngestChunkWorker, IngestWorker}
  alias Zaq.Oban.JobTracking

  test "active-first details do not truncate totals and root completion does not close the tree" do
    owner = AccountsFixtures.super_admin_fixture(%{must_change_password: false})
    actor = %{user_id: owner.id}
    root = insert_root(owner.id)

    children =
      for index <- 1..4 do
        {"index", IngestChunkWorker.new(%{"chunk_index" => index})}
      end

    assert :ok = JobTracking.expand(root.id, children)
    assert :ok = JobTracking.expand(root.id, children)
    [done, failed, ready, executing] = children_for(root.id)
    set_state(root, "completed")
    set_state(done, "completed")
    set_state(failed, "discarded")
    set_state(executing, "executing")

    assert {:ok, status} = JobTracking.status(root.id, actor, limit: 1)
    assert %{total: 5, terminal: false, successful: false, next_offset: 1} = status
    assert %{"completed" => 2, "discarded" => 1} = status.counts
    assert [%{id: id, state: "executing"}] = status.details
    assert id == executing.id

    assert {:ok, %{details: [%{id: id} | _]}} = JobTracking.status(root.id, actor, offset: 1)
    assert id == ready.id

    set_state(ready, "completed")
    set_state(executing, "completed")
    assert {:ok, %{terminal: true, successful: false}} = JobTracking.status(root.id, actor)
  end

  test "only an authorized root caller can monitor and a wait can expire successfully" do
    owner = AccountsFixtures.super_admin_fixture(%{must_change_password: false})
    root = insert_root(owner.id)
    assert {:error, :job_not_found} = JobTracking.status(root.id, nil)

    assert {:ok, %{terminal: false}} =
             JobTracking.status(root.id, %{user_id: owner.id}, wait_ms: 10)

    set_state(root, "cancelled")

    assert {:ok, %{terminal: true, successful: false}} =
             JobTracking.status(root.id, %{user_id: owner.id})
  end

  test "pruning retains older completed roots with active descendants" do
    root = insert_root(nil)

    assert :ok =
             JobTracking.expand(root.id, [{"index", IngestChunkWorker.new(%{"chunk_index" => 1})}])

    [child] = children_for(root.id)
    set_state(root, "completed")
    cutoff = DateTime.add(DateTime.utc_now(), 1, :day)

    assert :ok = JobTracking.prune(cutoff)
    assert Repo.get!(Oban.Job, root.id)
    assert Repo.get!(Oban.Job, child.id)

    set_state(child, "completed")
    assert :ok = JobTracking.prune(cutoff)
    refute Repo.get(Oban.Job, root.id)
    refute Repo.get(Oban.Job, child.id)
  end

  defp insert_root(owner_id) do
    {:ok, job} =
      %{"job_id" => Ecto.UUID.generate()}
      |> IngestWorker.new()
      |> JobTracking.insert_root(owner_id, false)

    job
  end

  defp children_for(root_id) do
    import Ecto.Query

    Repo.all(
      from job in Oban.Job,
        where: fragment("?->>'parent_job_id' = ?", job.meta, ^to_string(root_id)),
        order_by: job.id
    )
  end

  defp set_state(job, state) do
    job |> Ecto.Changeset.change(state: state) |> Repo.update!()
  end
end
