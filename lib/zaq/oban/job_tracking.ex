defmodule Zaq.Oban.JobTracking do
  @moduledoc """
  Records parent relationships for tracked Oban jobs and reads authorized tree snapshots.
  Oban remains the authority for execution state.
  """

  import Ecto.Query

  alias Oban.Job
  alias Zaq.Accounts.BOActor
  alias Zaq.Repo

  @version 1
  @terminal ~w(completed discarded cancelled)
  @states ~w(executing available retryable scheduled discarded cancelled completed)
  @max_wait_ms 3_000
  @max_job_id 9_223_372_036_854_775_807
  @poll_ms 350
  @prune_batch_size 100

  @doc "Inserts a root and initializes its self-reference before it can execute."
  def insert_root(changeset, owner_id, sealed?) do
    Repo.transaction(fn ->
      job = insert!(changeset)

      case job.meta do
        %{"tracking_version" => @version, "root_job_id" => id}
        when id == job.id ->
          job

        _ when job.conflict? ->
          Repo.rollback(:job_insert_conflict)

        _ ->
          meta =
            Map.merge(job.meta, %{
              "tracking_version" => @version,
              "root_job_id" => job.id,
              "owner_id" => owner_id,
              "children_sealed" => sealed?
            })

          job |> Ecto.Changeset.change(meta: meta) |> Repo.update!()
      end
    end)
  end

  @doc """
  Publishes children and seals the parent in one transaction.

  A child with a link callback can persist its input against the inserted job.
  """
  def expand(parent_id, children, result \\ %{}) do
    Repo.transaction(fn ->
      case Repo.one(from j in Job, where: j.id == ^parent_id, lock: "FOR UPDATE") do
        %Job{meta: %{"tracking_version" => @version, "children_sealed" => true}} ->
          :ok

        %Job{
          state: state,
          meta: %{"tracking_version" => @version, "root_job_id" => root_id} = meta
        } = parent
        when state not in @terminal ->
          add_children(children, root_id, parent.id)

          parent
          |> Ecto.Changeset.change(
            meta:
              Map.merge(meta, %{"children_sealed" => true, "result" => bounded_result(result)})
          )
          |> Repo.update!()

          :ok

        _ ->
          Repo.rollback(:job_not_expandable)
      end
    end)
    |> case do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp add_children(children, root_id, parent_id) do
    Enum.each(children, fn
      {label, changeset} ->
        insert_child!(changeset, root_id, parent_id, label)

      {label, changeset, link} ->
        job = insert_child!(changeset, root_id, parent_id, label)

        case link.(job) do
          :ok -> :ok
          {:error, reason} -> Repo.rollback(reason)
        end
    end)
  end

  @doc "Records a small result for a tracked job without exposing its input or errors."
  def put_result(job_id, result) do
    result = bounded_result(result)

    from(j in Job, where: j.id == ^job_id and fragment("?->>'tracking_version' = '1'", j.meta))
    |> update([j],
      set: [meta: fragment("jsonb_set(?, '{result}', ?)", j.meta, type(^result, :map))]
    )
    |> Repo.update_all([])

    :ok
  end

  @doc "Keeps tracked execution rows until the caller releases its durable-result hold."
  def set_retention_hold(job_id, held?) when is_boolean(held?) do
    from(j in Job, where: j.id == ^job_id and fragment("?->>'tracking_version' = '1'", j.meta))
    |> update([j],
      set: [
        meta:
          fragment(
            "jsonb_set(?, '{retention_hold}', to_jsonb(?))",
            j.meta,
            type(^held?, :boolean)
          )
      ]
    )
    |> Repo.update_all([])

    :ok
  end

  defp bounded_result(result) do
    result
    |> Enum.take(8)
    |> Map.new()
    |> Map.filter(fn {key, value} ->
      is_binary(key) and byte_size(key) <= 32 and (is_integer(value) or is_boolean(value))
    end)
  end

  defp insert_child!(changeset, root_id, parent_id, label) do
    meta = Ecto.Changeset.get_field(changeset, :meta) || %{}

    expected = %{
      "tracking_version" => @version,
      "root_job_id" => root_id,
      "parent_job_id" => parent_id,
      "step" => label,
      "children_sealed" => Map.get(meta, "children_sealed", true)
    }

    meta = Map.merge(meta, expected)
    job = changeset |> Ecto.Changeset.put_change(:meta, meta) |> insert!()

    if job.conflict? and Map.take(job.meta, Map.keys(expected)) != expected do
      Repo.rollback(:job_insert_conflict)
    end

    job
  end

  defp insert!(changeset) do
    case Oban.insert(changeset) do
      {:ok, %Job{id: id} = job} when is_integer(id) -> job
      {:ok, %Job{}} -> Repo.rollback(:job_insert_busy)
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  @doc "Returns whether the parent has committed its complete set of children."
  def sealed?(nil), do: false

  def sealed?(id) do
    Repo.exists?(
      from j in Job,
        where: j.id == ^id and fragment("?->>'children_sealed' = 'true'", j.meta)
    )
  end

  @doc "Reads an authorized tree, optionally waiting briefly for completion."
  def status(root_id, actor, opts \\ [])

  def status(root_id, actor, opts) when is_integer(root_id) and root_id in 1..@max_job_id do
    wait_ms = opts |> Keyword.get(:wait_ms, 0) |> min(@max_wait_ms) |> max(0)
    limit = opts |> Keyword.get(:limit, 25) |> min(100) |> max(1)
    offset = opts |> Keyword.get(:offset, 0) |> max(0)
    deadline = System.monotonic_time(:millisecond) + wait_ms

    wait_for_status(
      root_id,
      actor,
      limit,
      offset,
      Keyword.get(opts, :include_completed, false),
      deadline
    )
  end

  def status(_root_id, _actor, _opts), do: {:error, :job_not_found}

  defp wait_for_status(root_id, actor, limit, offset, include_completed, deadline) do
    with {:ok, snapshot} <- snapshot(root_id, actor, limit, offset, include_completed) do
      remaining = deadline - System.monotonic_time(:millisecond)

      if snapshot.terminal or remaining <= 0 do
        {:ok, snapshot}
      else
        Process.sleep(min(remaining, @poll_ms))
        wait_for_status(root_id, actor, limit, offset, include_completed, deadline)
      end
    end
  end

  defp snapshot(root_id, actor, limit, offset, include_completed) do
    with %Job{meta: %{"tracking_version" => @version, "root_job_id" => ^root_id} = meta}
         when not is_map_key(meta, "parent_job_id") <- Repo.get(Job, root_id),
         {:ok, user} <- BOActor.current_user(actor),
         true <- user.id == meta["owner_id"] or user.role.name == "super_admin" do
      jobs = tree(root_id)
      {counts, expansion_open?} = aggregate(jobs)
      terminal? = not expansion_open? and Enum.all?(@states -- @terminal, &(counts[&1] == 0))
      total = counts |> Map.values() |> Enum.sum()
      {details, next_offset} = details(jobs, limit, offset, include_completed)

      if total == 0 do
        {:error, :job_not_found}
      else
        {:ok,
         %{
           root_job_id: root_id,
           total: total,
           counts: counts,
           result: meta["result"],
           terminal: terminal?,
           successful: terminal? and counts["completed"] == total,
           details: details,
           next_offset: next_offset,
           suggested_poll_ms: if(terminal?, do: nil, else: 2_000)
         }}
      end
    else
      _ -> {:error, :job_not_found}
    end
  end

  @doc "Prunes a batch of expired complete trees, returning a cursor when more remain."
  def prune(cutoff, after_id \\ 0) do
    roots =
      from j in Job,
        as: :root,
        where: j.id > ^after_id,
        where: j.state in @terminal,
        where: fragment("?->>'tracking_version' = '1'", j.meta),
        where: fragment("?->>'root_job_id' = CAST(? AS text)", j.meta, j.id),
        where:
          not exists(
            from child in Job,
              where: fragment("?->>'tracking_version' = '1'", child.meta),
              where:
                fragment("?->>'root_job_id' = CAST(? AS text)", child.meta, parent_as(:root).id),
              where:
                child.state not in @terminal or
                  fragment("?->>'retention_hold' = 'true'", child.meta) or
                  fragment(
                    "COALESCE(GREATEST(?, ?, ?), ?) >= ?",
                    child.completed_at,
                    child.cancelled_at,
                    child.discarded_at,
                    child.inserted_at,
                    ^cutoff
                  )
          ),
        select: j.id,
        order_by: j.id,
        limit: @prune_batch_size + 1

    {batch, more} = roots |> Repo.all() |> Enum.split(@prune_batch_size)

    result =
      Enum.reduce_while(batch, :ok, fn root_id, :ok ->
        case prune_tree(root_id, cutoff) do
          {:ok, _result} -> {:cont, :ok}
          {:error, _reason} = error -> {:halt, error}
        end
      end)

    with :ok <- result do
      {:ok, if(more == [], do: nil, else: List.last(batch))}
    end
  end

  defp prune_tree(root_id, cutoff) do
    Repo.transaction(fn ->
      jobs = tree(root_id)
      locked = Repo.all(from j in jobs, order_by: j.id, lock: "FOR UPDATE")

      if Enum.all?(locked, &prunable?(&1, cutoff)) do
        Repo.delete_all(jobs)
      end
    end)
  end

  defp prunable?(job, cutoff) do
    ended_at =
      [job.completed_at, job.cancelled_at, job.discarded_at]
      |> Enum.reject(&is_nil/1)
      |> Enum.max(DateTime, fn -> job.inserted_at end)

    job.state in @terminal and job.meta["retention_hold"] != true and
      DateTime.before?(ended_at, cutoff)
  end

  defp tree(root_id) do
    from j in Job,
      where: fragment("?->>'root_job_id' = ?", j.meta, ^Integer.to_string(root_id)),
      where: fragment("?->>'tracking_version' = '1'", j.meta)
  end

  defp aggregate(jobs) do
    jobs
    |> group_by([j], j.state)
    |> select(
      [j],
      {j.state, count(j.id),
       fragment("bool_or(?->>'children_sealed' IS DISTINCT FROM 'true')", j.meta)}
    )
    |> Repo.all()
    |> Enum.reduce({Map.new(@states, &{&1, 0}), false}, fn {state, count, unsealed?},
                                                           {counts, open?} ->
      {Map.put(counts, state, count),
       open? or (unsealed? and state not in ~w(cancelled discarded))}
    end)
  end

  defp details(jobs, limit, offset, include_completed) do
    jobs = if include_completed, do: jobs, else: where(jobs, [j], j.state != "completed")

    rows =
      jobs
      |> order_by([j],
        asc:
          fragment(
            "CASE ? WHEN 'executing' THEN 0 WHEN 'available' THEN 1 WHEN 'retryable' THEN 2 WHEN 'scheduled' THEN 2 WHEN 'completed' THEN 4 ELSE 3 END",
            j.state
          ),
        asc: j.id
      )
      |> offset(^offset)
      |> limit(^(limit + 1))
      |> select([j], %{
        id: j.id,
        state: j.state,
        attempt: j.attempt,
        parent_job_id: j.meta["parent_job_id"],
        step: j.meta["step"],
        result: j.meta["result"]
      })
      |> Repo.all()

    {details, rest} = Enum.split(rows, limit)
    {details, if(rest == [], do: nil, else: offset + limit)}
  end
end
