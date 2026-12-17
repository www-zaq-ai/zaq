defmodule Zaq.Oban.JobTrackingTest do
  use Zaq.DataCase, async: true
  use ExUnitProperties

  alias Zaq.AccountsFixtures
  alias Zaq.Ingestion.{IngestChunkWorker, IngestWorker}
  alias Zaq.Oban.{JobTracking, PruneTrackedJobs}
  alias Zaq.QueryRecorder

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
    assert {:ok, %{terminal: true, successful: false}} = JobTracking.status(root.id, actor, [])
  end

  test "a completed root retains its result and counts even when the detail page is empty" do
    owner = AccountsFixtures.super_admin_fixture(%{must_change_password: false})
    root = insert_root(owner.id)
    actor = %{user_id: owner.id}

    assert :ok = JobTracking.expand(root.id, [], %{"document_id" => 42})
    set_state(root, "completed")

    {result, queries} =
      QueryRecorder.capture(fn ->
        JobTracking.status(root.id, actor, offset: 1, include_completed: true)
      end)

    assert {:ok, %{successful: true, total: 1, result: %{"document_id" => 42}, details: []}} =
             result

    assert [_snapshot_query] = Enum.filter(queries, &String.contains?(&1.query, "oban_jobs"))
  end

  test "only an authorized root caller can monitor and a wait can expire successfully" do
    owner = AccountsFixtures.super_admin_fixture(%{must_change_password: false})
    root = insert_root(owner.id)
    assert {:error, :job_not_found} = JobTracking.status(root.id, nil, [])

    assert {:ok, %{terminal: false}} =
             JobTracking.status(root.id, %{user_id: owner.id}, wait_ms: 10)

    set_state(root, "cancelled")

    assert {:ok, %{terminal: true, successful: false}} =
             JobTracking.status(root.id, %{user_id: owner.id}, [])
  end

  test "pruning retains older completed roots with active descendants" do
    root = insert_root(nil)

    assert :ok =
             JobTracking.expand(root.id, [{"index", IngestChunkWorker.new(%{"chunk_index" => 1})}])

    [child] = children_for(root.id)
    set_state(root, "completed")
    cutoff = DateTime.add(DateTime.utc_now(), 1, :day)

    assert {:ok, nil} = JobTracking.prune(cutoff, 0)
    assert Repo.get!(Oban.Job, root.id)
    assert Repo.get!(Oban.Job, child.id)

    set_state(child, "completed")
    assert {:ok, nil} = JobTracking.prune(cutoff, 0)
    refute Repo.get(Oban.Job, root.id)
    refute Repo.get(Oban.Job, child.id)
  end

  test "pruning continues past the first batch and respects a result retention hold" do
    roots = for _ <- 1..102, do: set_state(insert_root(nil), "completed")
    [held | removable] = roots
    assert :ok = JobTracking.set_retention_hold(held.id, true)
    cutoff = DateTime.add(DateTime.utc_now(), 1, :day)

    args = %{"cutoff" => DateTime.to_iso8601(cutoff), "after_id" => 0}
    assert :ok = PruneTrackedJobs.perform(%Oban.Job{args: args})

    [next] = Oban.Testing.all_enqueued(repo: Repo, worker: PruneTrackedJobs)
    assert next.args["after_id"] == Enum.at(removable, 99).id
    assert Repo.get(Oban.Job, held.id)
    assert Repo.get(Oban.Job, List.last(removable).id)
    refute Repo.get(Oban.Job, hd(removable).id)

    assert :ok = PruneTrackedJobs.perform(next)
    refute Repo.get(Oban.Job, List.last(removable).id)
    assert Repo.get(Oban.Job, held.id)
  end

  test "root insertion rejects an existing untracked unique job" do
    args = %{"job_id" => Ecto.UUID.generate()}
    assert {:ok, original} = Oban.insert(IngestWorker.new(args))
    refute Map.has_key?(original.meta, "tracking_version")

    assert {:error, :job_insert_conflict} =
             JobTracking.insert_root(IngestWorker.new(args), nil, false)

    persisted = Repo.get!(Oban.Job, original.id)
    assert persisted.meta == original.meta
    refute Map.has_key?(persisted.meta, "tracking_version")
  end

  test "a terminal unsealed parent cannot be expanded" do
    root = insert_root(nil)
    set_state(root, "discarded")

    child =
      IngestChunkWorker.new(%{
        "job_id" => Ecto.UUID.generate(),
        "chunk_job_id" => Ecto.UUID.generate()
      })

    assert {:error, :job_not_expandable} =
             JobTracking.expand(root.id, [{"index", child}], %{"indexed" => 1})

    assert children_for(root.id) == []
    persisted = Repo.get!(Oban.Job, root.id)
    assert persisted.meta["children_sealed"] == false
    refute Map.has_key?(persisted.meta, "result")
  end

  test "a link callback failure rolls back the complete expansion" do
    root = insert_root(nil)
    job_id = Ecto.UUID.generate()

    first_args = %{
      "job_id" => job_id,
      "chunk_job_id" => Ecto.UUID.generate()
    }

    second_args = %{
      "job_id" => job_id,
      "chunk_job_id" => Ecto.UUID.generate()
    }

    link = fn %Oban.Job{id: linked_id, args: ^second_args} ->
      assert is_integer(linked_id)
      {:error, :link_failed}
    end

    children = [
      {"first", IngestChunkWorker.new(first_args)},
      {"second", IngestChunkWorker.new(second_args), link}
    ]

    assert {:error, :link_failed} =
             JobTracking.expand(root.id, children, %{"indexed" => 2})

    assert children_for(root.id) == []
    persisted = Repo.get!(Oban.Job, root.id)
    assert persisted.meta["children_sealed"] == false
    refute Map.has_key?(persisted.meta, "result")
  end

  test "a unique child belonging to another tree cannot be adopted" do
    first_root = insert_root(nil)
    second_root = insert_root(nil)
    args = %{"job_id" => Ecto.UUID.generate(), "chunk_job_id" => Ecto.UUID.generate()}

    assert :ok =
             JobTracking.expand(
               first_root.id,
               [{"index", IngestChunkWorker.new(args)}],
               %{"indexed" => 1}
             )

    [original_child] = children_for(first_root.id)

    assert {:error, :job_insert_conflict} =
             JobTracking.expand(
               second_root.id,
               [{"index", IngestChunkWorker.new(args)}],
               %{"indexed" => 1}
             )

    assert [persisted_child] = children_for(first_root.id)
    assert persisted_child.id == original_child.id
    assert persisted_child.meta["root_job_id"] == first_root.id
    assert persisted_child.meta["parent_job_id"] == first_root.id

    assert children_for(second_root.id) == []
    persisted_second_root = Repo.get!(Oban.Job, second_root.id)
    assert persisted_second_root.meta["children_sealed"] == false
    refute Map.has_key?(persisted_second_root.meta, "result")
  end

  test "root insertion returns Oban validation failures without enqueueing a job" do
    args = %{"job_id" => Ecto.UUID.generate()}
    changeset = IngestWorker.new(args, max_attempts: 0)

    assert {:error, %Ecto.Changeset{valid?: false, errors: errors}} =
             JobTracking.insert_root(changeset, nil, false)

    assert {_message, options} = errors[:max_attempts]
    assert options[:validation] == :number
    assert options[:kind] == :greater_than
    assert options[:number] == 0

    assert Oban.Testing.all_enqueued(repo: Repo, worker: IngestWorker, args: args) == []
  end

  test "an absent parent is not sealed" do
    assert JobTracking.sealed?(nil) == false
  end

  property "invalid root IDs always return job_not_found" do
    for id <- [0, 9_223_372_036_854_775_808, nil, "1", 1.0] do
      assert JobTracking.status(id, nil, []) == {:error, :job_not_found}
    end

    invalid_ids =
      StreamData.one_of([
        StreamData.integer(-10_000..-1),
        StreamData.integer(9_223_372_036_854_775_808..9_223_372_036_854_785_808),
        StreamData.integer(1..10_000) |> StreamData.map(&Integer.to_string/1)
      ])

    check all(id <- invalid_ids, max_runs: 20) do
      assert JobTracking.status(id, nil, []) == {:error, :job_not_found}
    end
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
