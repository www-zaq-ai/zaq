defmodule Zaq.Engine.Workflows do
  @moduledoc """
  Public API for workflow management and run lifecycle.

  Permission checks are the caller's responsibility before invoking these
  functions. Use `Zaq.Permissions.can?/4` to gate access.

  All Repo calls are encapsulated here — no direct Repo calls from outside
  this context.
  """

  import Ecto.Query

  require Logger

  alias Jido.AI.Observe
  alias Jido.AI.Runtime.Event, as: RuntimeEvent
  alias Zaq.Contracts.ActionInvocation
  alias Zaq.Engine.EventRegistry

  alias Zaq.Engine.Workflows.{
    Composition,
    CronTriggerWorker,
    DagBuilder,
    DatabaseState,
    EphemeralDriver,
    Execution,
    ExecutionDriver,
    ExecutionStore,
    Invocation,
    PersistedDriver,
    ResultCheckpoint,
    RunNotifications,
    StepApproval,
    Trigger,
    Workflow,
    WorkflowRun
  }

  alias Zaq.Engine.Workflows.Step.Run, as: StepRun
  alias Zaq.Oban.DynamicCron
  alias Zaq.Repo

  @type invocation_reply ::
          {:ok, WorkflowRun.t() | map()} | {:suspended, WorkflowRun.t()} | {:error, term()}

  @type run_trace :: %{
          run_id: binary(),
          workflow_id: binary(),
          workflow_name: String.t() | nil,
          status: String.t(),
          trigger_type: String.t() | nil,
          started_at: DateTime.t() | nil,
          finished_at: DateTime.t() | nil,
          duration_ms: non_neg_integer() | nil,
          steps: [
            %{
              step_name: String.t(),
              step_index: non_neg_integer(),
              status: String.t(),
              started_at: DateTime.t() | nil,
              finished_at: DateTime.t() | nil,
              duration_ms: non_neg_integer() | nil,
              results: map() | nil,
              errors: map() | nil,
              logs: [map()]
            }
          ],
          log_summary: map() | nil
        }

  # --- Run execution ---

  @doc """
  Drives a pending saved-workflow run until it finishes or suspends.

  A persisted driver claims the run before publishing `{:run_started, run}`.
  An ephemeral owner holds execution state in memory and writes only the audit
  selected at creation. Both use the run's snapshotted graph.

  Returns `{:ok, updated_run}` by default. `return: :output` returns
  `{:ok, output}` for the last completed leaf in authored order, or
  `{:suspended, run}` on pause or human review. See `create_and_start_run/4`
  for the deadline and error contracts.
  """
  @spec start_run(Execution.run_reference(), keyword()) :: invocation_reply()
  def start_run(reference, opts \\ []), do: start_execution(reference, opts, :sync)

  @doc """
  Launches a saved-workflow run without waiting for its outcome.

  Returns `:ok` when the driver accepts the launch or `{:error, reason}` if it
  cannot launch. A persisted launch schedules a supervised task; the task
  claims the run and publishes progress through workflow notifications.

  Accepts `timeout_ms` as an execution budget. Async calls cannot request
  `return: :output`; the acknowledgement does not report the eventual outcome.
  """
  @spec start_run_async(Execution.run_reference(), keyword()) :: :ok | {:error, term()}
  def start_run_async(reference, opts \\ []), do: start_execution(reference, opts, :async)

  defp start_execution(reference, opts, launch) do
    with {:ok, invocation} <- Invocation.new(opts, launch) do
      invoke_existing(reference, opts, invocation, :start, launch)
    end
  end

  defp invoke_existing(reference, opts, invocation, operation, launch) do
    with true <- Invocation.opt_in?(invocation),
         {:ok, run_id} <- persisted_reference_id(reference) do
      PersistedDriver.invoke(run_id, invocation, launch, false, fn watcher ->
        drive_execution(reference, opts, invocation, operation, {:isolated, watcher})
      end)
    else
      _default -> drive_execution(reference, opts, invocation, operation, launch)
    end
  end

  defp persisted_reference_id(%WorkflowRun{execution_reference: nil, id: run_id}),
    do: persisted_reference_id(run_id)

  defp persisted_reference_id(run_id) when is_binary(run_id), do: Ecto.UUID.cast(run_id)
  defp persisted_reference_id(_reference), do: :error

  defp drive_execution(reference, opts, invocation, operation, launch) do
    with {:ok, execution} <- Execution.resolve(reference),
         :ok <- Execution.validate_options(execution.run, opts) do
      driver_opts = Keyword.put(opts, :invocation, invocation)
      drive(execution, driver_opts, operation, launch)
    end
  end

  defp drive(execution, opts, :start, launch),
    do: ExecutionDriver.start(execution.driver, execution.run, opts, launch)

  defp drive(execution, opts, :resume, launch),
    do: ExecutionDriver.resume(execution.driver, execution.run, opts, launch)

  @doc "Applies an authorized workflow control to the resolved execution."
  def control_run(execution, %{action: "run.pause"}, _reviewer),
    do: ExecutionDriver.pause(execution.driver, execution.run)

  def control_run(execution, %{action: "run.cancel"}, _reviewer),
    do: ExecutionDriver.cancel(execution.driver, execution.run)

  def control_run(execution, %{action: "run.resume"} = request, _reviewer) do
    with :ok <- Execution.check_transition(:resume, execution.run.status) do
      launch = if Map.get(request, :async) == true, do: :async, else: :sync
      ExecutionDriver.resume(execution.driver, execution.run, [], launch)
    end
  end

  def control_run(execution, request, reviewer) do
    with {:ok, decision} <- control_decision(request),
         {:ok, approval_id} <- control_approval_id(request) do
      decide_review(execution, approval_id, decision, reviewer)
    end
  end

  defp control_approval_id(%{approval_id: id}) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :invalid_approval_id}
    end
  end

  defp control_approval_id(_request), do: {:error, :invalid_approval_id}

  defp control_decision(%{action: "run.approve"} = request) do
    case Map.get(request, :decision, %{}) do
      decision when is_map(decision) -> {:ok, {:approve, decision}}
      _invalid -> {:error, :invalid_decision}
    end
  end

  defp control_decision(%{action: "run.reject"} = request) do
    case Map.get(request, :reason, "rejected") do
      reason when is_binary(reason) -> {:ok, {:reject, reason}}
      _invalid -> {:error, :invalid_reason}
    end
  end

  @doc """
  Creates a pending workflow run and immediately starts it.

  Use this for synchronous trigger paths that do not need to inspect or persist
  the pending run before execution. Use `create_run/4` and `start_run/2`
  separately when callers need a durable pending run boundary.

  `timeout_ms` is an optional positive integer measured from invocation entry,
  including preparation, execution and retries. Expiry stops execution and
  returns `{:error, :timeout}` once the outcome is settled. Cleanup and required
  audit delivery can take longer. A paused or waiting run has no active budget.

  `return: :output` returns the last completed leaf's output instead of the run.
  It uses string map keys and keeps native Records. A failed, incomplete or
  cancelled run returns `{:error, {status, run}}` with an atom status. Specific
  execution errors retain their reason.
  """
  @spec create_and_start_run(Workflow.t(), map(), map(), keyword()) :: invocation_reply()
  def create_and_start_run(%Workflow{} = workflow, source_event, context \\ %{}, opts \\ []) do
    with {:ok, invocation} <- Invocation.new(opts, :sync) do
      create_invocation(workflow, source_event, context, opts, invocation)
    end
  end

  defp create_invocation(workflow, source_event, context, opts, invocation) do
    with :persisted <- Keyword.get(opts, :mode, :persisted),
         true <- Invocation.opt_in?(invocation) do
      create_and_invoke_persisted(workflow, source_event, opts, invocation)
    else
      _default -> create_and_drive(workflow, source_event, context, opts, invocation)
    end
  end

  defp create_and_drive(workflow, source_event, context, opts, invocation) do
    with {:ok, run} <- create_run(workflow, source_event, context, opts) do
      delivery = if Invocation.opt_in?(invocation), do: {:created, :sync}, else: :sync
      drive_execution(run, opts, invocation, :start, delivery)
    end
  end

  defp create_and_invoke_persisted(workflow, source_event, opts, invocation) do
    run_id = Ecto.UUID.generate()

    PersistedDriver.invoke(run_id, invocation, :sync, true, fn watcher ->
      with {:ok, run} <- insert_run(workflow, source_event, opts, run_id) do
        drive_execution(run, opts, invocation, :start, {:isolated, watcher})
      end
    end)
  end

  @doc """
  Guarantees the run carries an executable `prepared_dag`, so the agent only has
  to *run* it (it never builds a DAG).

  Reuses the in-memory DAG for a pending run with matching configuration and deadline.
  Resume rebuilds the DAG with a fresh attempt, even if the caller still holds
  the original prepared graph. A build failure marks the run `failed`,
  dispatches `run.failed`, and returns `{:error, reason}`.
  """
  @spec ensure_prepared_dag(WorkflowRun.t(), module() | nil, Invocation.t()) ::
          {:ok, WorkflowRun.t()} | {:error, term()}
  def ensure_prepared_dag(run, config, invocation \\ %Invocation{})

  def ensure_prepared_dag(
        %WorkflowRun{
          status: "pending",
          prepared_dag: dag,
          prepared_dag_config: config,
          prepared_dag_attempt: attempt,
          prepared_dag_deadline_ms: deadline_ms
        } = run,
        config,
        %Invocation{deadline_ms: deadline_ms} = invocation
      )
      when not is_nil(dag) and not is_nil(attempt) and attempt != run.execution_attempt,
      do: checked_prepared_dag(run, invocation)

  def ensure_prepared_dag(%WorkflowRun{} = run, config, invocation) do
    case prepare_dag(run, config, invocation) do
      {:ok, run} ->
        {:ok, run}

      {:error, :execution_deadline_exceeded} = expiry ->
        expiry

      {:error, reason} ->
        Logger.error("[workflow] run failed to start",
          workflow_id: run.workflow_id,
          run_id: run.id,
          error: inspect(reason)
        )

        attrs = %{
          status: "failed",
          finished_at: DateTime.utc_now(:second),
          log_summary: %{
            error: format_build_error(reason),
            failed_step_count: 0,
            failed_steps: [],
            step_count: 0
          }
        }

        case record_build_failure(run, attrs, invocation) do
          {:ok, _failed} ->
            RunNotifications.publish("run.failed", run)
            {:error, reason}

          {:error, :execution_deadline_exceeded} = expiry ->
            expiry

          _unchanged ->
            {:error, reason}
        end
    end
  end

  defp checked_prepared_dag(run, invocation) do
    if Invocation.remaining_ms(invocation) == 0,
      do: {:error, :execution_deadline_exceeded},
      else: {:ok, run}
  end

  defp record_build_failure(run, attrs, invocation) do
    with {:ok, result} <- Repo.transaction(fn -> update_build_failure(run, attrs, invocation) end) do
      RunNotifications.broadcast_run(result)
    end
  end

  defp update_build_failure(run, attrs, invocation) do
    case DatabaseState.lock_run(run.id) do
      %{status: status, execution_attempt: attempt} = current
      when status == run.status and attempt == run.execution_attempt and
             status in ["pending", "paused"] ->
        if Invocation.remaining_ms(invocation) == 0,
          do: Repo.rollback(:execution_deadline_exceeded),
          else: update_run(current, attrs, notify: false)

      _stale ->
        :unchanged
    end
  end

  @doc """
  Cancels a workflow run that is still in progress.

  Accepts runs in `"pending"`, `"running"`, `"paused"`, or `"waiting"` status. Marks the
  run as `"cancelled"` and marks any in-progress step runs accordingly.
  Returns `{:error, :already_finished}` if the run has already reached a
  terminal state.
  """
  @spec cancel_run(Execution.run_reference(), keyword()) ::
          {:ok, WorkflowRun.t()} | {:error, term()}
  def cancel_run(reference, _opts \\ []) do
    with {:ok, execution} <- Execution.resolve(reference) do
      ExecutionDriver.cancel(execution.driver, execution.run)
    end
  end

  @doc "Records durable cancellation and fences the active attempt before the driver is stopped."
  def record_cancellation(%WorkflowRun{} = run) do
    Repo.transaction(fn ->
      run = lock_control_run(run, :cancel)

      {:ok, cancelled_run} =
        update_run(run, %{status: "cancelled", finished_at: DateTime.utc_now(:second)},
          notify: false
        )

      from(sr in StepRun,
        where:
          sr.workflow_run_id == ^run.id and
            sr.status in ["pending", "running", "waiting", "paused"]
      )
      |> Repo.update_all(set: [status: "cancelled", updated_at: DateTime.utc_now(:second)])

      cancelled_run
    end)
    |> RunNotifications.broadcast_run()
  end

  @doc """
  Pauses a running workflow run immediately.

  Stops the active work and marks both the run and its in-flight steps `"paused"`.
  A persisted pause fences the active attempt before stopping its driver.

  On resume, `StepRunner` sees the `"paused"` step_run as non-terminal
  (not in `completed/failed/skipped/waiting`) and re-executes it from the
  beginning.

  Returns `{:error, :not_running}` if the run is not in `"running"` state.
  """
  @spec pause_run(Execution.run_reference(), keyword()) ::
          {:ok, WorkflowRun.t()} | {:error, term()}
  def pause_run(reference, _opts \\ []) do
    with {:ok, execution} <- Execution.resolve(reference) do
      ExecutionDriver.pause(execution.driver, execution.run)
    end
  end

  @doc "Records a durable pause and fences the active attempt before the driver is stopped."
  def record_pause(%WorkflowRun{} = run) do
    result =
      Repo.transaction(fn ->
        run = lock_control_run(run, :pause)
        {:ok, run} = run |> Ecto.Changeset.change(execution_attempt: nil) |> Repo.update()
        {:ok, paused_run} = update_run(run, %{status: "paused"}, notify: false)
        now = DateTime.utc_now(:second)

        from(sr in StepRun,
          where: sr.workflow_run_id == ^run.id and sr.status == "running"
        )
        |> Repo.update_all(set: [status: "paused", finished_at: now, updated_at: now])

        paused_run
      end)

    with {:ok, paused_run} <- RunNotifications.broadcast_run(result) do
      Repo.all(from sr in StepRun, where: sr.workflow_run_id == ^run.id and sr.status == "paused")
      |> Enum.each(&broadcast_step({:ok, &1}))

      {:ok, paused_run}
    end
  end

  defp lock_control_run(run, operation) do
    case DatabaseState.lock_run(run.id) do
      nil ->
        Repo.rollback(:run_not_found)

      %{status: status, execution_attempt: attempt} = current ->
        with :ok <- Execution.check_transition(operation, status),
             true <- attempt == run.execution_attempt do
          current
        else
          {:error, reason} -> Repo.rollback(reason)
          false -> Repo.rollback(:stale_workflow_attempt)
        end
    end
  end

  @doc """
  Records expiry after the invocation's worker has stopped.

  A claim must match the expired attempt. A pending unclaimed run is writable
  only if this invocation created it. A committed outcome takes precedence.
  """
  def record_execution_timeout(run_id, attempt, created?) do
    result =
      Repo.transact(fn ->
        run_id
        |> DatabaseState.lock_run()
        |> expire_locked_run(attempt, created?)
      end)

    case result do
      {:ok, {:expired, run, steps}} ->
        Enum.each(steps, &broadcast_step({:ok, &1}))
        RunNotifications.broadcast_run({:ok, run})
        RunNotifications.publish("run.failed", run)
        {:ok, :expired}

      other ->
        other
    end
  end

  defp expire_locked_run(
         %{status: "running", execution_attempt: attempt} = run,
         attempt,
         _created?
       )
       when not is_nil(attempt),
       do: fail_expired_run(run)

  defp expire_locked_run(%{status: "pending", execution_attempt: nil} = run, _attempt, true),
    do: fail_expired_run(run)

  defp expire_locked_run(%{status: "paused"} = run, attempt, _created?)
       when not is_nil(attempt),
       do: {:ok, run}

  defp expire_locked_run(%{status: status, execution_attempt: attempt} = run, attempt, _created?)
       when status in ["completed", "failed", "incomplete", "waiting", "cancelled", "interrupted"] do
    expiry_or_outcome(run)
  end

  defp expire_locked_run(%{status: status, execution_attempt: nil} = run, _attempt, true)
       when status in ["failed", "cancelled"],
       do: expiry_or_outcome(run)

  defp expire_locked_run(_unchanged, _attempt, _created?), do: {:ok, :expired}

  defp expiry_or_outcome(%{status: "failed", log_summary: %{"reason" => "execution_timeout"}}),
    do: {:ok, :expired}

  defp expiry_or_outcome(run), do: {:ok, run}

  defp fail_expired_run(run) do
    steps = list_step_runs(run.id)
    {active, settled} = Enum.split_with(steps, &(&1.status in ["running", "waiting"]))

    with {:ok, failed} <- fail_timed_out_steps(active),
         steps = Enum.sort_by(settled ++ failed, & &1.step_index),
         attrs = WorkflowRun.execution_timeout_attrs(steps, DateTime.utc_now(:second)),
         {:ok, updated} <- update_run(run, attrs, notify: false) do
      {:ok, {:expired, updated, failed}}
    end
  end

  defp fail_timed_out_steps(steps) do
    Enum.reduce_while(steps, {:ok, []}, fn step, {:ok, failed} ->
      case fail_step_run(step, WorkflowRun.execution_timeout_error(), step.logs || [],
             notify: false
           ) do
        {:ok, updated} -> {:cont, {:ok, [updated | failed]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  @doc """
  Resumes a paused workflow run from where it stopped.

  Delegates execution to the run's driver. `StepRunner` skips any step whose
  `StepRun` is already `"completed"`, so the run continues from the first
  incomplete step. Returns `{:error, :not_paused}` if the run is not paused.

  Accepts the same options as `start_run/2`. A supplied timeout starts a fresh
  budget for this invocation.
  """
  @spec resume_run(Execution.run_reference(), keyword()) :: invocation_reply()
  def resume_run(reference, opts \\ []), do: resume_execution(reference, opts, :sync)

  @doc """
  Resumes `run` in a supervised background task, decoupled from the calling
  process. See `start_run_async/2` — same launch semantics, same return
  contract (`:ok` or `{:error, reason}`), same reason for existing.
  """
  @spec resume_run_async(Execution.run_reference(), keyword()) :: :ok | {:error, term()}
  def resume_run_async(reference, opts \\ []), do: resume_execution(reference, opts, :async)

  defp resume_execution(reference, opts, launch) do
    with {:ok, invocation} <- Invocation.new(opts, launch) do
      invoke_existing(reference, opts, invocation, :resume, launch)
    end
  end

  @doc """
  Retries an interrupted, failed, or cancelled workflow run by creating a new
  run for the same workflow, reusing the original `source_event`.

  Returns `{:error, :not_retryable}` if the run is not in a retryable state.
  """
  @spec retry_run(WorkflowRun.t(), keyword()) ::
          {:ok, WorkflowRun.t()} | {:error, :not_retryable | Ecto.Changeset.t()}
  def retry_run(run, opts \\ [])

  def retry_run(%WorkflowRun{execution_reference: reference}, _opts)
      when not is_nil(reference),
      do: {:error, :not_retryable}

  def retry_run(%WorkflowRun{} = run, opts) do
    if run.status in ["interrupted", "failed", "cancelled"] do
      workflow = get_workflow!(run.workflow_id)
      create_run(workflow, run.source_event, %{}, Keyword.take(opts, [:mode, :audit_destination]))
    else
      {:error, :not_retryable}
    end
  end

  # --- Workflows ---

  @doc "Returns all workflows ordered by name."
  @spec list_workflows(keyword()) :: [Workflow.t()]
  def list_workflows(_opts \\ []) do
    Repo.all(from w in Workflow, order_by: [asc: w.name])
  end

  @doc """
  Returns all workflows with their run counts and assigned triggers.

  Returns a list of `{workflow, run_count, triggers}` tuples ordered by
  workflow name ascending. Used by the BO list page.
  """
  @spec list_workflows_with_run_counts_and_triggers() :: [
          {Workflow.t(), non_neg_integer(), [Trigger.t()]}
        ]
  def list_workflows_with_run_counts_and_triggers do
    workflows = Repo.all(from w in Workflow, order_by: [asc: w.name])

    Enum.map(workflows, fn w ->
      {w, count_runs(w.id), list_triggers_for_workflow(w.id)}
    end)
  end

  @doc """
  Like `list_workflows_with_run_counts_and_triggers/0` but also includes the
  latest `WorkflowRun` for each workflow (or `nil` when there are no runs).

  Returns `{workflow, run_count, triggers, latest_run}` tuples.
  """
  @spec list_workflows_with_details() :: [
          {Workflow.t(), non_neg_integer(), [Trigger.t()], WorkflowRun.t() | nil}
        ]
  def list_workflows_with_details do
    workflows = Repo.all(from w in Workflow, order_by: [asc: w.name])

    latest_runs =
      from(r in WorkflowRun,
        distinct: r.workflow_id,
        order_by: [asc: r.workflow_id, desc: r.inserted_at],
        select: r
      )
      |> Repo.all()
      |> Map.new(&{&1.workflow_id, &1})

    Enum.map(workflows, fn w ->
      {w, count_runs(w.id), list_triggers_for_workflow(w.id), Map.get(latest_runs, w.id)}
    end)
  end

  @doc "Gets a workflow by id, raising if not found."
  @spec get_workflow!(term()) :: Workflow.t()
  def get_workflow!(id), do: Repo.get!(Workflow, id)

  @doc """
  Creates a workflow.

  Dispatches a `"workflow.created"` event via NodeRouter on success.
  """
  @spec create_workflow(map(), keyword()) :: {:ok, Workflow.t()} | {:error, Ecto.Changeset.t()}
  def create_workflow(attrs, _opts \\ []) do
    case %Workflow{} |> Workflow.changeset(attrs) |> validate_composition() |> Repo.insert() do
      {:ok, workflow} = result ->
        node_router().dispatch(
          Zaq.Event.new(%{action: "workflow.created", workflow_id: workflow.id}, :engine,
            name: :workflow
          )
        )

        result

      error ->
        error
    end
  end

  @doc "Updates an unlocked workflow using its current database state."
  @spec update_workflow(Workflow.t(), map(), keyword()) ::
          {:ok, Workflow.t()} | {:error, term()}
  def update_workflow(%Workflow{} = workflow, attrs, _opts \\ []) do
    Repo.transact(fn ->
      with {:ok, current} <- fetch_workflow_for_write(workflow.id, :unlocked) do
        current |> Workflow.changeset(attrs) |> validate_composition() |> Repo.update()
      end
    end)
  end

  @doc "Archives a workflow (soft-delete). Does not delete run history."
  @spec archive_workflow(Workflow.t(), keyword()) ::
          {:ok, Workflow.t()} | {:error, term()}
  def archive_workflow(%Workflow{} = workflow, _opts \\ []) do
    Repo.transact(fn ->
      with {:ok, current} <- fetch_workflow_for_write(workflow.id, :unlocked) do
        current |> Workflow.changeset(%{status: "archived"}) |> Repo.update()
      end
    end)
  end

  @doc "Locks a saved definition. Only trusted application code may call this operation."
  @spec lock_workflow(Workflow.t()) :: {:ok, Workflow.t()} | {:error, term()}
  def lock_workflow(%Workflow{id: id}), do: set_workflow_lock(id, true)

  @doc "Unlocks a saved definition. Only trusted application code may call this operation."
  @spec unlock_workflow(Workflow.t()) :: {:ok, Workflow.t()} | {:error, term()}
  def unlock_workflow(%Workflow{id: id}), do: set_workflow_lock(id, false)

  defp set_workflow_lock(id, locked?) do
    Repo.transact(fn ->
      with {:ok, current} <- fetch_workflow_for_write(id, :any) do
        current |> Ecto.Changeset.change(locked: locked?) |> Repo.update()
      end
    end)
  end

  defp fetch_workflow_for_write(id, policy) do
    case Repo.one(from workflow in Workflow, where: workflow.id == ^id, lock: "FOR UPDATE") do
      nil -> {:error, :workflow_not_found}
      %Workflow{locked: true} when policy == :unlocked -> {:error, :workflow_locked}
      %Workflow{} = workflow -> {:ok, workflow}
    end
  end

  @doc """
  Permanently deletes a workflow and all associated run history.

  Deletes all `WorkflowRun` rows for the workflow (which cascades to step runs
  and approvals), then deletes the workflow itself (which cascades to
  independent audit entries and trigger links).

  Any trigger whose **only** linked workflow was this one is deleted too (via
  `delete_trigger/1`, so its cron schedule is cleaned up). Triggers still shared
  with other workflows are left intact.
  """
  @spec delete_workflow(Workflow.t(), keyword()) :: {:ok, Workflow.t()} | {:error, term()}
  def delete_workflow(%Workflow{} = workflow, _opts \\ []) do
    with {:ok, {deleted, orphaned_triggers}} <-
           Repo.transact(fn -> delete_unlocked_workflow(workflow.id) end) do
      Enum.each(orphaned_triggers, &delete_trigger/1)
      {:ok, deleted}
    end
  end

  defp delete_unlocked_workflow(id) do
    with {:ok, current} <- fetch_workflow_for_write(id, :unlocked) do
      orphaned_triggers = list_triggers_only_linked_to(id)
      Repo.delete_all(from run in WorkflowRun, where: run.workflow_id == ^id)

      with {:ok, deleted} <- Repo.delete(current), do: {:ok, {deleted, orphaned_triggers}}
    end
  end

  # Triggers linked to `workflow_id` whose only linked workflow is that one, so
  # deleting the workflow would leave them dangling with no workflows.
  defp list_triggers_only_linked_to(workflow_id) do
    workflow_id
    |> list_triggers_for_workflow()
    |> Enum.filter(&(count_workflows_for_trigger(&1.id) == 1))
  end

  defp count_workflows_for_trigger(trigger_id) do
    Repo.aggregate(
      from(tw in "trigger_workflows", where: type(tw.trigger_id, :binary_id) == ^trigger_id),
      :count
    )
  end

  @doc """
  Exports a workflow as a plain map suitable for JSON serialisation.

  The output can be passed back to `import_workflow/1` to recreate the workflow.
  If the workflow has a trigger assigned, the first one is included under
  `"trigger"` so the round-trip re-creates and re-links it.
  """
  @spec export_workflow(Workflow.t()) :: map()
  def export_workflow(%Workflow{} = workflow) do
    steps = serialize_steps(workflow)

    base = %{
      "name" => workflow.name,
      "description" => workflow.description,
      "status" => workflow.status,
      "settings" => workflow.settings || %{},
      "nodes" => steps["nodes"],
      "edges" => steps["edges"]
    }

    case list_triggers_for_workflow(workflow.id) do
      [trigger | _] -> Map.put(base, "trigger", serialize_trigger(trigger))
      [] -> base
    end
  end

  defp serialize_trigger(%Trigger{} = trigger) do
    %{
      "event_name" => trigger.event_name,
      "trigger_type" => trigger.trigger_type,
      "enabled" => trigger.enabled,
      "cron_schedule" => trigger.cron_schedule,
      "execution_mode" => Atom.to_string(trigger.execution_mode),
      "audit_destination" =>
        trigger.audit_destination && Atom.to_string(trigger.audit_destination)
    }
  end

  @doc """
  Creates a workflow from an exported map, optionally with a trigger.

  Always sets `status` to `"active"` regardless of the exported value so the
  workflow is immediately usable after import.

  If the map carries a `"trigger"` object (optional), a trigger is created from
  it and linked to the new workflow. The whole import is transactional: if either
  the workflow or the trigger is invalid, nothing is persisted and
  `{:error, changeset}` is returned — so a half-imported workflow can never
  exist.

  The `"trigger"` object accepts the same fields as `create_trigger/2`
  (`event_name` (required), `trigger_type`, `enabled`, `cron_schedule`,
  `execution_mode`, and `audit_destination`).
  """
  @spec import_workflow(map()) :: {:ok, Workflow.t()} | {:error, Ecto.Changeset.t()}
  def import_workflow(attrs) when is_map(attrs) do
    {trigger_attrs, workflow_attrs} = Map.pop(attrs, "trigger")
    workflow_attrs = Map.put(workflow_attrs, "status", "active")

    Repo.transaction(fn ->
      with {:ok, workflow} <- create_workflow(workflow_attrs),
           {:ok, workflow} <- attach_imported_trigger(workflow, trigger_attrs) do
        workflow
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  # Trigger is optional — no `"trigger"` key means import just the workflow.
  defp attach_imported_trigger(workflow, nil), do: {:ok, workflow}

  defp attach_imported_trigger(workflow, trigger_attrs) when is_map(trigger_attrs) do
    with {:ok, trigger} <- create_trigger(trigger_attrs),
         {:ok, _link} <- assign_workflow_to_trigger(trigger, workflow) do
      {:ok, workflow}
    end
  end

  # A `"trigger"` that is present but not an object is malformed.
  defp attach_imported_trigger(_workflow, _other) do
    changeset =
      %Trigger{}
      |> Trigger.changeset(%{})
      |> Ecto.Changeset.add_error(:event_name, "trigger must be an object with an event_name")

    {:error, changeset}
  end

  # --- Runs ---

  @doc """
  Creates a pending workflow run, snapshotting steps and settings at creation time.

  The `WorkflowRunAgent` reads exclusively from these snapshots — editing the
  workflow after a run starts never affects the in-progress run.

  This function does not execute the run. Call `start_run/2` to transition the
  pending run into execution.

  On success the returned run carries its assembled DAG on the `prepared_dag`
  virtual field (built from the snapshot with the run id so action nodes are
  instrumented). The DAG holds closures and is never persisted — it lives only
  on the in-memory struct. Preparation is best-effort: if the snapshot cannot be
  built (e.g. an invalid workflow) `prepared_dag` stays `nil` and the run is
  still created pending, surfacing the build error when it is started.

  `source_event` must be a map representation of `%Zaq.Event{}`.
  """
  @spec create_run(Workflow.t(), map(), map(), keyword()) ::
          {:ok, WorkflowRun.t()} | {:error, term()}
  def create_run(%Workflow{} = workflow, source_event, _context \\ %{}, opts \\ []) do
    insert_run(workflow, source_event, opts, nil)
  end

  defp insert_run(workflow, source_event, opts, reserved_id) do
    mode = Keyword.get(opts, :mode, :persisted)

    with {:ok, destination} <- Execution.audit_destination(mode, opts) do
      changeset =
        WorkflowRun.changeset(%WorkflowRun{audit_destination: destination}, %{
          workflow_id: workflow.id,
          steps_snapshot: build_run_snapshot(workflow),
          settings_snapshot: workflow.settings,
          source_event: source_event,
          status: "pending"
        })

      create_run_with_mode(changeset, mode, opts, reserved_id)
    end
  end

  defp create_run_with_mode(changeset, :persisted, _opts, reserved_id)
       when is_binary(reserved_id) do
    with {:ok, run} <- changeset |> Ecto.Changeset.put_change(:id, reserved_id) |> Repo.insert() do
      RunNotifications.broadcast("workflow:#{run.workflow_id}", {:run_created, run})
      {:ok, run}
    end
  end

  defp create_run_with_mode(changeset, :persisted, opts, nil) do
    case Repo.insert(changeset) do
      {:ok, run} ->
        run =
          case prepare_dag(run, Keyword.get(opts, :config)) do
            {:ok, prepared_run} -> prepared_run
            {:error, _reason} -> run
          end

        RunNotifications.broadcast("workflow:#{run.workflow_id}", {:run_created, run})
        {:ok, run}

      {:error, _reason} = error ->
        error
    end
  end

  defp create_run_with_mode(changeset, :ephemeral, opts, nil) do
    with {:ok, run} <- Ecto.Changeset.apply_action(changeset, :insert) do
      id = Ecto.UUID.generate()
      reference = {node(), id, Ecto.UUID.generate()}
      run = %{run | id: id, execution_reference: reference, prepared_dag_config: opts[:config]}
      EphemeralDriver.create(run)
    end
  end

  # Snapshots the workflow's steps and splices any `"workflow"` reference nodes
  # inline (D1/D2: resolved fresh per run, frozen into this snapshot for the run's
  # lifetime). Best-effort: on a composition error the raw snapshot is kept so the
  # build error surfaces at start time rather than blocking run creation.
  defp build_run_snapshot(%Workflow{} = workflow) do
    raw = serialize_steps(workflow)

    case Composition.expand(raw, &resolve_workflow_ref/1) do
      {:ok, flat} -> flat
      {:error, _reason} -> raw
    end
  end

  defp resolve_workflow_ref(id) do
    case Repo.get(Workflow, id) do
      nil -> {:error, {:workflow_ref_not_found, id}}
      %Workflow{} = workflow -> {:ok, serialize_steps(workflow)}
    end
  end

  # Save-time composition validation (D5): rejects dangling references, single
  # root/leaf violations, reference cycles, and any composition whose flattened
  # graph is not acyclic. The resolver is self-aware — it returns the workflow's
  # own *pending* snapshot for its id, so a cycle introduced by the edit being
  # saved (e.g. B -> A -> B) is detected before it persists.
  defp validate_composition(%Ecto.Changeset{valid?: false} = changeset), do: changeset

  defp validate_composition(%Ecto.Changeset{} = changeset) do
    applied = Ecto.Changeset.apply_changes(changeset)
    snapshot = serialize_steps(applied)

    case Composition.validate(snapshot, composition_resolver(applied.id, snapshot)) do
      :ok ->
        changeset

      {:error, reason} ->
        Ecto.Changeset.add_error(changeset, :nodes, "invalid workflow composition",
          reason: reason
        )
    end
  end

  defp composition_resolver(self_id, self_snapshot) do
    fn
      ^self_id when not is_nil(self_id) -> {:ok, self_snapshot}
      id -> resolve_workflow_ref(id)
    end
  end

  defp prepare_dag(%WorkflowRun{} = run, config, invocation \\ %Invocation{}) do
    attempt = Ecto.UUID.generate()
    execution = Execution.persisted(run.id, run.audit_destination, attempt, invocation)

    with {:ok, _run} <- checked_prepared_dag(run, invocation),
         {:ok, dag} <-
           DagBuilder.build(run.steps_snapshot,
             run_id: run.id,
             config: config,
             workflow_execution: execution
           ) do
      prepared = %{
        run
        | prepared_dag: dag,
          prepared_dag_config: config,
          prepared_dag_attempt: attempt,
          prepared_dag_deadline_ms: invocation.deadline_ms
      }

      checked_prepared_dag(prepared, invocation)
    end
  end

  defp serialize_steps(%Workflow{nodes: nodes, edges: edges}) do
    %{
      "nodes" =>
        Enum.map(nodes || [], fn n ->
          %{
            "name" => n.name,
            "type" => n.type,
            "module" => n.module,
            "index" => n.index,
            "params" => n.params || %{}
          }
        end),
      "edges" =>
        Enum.map(edges || [], fn e ->
          edge = %{"from" => e.from, "to" => e.to}
          edge = if e.condition, do: Map.put(edge, "condition", e.condition), else: edge
          if map_size(e.mapping || %{}) > 0, do: Map.put(edge, "mapping", e.mapping), else: edge
        end)
    }
  end

  @doc "Gets a workflow run by id, returning nil if not found."
  @spec get_run(term()) :: WorkflowRun.t() | nil
  def get_run(id), do: Repo.get(WorkflowRun, id)

  @doc "Gets a workflow run by id, raising if not found."
  @spec get_run!(term()) :: WorkflowRun.t()
  def get_run!(id), do: Repo.get!(WorkflowRun, id)

  @doc "Updates a workflow run."
  @spec update_run(WorkflowRun.t(), map(), keyword()) ::
          {:ok, WorkflowRun.t()} | {:error, Ecto.Changeset.t()}
  def update_run(%WorkflowRun{} = run, attrs, opts \\ []) do
    run
    |> WorkflowRun.changeset(attrs)
    |> Repo.update()
    |> maybe_broadcast(opts, &RunNotifications.broadcast_run/1)
  end

  @doc """
  Snapshots the current step state into `log_summary` on the run.

  Called by `StepRunner` after every terminal step transition so the summary
  reflects live progress rather than only the final outcome.
  """
  @spec tick_log_summary(binary()) :: :ok
  def tick_log_summary(run_id) when is_binary(run_id) do
    step_runs = list_step_runs(run_id)

    failed_steps =
      step_runs
      |> Enum.filter(&(&1.status == "failed"))
      |> Enum.map(& &1.step_name)

    from(r in WorkflowRun, where: r.id == ^run_id)
    |> Repo.update_all(set: [log_summary: WorkflowRun.summarize_steps(step_runs, failed_steps)])

    :ok
  end

  @doc """
  Lists runs for a workflow, ordered by insertion time descending.

  Accepts `limit:` and `offset:` opts for pagination. When omitted, all runs
  are returned.
  """
  @spec list_runs(term(), keyword()) :: [WorkflowRun.t()]
  def list_runs(workflow_id, opts \\ []) do
    limit = Keyword.get(opts, :limit)
    offset = Keyword.get(opts, :offset, 0)

    query =
      from r in WorkflowRun,
        where: r.workflow_id == ^workflow_id,
        order_by: [desc: r.inserted_at, desc: r.id]

    query = if limit, do: from(r in query, limit: ^limit, offset: ^offset), else: query
    Repo.all(query)
  end

  @doc "Returns the total number of runs for a workflow."
  @spec count_runs(term()) :: non_neg_integer()
  def count_runs(workflow_id) do
    Repo.one(from r in WorkflowRun, where: r.workflow_id == ^workflow_id, select: count(r.id))
  end

  @doc """
  Returns all runs stuck in a non-terminal state that can never resume on their
  own — `"running"` and `"pending"`.

  Recovery callers must establish which candidates they can safely interrupt.
  """
  @spec list_stale_runs(keyword()) :: [WorkflowRun.t()]
  def list_stale_runs(_opts \\ []) do
    Repo.all(from r in WorkflowRun, where: r.status in ["running", "pending"])
  end

  @doc """
  Marks a workflow run as `"interrupted"` — its driving process is gone and it
  will never reach a terminal state on its own.

  Idempotent: returns `{:ok, run}` immediately if the run is already in a
  terminal state (`completed`, `failed`, `cancelled`, `incomplete`,
  `interrupted`).

  In a single transaction:
  - Sets run `status: "interrupted"` and `finished_at`.
  - Bulk-marks any in-flight `StepRun` rows (`status: "running"`) as `"failed"`
    with an error built from `:reason`/`:message` opts.

  Callers that actually observed *why* the driver died (e.g. `RunWatcher`,
  which monitors the driving process and sees its real `:DOWN` exit reason)
  should pass `reason:`/`message:` describing that. With no opts, this
  defaults to `reason: "node_shutdown"` — accurate only for the boot-time
  sweep (`StartupRecovery`/`RunRecoveryWorker`), which finds a run stuck
  `"running"` with no driver alive at all because the *entire node* restarted,
  and genuinely has no other signal to report.

  After commit, dispatches a `"run.interrupted"` event (fire-and-forget).
  """
  @spec interrupt_run(WorkflowRun.t(), keyword()) ::
          {:ok, WorkflowRun.t()} | {:error, Ecto.Changeset.t()}
  def interrupt_run(run, opts \\ [])

  def interrupt_run(%WorkflowRun{status: status} = run, _opts)
      when status in ["completed", "failed", "cancelled", "incomplete", "interrupted"],
      do: {:ok, run}

  def interrupt_run(%WorkflowRun{} = run, opts) do
    case Repo.transaction(fn -> interrupt_current_run(run, opts) end) do
      {:ok, {:unchanged, current}} ->
        {:ok, current}

      {:ok, {:interrupted, interrupted}} ->
        RunNotifications.broadcast_run({:ok, interrupted})

        RunNotifications.publish("run.interrupted", interrupted)
        {:ok, interrupted}

      {:error, _reason} = error ->
        error
    end
  end

  defp interrupt_current_run(run, opts) do
    current = DatabaseState.lock_run(run.id)

    if current && current.execution_attempt == run.execution_attempt &&
         current.status == run.status &&
         (!Keyword.get(opts, :recovery, false) or current.status in ["pending", "running"]) do
      now = DateTime.utc_now(:second)

      errors = %{
        reason: Keyword.get(opts, :reason, "node_shutdown"),
        message: Keyword.get(opts, :message, "Server restarted during execution")
      }

      current = %{current | source_event: run.source_event}

      {:ok, interrupted} =
        update_run(current, %{status: "interrupted", finished_at: now}, notify: false)

      from(sr in StepRun, where: sr.workflow_run_id == ^run.id and sr.status == "running")
      |> Repo.update_all(
        set: [status: "failed", errors: errors, finished_at: now, updated_at: now]
      )

      {:interrupted, interrupted}
    else
      {:unchanged, current || run}
    end
  end

  @doc """
  Proactively interrupts the runs **this node is actively driving** that are
  still `"running"`/`"pending"` — called from the application's prep_stop
  callback while it still knows *why* it's stopping (a deliberate
  restart/deploy), before anything is orphaned.

  Scoped to locally-driven runs on purpose. `list_stale_runs/1` is a *global*
  query, but a driving process only ever registers itself in the node-local
  `RunRegistry`. In a multi-`:engine`-node deployment (e.g. a rolling deploy),
  interrupting every stale run globally would wrongly kill runs still executing
  on peer nodes and fail their step rows out from under a live driver. So we
  intersect the global stale set with the runs whose driver lives on *this*
  node. A durable claim must also match the locally registered attempt.

  When the run registry is already gone (the root supervisor exited first, so
  `prep_stop/1` runs after the engine tree and `Repo` have stopped), local
  ownership cannot be determined: nothing is read from or written to the
  database and `:ok` is returned. A missing registry cannot prove a claim is orphaned.

  Options: `:reason`, `:message` (recorded on interrupted step rows) and
  `:registry` (the run registry to read; defaults to `RunRegistry`).
  """
  @spec interrupt_in_flight_runs(keyword()) :: :ok
  def interrupt_in_flight_runs(opts \\ []) do
    reason = Keyword.get(opts, :reason, "graceful_shutdown")

    message =
      Keyword.get(
        opts,
        :message,
        "The application was stopped for a restart or deploy while this run was executing."
      )

    # `:registry` names the node-local run registry (default `RunRegistry`).
    # When it is gone — an abnormal shutdown already tore the engine tree down —
    # local ownership cannot be determined, so nothing is interrupted.
    registry = Keyword.get(opts, :registry, Zaq.Engine.Workflows.RunRegistry)

    with {:ok, local_attempts} <- locally_driven_attempts(registry) do
      list_stale_runs()
      |> Enum.filter(&local_attempt?(&1, local_attempts))
      |> Enum.each(&interrupt_run(&1, reason: reason, message: message, recovery: true))
    end

    :ok
  end

  defp local_attempt?(%{id: id, execution_attempt: nil}, attempts),
    do: Map.has_key?(attempts, id)

  defp local_attempt?(%{id: id, execution_attempt: attempt}, attempts),
    do: Map.get(attempts, id) == attempt

  # Run ids whose driving process is registered on *this* node. `RunRegistry` is
  # a node-local `:unique` Registry (see `Zaq.Engine.Supervisor`), so its keys
  # are exactly the runs this node drives — never a peer's.
  #
  # `Registry.select/2` raises `ArgumentError` once an ETS table it reads is gone.
  # A table only disappears when its owner exits (the registry supervisor owns
  # the metadata table; each partition owns its key/pid tables), unless someone
  # deleted it by hand. A stopping registry loses a partition's tables *before*
  # its supervisor exits and unregisters its name, and a suspended or slow
  # supervisor can stay registered and alive indefinitely, so neither the name
  # nor the supervisor says whether the registry is usable. Instead the owners
  # are captured *before* selecting, from the registry's metadata table (plain
  # ETS reads and `Process.alive?/1`; never a call into the registry processes,
  # which could block on a suspended supervisor). If selecting fails and any
  # captured owner is dead, the registry (or that generation of it) is gone:
  # `:unavailable`. If every owner is alive the failure is a genuine fault and
  # is re-raised.
  defp locally_driven_attempts(registry) do
    case Process.whereis(registry) do
      nil ->
        :unavailable

      pid ->
        owners = [pid | registry_table_owners(registry)]

        try do
          entries = Registry.select(registry, [{{:"$1", :_, :"$2"}, [], [{{:"$1", :"$2"}}]}])
          {:ok, Map.new(entries)}
        rescue
          error in ArgumentError ->
            if Enum.all?(owners, &Process.alive?/1),
              do: reraise(error, __STACKTRACE__),
              else: :unavailable
        end
    end
  end

  # Pids owning the tables of a `Registry` (Elixir 1.20 layout): the metadata
  # table named after the registry is owned by the registry supervisor; its
  # `-1` row (single partition) or `{index, key_tid, {partition_pid, pid_tid}}`
  # rows (several partitions) name the partition processes that own the key and
  # pid tables. Any other shape yields no extra owners, so classification
  # falls back to the supervisor pid alone.
  defp registry_table_owners(registry) do
    table_owner =
      case :ets.info(registry, :owner) do
        pid when is_pid(pid) -> [pid]
        _ -> []
      end

    table_owner ++ Enum.flat_map(:ets.tab2list(registry), &registry_partition_pids/1)
  rescue
    ArgumentError -> []
  end

  defp registry_partition_pids({-1, info}) when tuple_size(info) == 5 do
    case elem(info, 3) do
      {pid, _pid_tid} when is_pid(pid) -> [pid]
      _ -> []
    end
  end

  defp registry_partition_pids({index, _key_tid, {pid, _pid_tid}})
       when is_integer(index) and index >= 0 and is_pid(pid),
       do: [pid]

  defp registry_partition_pids(_row), do: []

  @doc """
  Bulk-fails any `StepRun` rows still `"running"` for `run_id`.

  Used by `WorkflowRunAgent.finalize/2`'s "crash cursor" path: a row stuck at
  `"running"` after a react cycle means that step's own execution never wrote
  back an outcome (typically left behind by an earlier interrupted/crashed
  attempt this run's DAG traversal does not revisit). That's already reason
  enough to fail the *run* — this closes the other half of the gap by
  resolving the *step* itself instead of leaving it `"running"` forever
  alongside a run that shows `"failed"`.
  """
  @spec fail_orphaned_step_runs(String.t(), keyword()) :: :ok
  def fail_orphaned_step_runs(run_id, opts \\ []) do
    reason = Keyword.get(opts, :reason, "orphaned_step")

    message =
      Keyword.get(
        opts,
        :message,
        "This step never reported an outcome — it was left running by an earlier, " <>
          "incomplete execution attempt."
      )

    now = DateTime.utc_now(:second)

    from(sr in StepRun, where: sr.workflow_run_id == ^run_id and sr.status == "running")
    |> Repo.update_all(
      set: [
        status: "failed",
        errors: %{reason: reason, message: message},
        finished_at: now,
        updated_at: now
      ]
    )

    :ok
  end

  # --- Step runs ---

  @doc """
  Records one nested Action lifecycle event under its captured step-run root.

  This internal, local execution-fact API is synchronous and idempotent by event
  ID. A row lock protects concurrent appends; lifecycle state/results/logs are
  untouched, including for late valid evidence. Only supported metadata enters
  JSON; runtime objects are discarded and secrets redacted. Broadcasts occur
  after commit and retain the existing step-snapshot contract. Presentation can
  merge diagnostic events by ID without taking ownership of persistence.
  """
  @spec record_step_event(binary(), RuntimeEvent.t(), DatabaseState.t() | nil) ::
          {:ok, StepRun.t()} | {:error, term()}
  def record_step_event(step_id, event, store \\ nil)

  def record_step_event(step_id, %RuntimeEvent{} = event, store) when is_binary(step_id) do
    if valid_step_event?(step_id, event) do
      record_valid_step_event(step_id, event, store)
    else
      {:error, :invalid_trace_event}
    end
  end

  def record_step_event(_step_id, _event, _store), do: {:error, :invalid_trace_event}

  @doc "Validates and projects a nested Action event without writing it."
  def step_event(step_id, run_id, %RuntimeEvent{request_id: run_id} = event) do
    if valid_step_event?(step_id, event),
      do: {:ok, step_event_evidence(event)},
      else: {:error, :invalid_trace_event}
  end

  def step_event(_step_id, _run_id, _event), do: {:error, :invalid_trace_event}

  defp record_valid_step_event(step_id, event, store) do
    case write_step_event(store, fn -> append_step_event(step_id, event) end) do
      {:inserted, step} -> broadcast_step({:ok, step})
      {:duplicate, step} -> {:ok, step}
      {:error, reason} -> {:error, reason}
    end
  end

  defp write_step_event(nil, append) do
    with {:ok, result} <- Repo.transaction(append), do: result
  end

  defp write_step_event(store, append), do: DatabaseState.guard(store, append)

  defp append_step_event(step_id, event) do
    step = Repo.one(from s in StepRun, where: s.id == ^step_id, lock: "FOR UPDATE")
    if is_nil(step), do: Repo.rollback(:step_not_found)
    if event.request_id != step.workflow_run_id, do: Repo.rollback(:invalid_trace_event)

    if Enum.any?(step.trace_events, &(&1["id"] == event.id)) do
      {:duplicate, step}
    else
      evidence = step_event_evidence(event)

      updated =
        step
        |> StepRun.changeset(%{trace_events: step.trace_events ++ [evidence]})
        |> Repo.update!()

      {:inserted, updated}
    end
  end

  defp valid_step_event?(step_id, event) do
    root = "workflow_step:#{step_id}"
    path = event.data[:invocation_path]

    with true <- event.kind in [:tool_started, :tool_completed],
         true <- is_binary(event.id) and event.id != "",
         true <- event.data[:origin] == "zaq_action",
         [^root, _segment | _rest] <- path,
         true <- ActionInvocation.valid_path?(path, event.tool_call_id) do
      event.data[:parent_id] == ActionInvocation.id(Enum.drop(path, -1))
    else
      _ -> false
    end
  rescue
    _ -> false
  end

  defp step_event_evidence(event) do
    data =
      Map.take(event.data, [
        :origin,
        :invocation_path,
        :parent_id,
        :arguments,
        :result,
        :outcome,
        :duration_ms
      ])

    event
    |> Map.from_struct()
    |> Map.take([:id, :kind, :at_ms, :request_id, :run_id, :tool_call_id, :tool_name])
    |> Map.put(:data, data)
    |> trace_json_value()
    |> Observe.sanitize_transport_payload()
    |> Jason.encode!()
    |> Jason.decode!()
  end

  # Callback evidence already excludes artifact bytes. Reject unexpected typed
  # runtime values instead of converting arbitrary structs or inspecting secrets.
  defp trace_json_value(%_{}), do: nil

  defp trace_json_value(map) when is_map(map),
    do: Map.new(map, fn {k, v} -> {k, trace_json_value(v)} end)

  defp trace_json_value(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> trace_json_value()

  defp trace_json_value(list) when is_list(list), do: Enum.map(list, &trace_json_value/1)

  defp trace_json_value(value)
       when is_pid(value) or is_reference(value) or is_function(value) or is_port(value), do: nil

  defp trace_json_value(value), do: value

  @doc """
  Creates a step run row with `status: running` before a step executes.
  This is the crash-safe cursor — on node restart, the agent queries these rows
  to resume from the correct step.
  """
  @spec create_step_run(WorkflowRun.t(), map(), keyword()) ::
          {:ok, StepRun.t()} | {:error, Ecto.Changeset.t()}
  def create_step_run(%WorkflowRun{} = run, attrs, opts \\ []) do
    attrs =
      attrs
      |> Map.put(:workflow_run_id, run.id)
      |> Map.put_new(:started_at, DateTime.utc_now(:second))

    %StepRun{}
    |> StepRun.changeset(attrs)
    |> Repo.insert()
    |> maybe_broadcast(opts, &broadcast_step/1)
  end

  @doc """
  Marks a step run as completed, recording the result map and finished_at.

  Accepts an optional `logs` list — structured log entries emitted by the action.
  Each entry should be a map with at least `%{level: "info"|"warn"|"error", message: string}`.
  """
  @spec complete_step_run(StepRun.t(), map(), [map()], keyword()) ::
          {:ok, StepRun.t()} | {:error, Ecto.Changeset.t()}
  def complete_step_run(%StepRun{} = step_run, results, logs \\ [], opts \\ []) do
    step_run
    |> StepRun.changeset(%{
      status: "completed",
      results: results,
      logs: logs,
      finished_at: DateTime.utc_now(:second)
    })
    |> Ecto.Changeset.put_change(:result_checkpoint, ResultCheckpoint.metadata(results))
    |> Repo.update()
    |> maybe_broadcast(opts, &broadcast_step/1)
  end

  @doc """
  Marks a step run as failed, recording the error map, optional logs, and finished_at.

  The optional `:results` value retains diagnostic output supplied by a failed
  Action. It does not complete the step or add the output to downstream cascade.
  Without this option, existing results remain untouched.
  """
  @spec fail_step_run(StepRun.t(), map(), [map()], keyword()) ::
          {:ok, StepRun.t()} | {:error, Ecto.Changeset.t()}
  def fail_step_run(%StepRun{} = step_run, errors, logs \\ [], opts \\ []) do
    attrs = %{
      status: Keyword.get(opts, :status, "failed"),
      errors: errors,
      logs: logs,
      finished_at: DateTime.utc_now(:second)
    }

    attrs =
      case Keyword.fetch(opts, :results) do
        {:ok, results} -> Map.put(attrs, :results, results)
        :error -> attrs
      end

    step_run
    |> StepRun.changeset(attrs)
    |> Repo.update()
    |> maybe_broadcast(opts, &broadcast_step/1)
  end

  @doc "Marks a step run as skipped when a condition evaluated to false."
  @spec skip_step_run(StepRun.t(), map(), [map()], keyword()) ::
          {:ok, StepRun.t()} | {:error, Ecto.Changeset.t()}
  def skip_step_run(%StepRun{} = step_run, metadata \\ %{}, logs \\ [], opts \\ []) do
    step_run
    |> StepRun.changeset(%{
      status: "skipped",
      results: metadata,
      logs: logs,
      finished_at: DateTime.utc_now(:second)
    })
    |> Repo.update()
    |> maybe_broadcast(opts, &broadcast_step/1)
  end

  @doc "Marks a step run as waiting, suspending it pending human approval."
  @spec wait_step_run(StepRun.t(), [map()], keyword()) ::
          {:ok, StepRun.t()} | {:error, Ecto.Changeset.t()}
  def wait_step_run(%StepRun{} = step_run, logs \\ [], opts \\ []) do
    step_run
    |> StepRun.changeset(%{status: "waiting", logs: logs})
    |> Repo.update()
    |> maybe_broadcast(opts, &broadcast_step/1)
  end

  # --- Approval lifecycle ---

  @doc "Creates a StepApproval record for a human-in-the-loop step."
  @spec create_approval(map(), keyword()) ::
          {:ok, StepApproval.t()} | {:error, Ecto.Changeset.t()}
  def create_approval(attrs, _opts \\ []) do
    %StepApproval{}
    |> StepApproval.changeset(attrs)
    |> Repo.insert()
  end

  @doc "Returns a StepApproval by its unique token, or nil."
  @spec get_approval_by_token(String.t(), keyword()) :: StepApproval.t() | nil
  def get_approval_by_token(token, _opts \\ []) do
    Repo.get_by(StepApproval, approval_token: token)
  end

  @doc "Returns the pending StepApproval for a run, or nil."
  @spec get_pending_approval(Execution.run_reference(), keyword()) ::
          StepApproval.t() | nil | {:error, term()}
  def get_pending_approval(run, opts \\ [])

  def get_pending_approval(%WorkflowRun{execution_reference: reference}, _opts)
      when not is_nil(reference),
      do: get_pending_approval(reference)

  def get_pending_approval({_owner, _id, _incarnation} = reference, _opts) do
    with {:ok, execution} <- Execution.resolve(reference) do
      ExecutionStore.pending_approval(execution.store)
    end
  end

  def get_pending_approval(%WorkflowRun{id: id}, opts), do: get_pending_approval(id, opts)

  def get_pending_approval(run_id, _opts) do
    Repo.one(
      from approval in StepApproval,
        left_join: step in StepRun,
        on:
          step.workflow_run_id == approval.workflow_run_id and
            step.step_name == approval.step_name and step.status == "waiting",
        where: approval.workflow_run_id == ^run_id and approval.status == "pending",
        order_by: [asc_nulls_last: step.step_index, asc: approval.inserted_at, asc: approval.id],
        limit: 1
    )
  end

  defp decide_review(execution, approval_id, {:approve, _payload} = decision, actor) do
    with {:ok, run} <-
           ExecutionStore.apply_decision(execution.store, approval_id, decision, actor) do
      ExecutionDriver.resume(execution.driver, run, [], :sync)
    end
  end

  defp decide_review(execution, approval_id, decision, actor),
    do: ExecutionStore.apply_decision(execution.store, approval_id, decision, actor)

  @doc "Records a durable decision, step outcome and run transition in one transaction."
  def record_review_decision(run_id, approval_id, decision, actor) do
    result =
      Repo.transaction(fn ->
        {run, approval} = lock_pending_review(run_id, approval_id)
        {approval_attrs, step_outcome} = review_decision(decision, actor)

        with {:ok, _} <- Repo.update(StepApproval.changeset(approval, approval_attrs)),
             {:ok, step} <- record_review_step(run.id, approval.step_name, step_outcome),
             attrs =
               review_run_attrs(decision, approval.step_name, fn -> list_step_runs(run.id) end),
             {:ok, run} <- update_run(run, attrs, notify: false) do
          {run, step}
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    with {:ok, {run, step}} <- result do
      broadcast_step({:ok, step})
      RunNotifications.broadcast_run({:ok, run})
    end
  end

  @doc "Builds the approval record and step outcome for a review decision."
  def review_decision({:approve, decision}, actor) do
    {%{
       status: "approved",
       decision: decision,
       approved_by: actor,
       approved_at: DateTime.utc_now(:second)
     }, {:completed, %{approved: true, decision: decision, approved_by: actor}}}
  end

  def review_decision({:reject, reason}, actor) do
    {%{status: "rejected", approved_by: actor, approved_at: DateTime.utc_now(:second)},
     {:failed, %{rejected: true, reason: reason}}}
  end

  @doc "Builds the run transition after a review decision has updated the step."
  def review_run_attrs({:approve, _decision}, _step_name, _steps), do: %{status: "paused"}

  def review_run_attrs({:reject, reason}, step_name, steps) do
    %{
      status: "failed",
      finished_at: DateTime.utc_now(:second),
      log_summary: build_rejection_log_summary(steps.(), step_name, reason)
    }
  end

  defp record_review_step(run_id, step_name, outcome) do
    waiting =
      from step in StepRun, where: step.workflow_run_id == ^run_id and step.status == "waiting"

    case Repo.get_by(waiting, step_name: step_name) do
      %StepRun{} = step ->
        finish_review_step(step, outcome)

      nil ->
        {:error, :already_decided}
    end
  end

  defp finish_review_step(step, {:completed, results}) do
    prior_steps = completed_steps_before(step.workflow_run_id, step.step_index)
    complete_step_run(step, approved_step_results(prior_steps, step, results), [], notify: false)
  end

  defp finish_review_step(step, {:failed, errors}),
    do: fail_step_run(step, errors, [], notify: false)

  # Reads the most recent completed step before `step_index` and returns its
  # accumulated cascade. Each completed action step stores its full cumulative
  # cascade, so the most recent one holds all prior step data.
  #
  # Edge guard steps share their source action's `step_index` but complete with
  # empty results (no `__cascade__`). Selecting strictly by `step_index` would
  # tie an action with its outgoing edge and pick non-deterministically, dropping
  # the cascade when the edge wins. Instead, scan completed steps newest-first
  # and take the first that actually carries a cascade.
  defp completed_steps_before(run_id, step_index) do
    from(sr in StepRun,
      where:
        sr.workflow_run_id == ^run_id and sr.step_index < ^step_index and
          sr.status == "completed",
      order_by: [desc: sr.step_index, desc: sr.inserted_at]
    )
    |> Repo.all()
  end

  @doc "Adds an accepted review decision to the cascade restored from earlier steps."
  def approved_step_results(prior_steps, waiting_step, results) do
    prior_cascade =
      prior_steps
      |> Enum.filter(&(&1.step_index < waiting_step.step_index and &1.status == "completed"))
      |> Enum.sort_by(&{&1.step_index, DateTime.to_unix(&1.inserted_at, :microsecond)}, :desc)
      |> Enum.find_value(%{}, fn
        %StepRun{results: saved} = step when is_map(saved) ->
          replayed = StepRun.replay_results(step)
          Map.get(replayed, "__cascade__", Map.get(replayed, :__cascade__))

        _step ->
          nil
      end)

    Map.put(results, :__cascade__, Map.put(prior_cascade, waiting_step.step_name, results))
  end

  @doc "Checks that the run is waiting and its selected approval is still pending."
  def validate_pending_review(%WorkflowRun{status: "waiting"}, %StepApproval{status: "pending"}),
    do: :ok

  def validate_pending_review(%WorkflowRun{status: "waiting"}, _approval),
    do: {:error, :already_decided}

  def validate_pending_review(_run, _approval), do: {:error, :not_waiting}

  defp lock_pending_review(run_id, approval_id) do
    run = Repo.one(from r in WorkflowRun, where: r.id == ^run_id, lock: "FOR UPDATE")

    approval =
      Repo.one(
        from a in StepApproval,
          where: a.id == ^approval_id and a.workflow_run_id == ^run_id,
          lock: "FOR UPDATE"
      )

    case validate_pending_review(run, approval) do
      :ok -> {run, approval}
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  @doc "Returns the most recent Step.Run with the given step name, or nil."
  @spec get_step_run_by_name(binary(), String.t(), keyword()) :: StepRun.t() | nil
  def get_step_run_by_name(run_id, step_name, _opts \\ []) do
    Repo.one(
      from sr in StepRun,
        where: sr.workflow_run_id == ^run_id and sr.step_name == ^step_name,
        order_by: [desc: sr.inserted_at, desc: sr.id],
        limit: 1
    )
  end

  @doc "Returns the completed StepRun for a given run and step name, or nil."
  @spec get_completed_step_run(binary(), String.t(), keyword()) :: StepRun.t() | nil
  def get_completed_step_run(run_id, step_name, _opts \\ []) do
    Repo.get_by(StepRun, workflow_run_id: run_id, step_name: step_name, status: "completed")
  end

  @doc "Returns the most recent terminal StepRun (completed/failed/skipped/waiting) for a step, or nil."
  @spec get_terminal_step_run(binary(), String.t()) :: StepRun.t() | nil
  def get_terminal_step_run(run_id, step_name) do
    Repo.one(
      from sr in StepRun,
        where:
          sr.workflow_run_id == ^run_id and sr.step_name == ^step_name and
            sr.status in ["completed", "failed", "failed_fatal", "skipped", "waiting"],
        order_by: [desc: sr.inserted_at, desc: sr.id],
        limit: 1
    )
  end

  @doc """
  Returns all step runs for a workflow run, ordered by step_index ascending.

  Used by `WorkflowRunAgent` on boot to rehydrate:
  - All `completed` rows → rebuild `previous_results` map
  - Last `running` row → the step to resume (was mid-flight on crash)
  """
  @spec list_step_runs(term(), keyword()) :: [StepRun.t()]
  def list_step_runs(run_id, _opts \\ []) do
    Repo.all(
      from sr in StepRun,
        where: sr.workflow_run_id == ^run_id,
        order_by: [asc: sr.step_index]
    )
  end

  # --- Trace ---

  @doc """
  Returns a structured execution trace for a workflow run.

  Loads the `WorkflowRun` (with its parent `Workflow`) and all `StepRun` rows,
  and assembles them into a single map ordered by step index. Durations are
  computed from stored timestamps (second precision).

  Intended for client-facing diagnostics: pass the returned map to support when
  a workflow fails. Every field needed to identify the root cause is present.
  """
  @spec get_run_trace(binary()) :: run_trace()
  def get_run_trace(run_id) do
    run = Repo.get!(WorkflowRun, run_id) |> Repo.preload(:workflow)
    step_runs = list_step_runs(run_id)

    %{
      run_id: run.id,
      workflow_id: run.workflow_id,
      workflow_name: run.workflow && run.workflow.name,
      status: run.status,
      trigger_type: run.source_event && to_string(run.source_event.assigns[:trigger_type] || ""),
      started_at: run.started_at,
      finished_at: run.finished_at,
      duration_ms: duration_ms(run.started_at, run.finished_at),
      steps: Enum.map(step_runs, &step_run_to_trace/1),
      log_summary: run.log_summary
    }
  end

  defp step_run_to_trace(%StepRun{} = sr) do
    %{
      step_name: sr.step_name,
      step_index: sr.step_index,
      status: sr.status,
      started_at: sr.started_at,
      finished_at: sr.finished_at,
      duration_ms: duration_ms(sr.started_at, sr.finished_at),
      results: sr.results,
      errors: sr.errors,
      logs: sr.logs || []
    }
  end

  defp build_rejection_log_summary(step_runs, rejected_step, reason) do
    step_runs
    |> WorkflowRun.summarize_steps([rejected_step])
    |> Map.put(:rejection_reason, reason)
  end

  defp duration_ms(nil, _), do: nil
  defp duration_ms(_, nil), do: nil

  defp duration_ms(%DateTime{} = start, %DateTime{} = finish),
    do: DateTime.diff(finish, start, :millisecond)

  # --- Triggers ---

  @doc """
  Returns all triggers, each paired with its linked workflows and the last
  `limit` runs per workflow (default 5), ordered by trigger `inserted_at` desc.

  Returns `[{trigger, [%{workflow: w, recent_runs: [run]}]}]`.
  Uses two bulk queries — no N+1.
  """
  @spec list_triggers_with_workflows_and_recent_runs(keyword()) ::
          [{Trigger.t(), [%{workflow: Workflow.t(), recent_runs: [WorkflowRun.t()]}]}]
  def list_triggers_with_workflows_and_recent_runs(opts \\ []) do
    limit = Keyword.get(opts, :limit, 5)

    triggers =
      Repo.all(from t in Trigger, order_by: [desc: t.inserted_at])
      |> Repo.preload(:workflows)

    workflow_ids =
      triggers
      |> Enum.flat_map(& &1.workflows)
      |> Enum.map(& &1.id)
      |> Enum.uniq()

    runs_by_workflow =
      if workflow_ids == [] do
        %{}
      else
        Repo.all(
          from r in WorkflowRun,
            where: r.workflow_id in ^workflow_ids,
            order_by: [desc: r.inserted_at]
        )
        |> Enum.group_by(& &1.workflow_id)
        |> Map.new(fn {wf_id, runs} -> {wf_id, Enum.take(runs, limit)} end)
      end

    Enum.map(triggers, fn trigger ->
      enriched =
        Enum.map(trigger.workflows, fn workflow ->
          %{workflow: workflow, recent_runs: Map.get(runs_by_workflow, workflow.id, [])}
        end)

      {trigger, enriched}
    end)
  end

  @doc "Lists all triggers."
  @spec list_triggers(keyword()) :: [Trigger.t()]
  def list_triggers(_opts \\ []) do
    Repo.all(from t in Trigger, order_by: [asc: t.inserted_at])
  end

  @doc "Returns triggers assigned to a workflow, ordered by position."
  @spec list_triggers_for_workflow(term(), keyword()) :: [Trigger.t()]
  def list_triggers_for_workflow(workflow_id, _opts \\ []) do
    Repo.all(
      from t in Trigger,
        join: tw in "trigger_workflows",
        on: tw.trigger_id == t.id,
        where: type(tw.workflow_id, :binary_id) == ^workflow_id,
        order_by: [asc: tw.position]
    )
  end

  @doc "Returns enabled trigger and active workflow pairs for an event, ordered by link position."
  @spec list_trigger_workflows(String.t()) :: [{Trigger.t(), Workflow.t()}]
  def list_trigger_workflows(event_name) when is_binary(event_name) do
    Repo.all(
      from w in Workflow,
        join: tw in "trigger_workflows",
        on: type(tw.workflow_id, :binary_id) == w.id,
        join: t in Trigger,
        on: t.id == type(tw.trigger_id, :binary_id),
        where: t.event_name == ^event_name and t.enabled == true and w.status == "active",
        order_by: [asc: tw.position],
        select: {t, w}
    )
  end

  @doc """
  Returns all enabled trigger event_name strings.

  Used by `Engine.EventRegistry` on startup to pre-load which event names
  are registered triggers.
  """
  @spec list_trigger_event_names(keyword()) :: [String.t()]
  def list_trigger_event_names(_opts \\ []) do
    Repo.all(
      from t in Trigger,
        where: t.enabled == true,
        select: t.event_name
    )
  end

  @doc "Gets a trigger by id. Returns nil if not found."
  @spec get_trigger(term()) :: Trigger.t() | nil
  def get_trigger(id) do
    Repo.get(Trigger, id)
  end

  @doc "Gets a trigger by id, raising if not found."
  @spec get_trigger!(term()) :: Trigger.t()
  def get_trigger!(id) do
    Repo.get!(Trigger, id)
    |> Repo.preload([:workflows])
  end

  @doc "Creates a standalone trigger with no workflows assigned."
  @spec create_trigger(map(), keyword()) :: {:ok, Trigger.t()} | {:error, Ecto.Changeset.t()}
  def create_trigger(attrs, _opts \\ []) do
    with {:ok, trigger} <- %Trigger{} |> Trigger.changeset(attrs) |> Repo.insert() do
      sync_registry(trigger.event_name)
      sync_cron_schedule(trigger)
      {:ok, trigger}
    end
  end

  @doc "Updates a trigger."
  @spec update_trigger(Trigger.t(), map(), keyword()) ::
          {:ok, Trigger.t()} | {:error, Ecto.Changeset.t()}
  def update_trigger(%Trigger{} = trigger, attrs, _opts \\ []) do
    with {:ok, updated} <- trigger |> Trigger.changeset(attrs) |> Repo.update() do
      sync_registry(updated.event_name)
      if trigger.event_name != updated.event_name, do: sync_registry(trigger.event_name)
      sync_cron_schedule(updated)
      {:ok, updated}
    end
  end

  @doc "Deletes a trigger. Cascades to trigger_workflows via FK."
  @spec delete_trigger(Trigger.t(), keyword()) :: {:ok, Trigger.t()} | {:error, term()}
  def delete_trigger(%Trigger{} = trigger, _opts \\ []) do
    with {:ok, deleted} <- Repo.delete(trigger) do
      sync_registry(deleted.event_name)
      sync_cron_schedule_delete(deleted)
      {:ok, deleted}
    end
  end

  @doc """
  Registers all enabled cron triggers with `Zaq.Oban.DynamicCron`.

  Called once at application startup (after Oban is ready) to restore in-memory
  schedules that were lost on restart. Safe to call multiple times — `DynamicCron`
  is idempotent per trigger id key.
  """
  @spec load_cron_triggers(keyword()) :: :ok
  def load_cron_triggers(_opts \\ []) do
    Repo.all(
      from t in Trigger,
        where: t.trigger_type == "cron" and t.enabled == true
    )
    |> Enum.each(&sync_cron_schedule/1)

    :ok
  end

  defp sync_registry(name) do
    if registry = Process.whereis(EventRegistry) do
      if Repo.exists?(from t in Trigger, where: t.event_name == ^name and t.enabled) do
        EventRegistry.activate(name, registry)
      else
        EventRegistry.deactivate(name, registry)
      end
    end

    :ok
  end

  # Registers or replaces a cron trigger's DynamicCron schedule.
  # For non-cron or disabled triggers, removes any existing schedule.
  defp sync_cron_schedule(%Trigger{trigger_type: "cron", enabled: true} = trigger) do
    DynamicCron.replace_schedule(
      "cron_trigger:#{trigger.id}",
      [{trigger.cron_schedule, CronTriggerWorker, [args: %{"trigger_id" => trigger.id}]}]
    )
  catch
    :exit, _ -> :ok
  end

  defp sync_cron_schedule(%Trigger{id: id}) do
    DynamicCron.remove_schedule("cron_trigger:#{id}")
  catch
    :exit, _ -> :ok
  end

  defp sync_cron_schedule_delete(%Trigger{trigger_type: "cron", id: id}) do
    DynamicCron.remove_schedule("cron_trigger:#{id}")
  catch
    :exit, _ -> :ok
  end

  defp sync_cron_schedule_delete(%Trigger{}), do: :ok

  @doc """
  Assigns a workflow to a trigger. Idempotent — a second call with the same pair
  succeeds without inserting a duplicate row.

  `opts` accepts `position: integer` (default 0) for ordering.
  """
  @spec assign_workflow_to_trigger(Trigger.t(), Workflow.t(), keyword()) ::
          {:ok, map()} | {:error, Ecto.Changeset.t()}
  def assign_workflow_to_trigger(%Trigger{} = trigger, %Workflow{} = workflow, opts \\ []) do
    position = Keyword.get(opts, :position, 0)
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    {:ok, id} = Ecto.UUID.dump(Ecto.UUID.generate())
    {:ok, trigger_id} = Ecto.UUID.dump(trigger.id)
    {:ok, workflow_id} = Ecto.UUID.dump(workflow.id)

    Repo.insert_all(
      "trigger_workflows",
      [
        %{
          id: id,
          trigger_id: trigger_id,
          workflow_id: workflow_id,
          position: position,
          inserted_at: now,
          updated_at: now
        }
      ],
      on_conflict: {:replace, [:position, :updated_at]},
      conflict_target: [:trigger_id, :workflow_id],
      returning: [:trigger_id, :workflow_id, :position]
    )
    |> case do
      {_, [row | _]} -> {:ok, row}
      {_, []} -> {:ok, %{trigger_id: trigger.id, workflow_id: workflow.id, position: position}}
    end
  end

  @doc "Removes a workflow assignment from a trigger."
  @spec remove_workflow_from_trigger(Trigger.t(), Workflow.t(), keyword()) ::
          {:ok, map()} | {:error, :not_found}
  def remove_workflow_from_trigger(%Trigger{} = trigger, %Workflow{} = workflow, _opts \\ []) do
    query =
      from tw in "trigger_workflows",
        where:
          type(tw.trigger_id, :binary_id) == ^trigger.id and
            type(tw.workflow_id, :binary_id) == ^workflow.id

    case Repo.delete_all(query) do
      {1, _} -> {:ok, %{trigger_id: trigger.id, workflow_id: workflow.id}}
      {0, _} -> {:error, :not_found}
    end
  end

  # NOTE (Part 3, Step 7): the legacy `broadcast_batch_progress/3` and
  # `broadcast_iterate_progress/3` helpers were removed. The `map` model writes a
  # real per-fork `StepRun` per item, each broadcast live as `{:step_updated, _}`
  # via `broadcast_step/1`, with the aggregate map row as the final "all done"
  # event. That is strictly more visibility than the old per-chunk progress
  # tuples, which only existed because Batch/Iterate ran as one opaque step.

  defp node_router, do: Application.get_env(:zaq, :node_router, Zaq.NodeRouter)

  # Renders a DAG build error into a human-readable run `log_summary` message.
  # Reachable only via code drift (save-time validation rejects unrunnable
  # workflows); kept for operator-facing clarity on those rare runs.
  defp format_build_error(:invalid_steps),
    do: "Workflow steps configuration is invalid or missing."

  defp format_build_error(:empty_dag),
    do: "Workflow has no nodes configured."

  defp format_build_error({:unknown_node_type, type}),
    do: "Unknown node type \"#{type}\". Expected \"action\" or \"agent\"."

  defp format_build_error({:unknown_module, nil}),
    do: "A node is missing its module configuration."

  defp format_build_error({:unknown_module, mod}),
    do: "Module not found: \"#{mod}\". Check that the module name is spelled correctly."

  defp format_build_error({:unknown_node, name}),
    do: "An edge references node \"#{name}\" which does not exist."

  defp format_build_error({:invalid_edge_condition, _}),
    do: "An edge has an invalid condition configuration."

  defp format_build_error({:invalid_start_edge, to}),
    do:
      ~s(The "start" edge to node "#{to}" must declare a mapping or condition; ) <>
        "a no-op start edge would shadow the node without transforming the trigger payload."

  defp format_build_error({:duplicate_start_edge, to}),
    do: ~s(Multiple "start" edges target node "#{to}"; at most one is allowed per node.)

  defp format_build_error({:contract_violation, mod, missing}),
    do:
      "Module #{inspect(mod)} does not satisfy the Action contract. Missing: #{inspect(missing)}."

  defp format_build_error(reason),
    do: inspect(reason)

  # Fans a workflow UI broadcast out through the Channels role instead of touching
  # `Phoenix.PubSub` from the engine context. Channels owns the real re-broadcast
  # (see `Zaq.Channels.Api` `:broadcast`), so BO LiveView subscribers receive the
  # same topic/message. Dispatched async — broadcasting is fire-and-forget and must
  # never block or fail the run lifecycle.
  @doc """
  Re-broadcasts the current state of a run to its `workflow_run:<run_id>`
  subscribers as `{:run_updated, run}`.

  Loads the run by id and owns the workflow-run topic/message convention so
  callers (e.g. the engine boundary on lifecycle status events) need not reach
  into PubSub or the `WorkflowRun` struct themselves. No-ops when the run is
  missing.
  """
  def broadcast_run_update(run_id) do
    case get_run(run_id) do
      %WorkflowRun{} = run ->
        RunNotifications.broadcast("workflow_run:#{run_id}", {:run_updated, run})

      _ ->
        :ok
    end
  end

  @doc "Broadcasts a successful step write after its enclosing transaction commits."
  def broadcast_step({:ok, step_run} = result) do
    case Repo.reload(step_run) do
      nil ->
        result

      persisted ->
        normalized = %{persisted | logs: stringify_log_keys(persisted.logs)}

        RunNotifications.broadcast(
          "workflow_run:#{persisted.workflow_run_id}",
          {:step_updated, normalized}
        )

        {:ok, persisted}
    end
  end

  def broadcast_step(result), do: result

  defp maybe_broadcast(result, opts, broadcast) do
    if Keyword.get(opts, :notify, true), do: broadcast.(result), else: result
  end

  # Repo.update/1 returns the struct with atom-keyed log maps (as passed to the
  # changeset), whereas Repo.all/1 deserializes JSONB with string keys.  Normalize
  # before broadcasting so real-time subscribers see the same shape as page-load data.
  defp stringify_log_keys(nil), do: []

  defp stringify_log_keys(logs) do
    Enum.map(logs, fn log ->
      Map.new(log, fn {k, v} -> {to_string(k), v} end)
    end)
  end
end
