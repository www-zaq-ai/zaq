defmodule Zaq.Engine.Workflows.DatabaseState do
  @moduledoc """
  Handle to a persisted run. Existing workflow queries and transactions remain
  the authority for durable execution state.
  """

  import Ecto.Query

  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.Invocation
  alias Zaq.Engine.Workflows.RunNotifications
  alias Zaq.Engine.Workflows.WorkflowRun
  alias Zaq.Repo

  @enforce_keys [:run_id]
  defstruct [:run_id, :attempt, invocation: %Invocation{}]
  @type t :: %__MODULE__{}

  @doc "Locks the durable run row inside the calling transaction."
  def lock_run(run_id) do
    Repo.one(from run in WorkflowRun, where: run.id == ^run_id, lock: "FOR UPDATE")
  end

  @doc "Claims a pending or paused run only if its current state still matches the prepared run."
  def claim(prepared, attempt, invocation \\ %Invocation{}) do
    with {:ok, claimed} = result <-
           Repo.transact(fn -> claim_current(prepared, attempt, invocation) end) do
      RunNotifications.broadcast_run(result)

      {:ok,
       %{
         claimed
         | source_event: prepared.source_event,
           prepared_dag: prepared.prepared_dag,
           prepared_dag_config: prepared.prepared_dag_config,
           prepared_dag_attempt: prepared.prepared_dag_attempt
       }}
    end
  end

  defp claim_current(prepared, attempt, invocation) do
    case lock_run(prepared.id) do
      %{status: status, execution_attempt: prior} = run
      when status in ["pending", "paused"] and status == prepared.status and
             prior == prepared.execution_attempt and prior != attempt ->
        if Invocation.remaining_ms(invocation) == 0,
          do: {:error, :execution_deadline_exceeded},
          else: claim_locked(run, attempt)

      other ->
        claim_error(prepared, other)
    end
  end

  @doc "Reports why the requested start or resume can no longer claim the run."
  def claim_error(_run, nil), do: {:error, :run_not_found}
  def claim_error(%{status: "paused"}, _current), do: {:error, :not_paused}
  def claim_error(_run, %{status: "pending"}), do: {:error, :workflow_already_starting}
  def claim_error(_run, current), do: {:error, {:invalid_run_status, current.status}}

  defp claim_locked(run, attempt) do
    now = DateTime.utc_now(:second)

    run
    |> WorkflowRun.changeset(%{status: "running", started_at: run.started_at || now})
    |> Ecto.Changeset.put_change(:execution_attempt, attempt)
    |> Repo.update()
  end

  @doc "Serializes an attempt's write with lifecycle transitions and rejects superseded attempts."
  def guard(%__MODULE__{run_id: run_id, attempt: attempt, invocation: invocation}, write) do
    case Repo.transaction(fn ->
           require_current_attempt!(run_id, attempt)
           require_budget!(invocation)
           write.()
         end) do
      {:ok, result} -> result
      {:error, :stale_workflow_attempt} -> throw(:stale_workflow_attempt)
      {:error, :execution_deadline_exceeded} -> throw(:execution_deadline_exceeded)
      {:error, reason} -> {:error, reason}
    end
  end

  defp require_budget!(invocation) do
    if Invocation.remaining_ms(invocation) == 0, do: Repo.rollback(:execution_deadline_exceeded)
  end

  defp require_current_attempt!(run_id, attempt) do
    case lock_run(run_id) do
      %{status: status, execution_attempt: ^attempt}
      when status in ["running", "paused"] or (status == "pending" and is_nil(attempt)) ->
        :ok

      _stale ->
        Repo.rollback(:stale_workflow_attempt)
    end
  end
end

defimpl Zaq.Engine.Workflows.ExecutionStore, for: Zaq.Engine.Workflows.DatabaseState do
  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.DatabaseState
  alias Zaq.Engine.Workflows.WorkflowRun

  def get_run!(store), do: Workflows.get_run!(store.run_id)

  def fetch_run(store) do
    case Workflows.get_run(store.run_id) do
      nil -> {:error, :run_not_found}
      run -> {:ok, run}
    end
  end

  def pending_approval(store), do: Workflows.get_pending_approval(store.run_id)

  def apply_decision(store, approval_id, decision, actor),
    do: Workflows.record_review_decision(store.run_id, approval_id, decision, actor)

  def update_run(store, run, attrs) do
    DatabaseState.guard(store, fn -> Workflows.update_run(run, attrs, notify: false) end)
  end

  def steps(store), do: Workflows.list_step_runs(store.run_id)
  def find_step(store, name), do: Workflows.get_step_run_by_name(store.run_id, name)
  def terminal_step(store, name), do: Workflows.get_terminal_step_run(store.run_id, name)

  def start_step(store, attrs) do
    {single_attempt?, attrs} = Map.pop(attrs, :single_attempt, false)

    write_step(store, fn ->
      Workflows.create_step_run(%WorkflowRun{id: store.run_id}, attrs,
        notify: false,
        single_attempt: single_attempt?
      )
    end)
  end

  def finish_step(store, step, {:completed, results, logs}) do
    write_step(store, fn -> Workflows.complete_step_run(step, results, logs, notify: false) end)
  end

  def finish_step(store, step, {:failed, errors, logs, opts}) do
    write_step(store, fn ->
      Workflows.fail_step_run(step, errors, logs, Keyword.put(opts, :notify, false))
    end)
  end

  def finish_step(store, step, {:skipped, metadata}) do
    write_step(store, fn -> Workflows.skip_step_run(step, metadata, [], notify: false) end)
  end

  def finish_step(store, step, :waiting) do
    write_step(store, fn -> Workflows.wait_step_run(step, [], notify: false) end)
  end

  defp write_step(store, write) do
    store
    |> DatabaseState.guard(write)
    |> Workflows.broadcast_step()
  end

  def update_summary(store),
    do: DatabaseState.guard(store, fn -> Workflows.tick_log_summary(store.run_id) end)

  def fail_orphaned_steps(store),
    do: DatabaseState.guard(store, fn -> Workflows.fail_orphaned_step_runs(store.run_id) end)

  def record_step_event(store, step_id, event),
    do: Workflows.record_step_event(step_id, event, store)

  def create_approval(store, attrs),
    do: DatabaseState.guard(store, fn -> Workflows.create_approval(attrs) end)
end
