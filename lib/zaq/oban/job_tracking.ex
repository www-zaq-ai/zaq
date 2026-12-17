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
  def status(root_id, actor, opts) when is_integer(root_id) and root_id in 1..@max_job_id do
    wait_ms = opts |> Keyword.get(:wait_ms, 0) |> min(@max_wait_ms) |> max(0)
    limit = opts |> Keyword.get(:limit, 25) |> min(100) |> max(1)
    offset = opts |> Keyword.get(:offset, 0) |> max(0) |> min(@max_job_id)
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

  @doc "Lists recent root executions for an authenticated owner and a specific worker."
  def list_owner_roots(worker, actor) do
    with {:ok, user} <- BOActor.current_user(actor) do
      worker_name = Oban.Worker.to_string(worker)

      roots =
        Repo.all(
          from job in Job,
            where: job.worker == ^worker_name,
            where: fragment("?->>'tracking_version' = '1'", job.meta),
            where: fragment("?->>'root_job_id' = CAST(? AS text)", job.meta, job.id),
            where: fragment("?->'owner_id' = to_jsonb(?)", job.meta, type(^user.id, :integer)),
            order_by: [desc: job.id],
            limit: 20,
            select: %{id: job.id, state: job.state, result: job.meta["result"]}
        )

      {:ok, roots}
    end
  end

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
    with {:ok, user} <- BOActor.current_user(actor),
         [[result, state_counts, expansion_open?, rows]] <-
           snapshot_rows(root_id, user, limit, offset, include_completed) do
      counts = Map.new(@states, &{&1, Map.get(state_counts, &1, 0)})
      terminal? = not expansion_open? and Enum.all?(@states -- @terminal, &(counts[&1] == 0))
      total = counts |> Map.values() |> Enum.sum()
      {page, rest} = Enum.split(rows, limit)

      {:ok,
       %{
         root_job_id: root_id,
         total: total,
         counts: counts,
         result: result,
         terminal: terminal?,
         successful: terminal? and counts["completed"] == total,
         details: Enum.map(page, &job_detail/1),
         next_offset: if(rest == [], do: nil, else: offset + limit),
         suggested_poll_ms: if(terminal?, do: nil, else: 2_000)
       }}
    else
      _ -> {:error, :job_not_found}
    end
  end

  defp snapshot_rows(root_id, user, limit, offset, include_completed) do
    sql = """
    WITH root AS (
      SELECT meta->'result' AS result
      FROM oban_jobs
      WHERE id = $1 AND meta->>'tracking_version' = '1'
        AND meta->>'root_job_id' = $1::bigint::text AND NOT (meta ? 'parent_job_id')
        AND ($3::boolean OR meta->'owner_id' = to_jsonb($2::bigint))
    ), tree AS (
      SELECT job.id, job.state, job.attempt, job.meta
      FROM oban_jobs AS job CROSS JOIN root
      WHERE job.meta->>'tracking_version' = '1' AND job.meta->>'root_job_id' = $1::bigint::text
    ), state_counts AS (
      SELECT state, count(*) AS count,
        bool_or(meta->>'children_sealed' IS DISTINCT FROM 'true'
          AND state NOT IN ('cancelled', 'discarded')) AS expansion_open
      FROM tree
      GROUP BY state
    ), page AS (
      SELECT id, state, attempt, meta->'parent_job_id' AS parent_job_id,
        meta->>'step' AS step, meta->'result' AS result,
        CASE state WHEN 'executing' THEN 0 WHEN 'available' THEN 1
          WHEN 'retryable' THEN 2 WHEN 'scheduled' THEN 2 WHEN 'completed' THEN 4
          ELSE 3 END AS priority
      FROM tree
      WHERE $4::boolean OR state <> 'completed'
      ORDER BY priority, id
      LIMIT $5 OFFSET $6
    )
    SELECT root.result,
      (SELECT jsonb_object_agg(state, count) FROM state_counts),
      (SELECT bool_or(expansion_open) FROM state_counts),
      COALESCE((SELECT jsonb_agg(to_jsonb(page) - 'priority' ORDER BY priority, id) FROM page), '[]')
    FROM root
    """

    args = [
      root_id,
      user.id,
      user.role.name == "super_admin",
      include_completed,
      limit + 1,
      offset
    ]

    Repo.query!(sql, args).rows
  end

  defp job_detail(job) do
    %{
      id: job["id"],
      state: job["state"],
      attempt: job["attempt"],
      parent_job_id: job["parent_job_id"],
      step: job["step"],
      result: job["result"]
    }
  end

  @doc "Prunes a batch of expired complete trees, returning a cursor when more remain."
  def prune(cutoff, after_id) do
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
end
