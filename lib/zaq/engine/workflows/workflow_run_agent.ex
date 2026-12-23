defmodule Zaq.Engine.Workflows.WorkflowRunAgent do
  @moduledoc """
  Drives a prepared persisted Runic graph and settles outcomes for both
  execution modes.

  `Workflows` prepares the DAG and the persisted driver claims the run before
  handing the prepared graph and execution context to this module. The
  ephemeral owner drives its own Runic cycles and calls `finish/4` when the
  graph becomes quiescent.

  ## Execution flow

  1. Reads `run.prepared_dag`. Each instrumented action uses `StepRunner` to
     record its lifecycle and outcome.
  2. Extracts the initial fact from `run.source_event.assigns[:input]` (or string
     key equivalent after a JSONB round-trip), defaulting to `%{}` if absent. The
     event-envelope structural keys (`:event`, and within it `:name`, `:trace_id`,
     `:payload`, `:assigns`) are normalized to atoms at this single point so action
     authors always read `params.event.payload` with atom keys regardless of
     whether the run was reloaded from the DB. Arbitrary payload/assigns values are
     preserved verbatim. Feeds this as the initial fact into
     `Runic.Workflow.react_until_satisfied/3`.
  3. After execution, checks step outcomes: any `"failed"`/`"running"` step → run
     becomes `"failed"`; else if no terminal (leaf) step of the authored DAG
     completed (a branch was pruned or starved) → `"incomplete"`; otherwise
     `"completed"`.

  ## Pause / Resume

  A `:checkpoint` function is passed to `react_until_satisfied/3`. After each
  react cycle it re-reads the `WorkflowRun` row; if the status is `"paused"` it
  throws `:pause_requested`, which is caught and returned as `{:ok, paused_run}`.
  To resume, call `Workflows.resume_run/2` — `StepRunner` skips completed steps
  so execution continues from the first incomplete step.

  ## Crash safety

  If a step raises, `StepRunner` marks its `StepRun` row as `"failed"` before
  re-raising. `finalize/2` treats any `"running"` or `"failed"` rows as failures and
  marks the run accordingly. Unexpected crashes in Runic itself propagate naturally
  to the caller — they are not silently swallowed.

  ## Lifecycle Events

  Dispatches the following `:workflow` events via `NodeRouter`:

  | Action | When |
  |---|---|
  | `"run.started"` | After run is transitioned to `"running"` |
  | `"run.waiting"` | After the waiting transition commits and the persisted driver releases control |
  | `"run.completed"` | After `finalize/2` marks the run `"completed"` |
  | `"run.incomplete"` | After `finalize/2` marks the run `"incomplete"` — quiescence reached with no terminal (leaf) step completed |
  | `"run.failed"` | After `finalize/2` marks the run `"failed"` (a *build* failure emits `run.failed` from the run module, before this module runs) |

  All events carry `%{action: action, run_id: id, workflow_id: wid}` in `request`.
  Persisted transitions commit before their notifications are published.

  ## Usage

      {:ok, run} = Zaq.Engine.Workflows.start_run(run)
  """

  require Logger

  alias Runic.Workflow
  alias Zaq.Engine.Workflows.Execution
  alias Zaq.Engine.Workflows.ExecutionStore
  alias Zaq.Engine.Workflows.Invocation
  alias Zaq.Engine.Workflows.ResultCheckpoint
  alias Zaq.Engine.Workflows.RunNotifications
  alias Zaq.Engine.Workflows.Step.Run, as: StepRun
  alias Zaq.Engine.Workflows.WorkflowRun
  alias Zaq.Types.WorkflowEvent

  @doc "Runs the prepared graph and releases driver control before publishing the outcome."
  def run_prepared(%WorkflowRun{prepared_dag: dag} = run, execution, release) do
    started_ms = System.monotonic_time(:millisecond)

    Logger.info("[workflow] run started",
      workflow_id: run.workflow_id,
      run_id: run.id,
      trigger_type: run.source_event && fetch_trigger_type(run.source_event.assigns)
    )

    RunNotifications.publish("run.started", run)

    notify = fn action, result ->
      release.()

      with {:ok, updated_run} <- result do
        RunNotifications.broadcast_run(result)
        RunNotifications.publish(action, updated_run)
      end
    end

    execute_dag_with_pause(dag, run, execution, started_ms, notify)
  end

  defp execute_dag_with_pause(dag, run, execution, started_ms, notify) do
    input = initial_input(run)

    checkpoint = fn _workflow ->
      pause_checkpoint!(execution.store)
      Invocation.check_deadline!(execution.invocation)
    end

    try do
      Invocation.check_deadline!(execution.invocation)
      # Runic schedules Batch forks in hash order even in this single-process
      # driver. Iterate explicitly sequences items inside its execution step.
      Workflow.react_until_satisfied(dag, input, checkpoint: checkpoint)
      pause_checkpoint!(execution.store)

      finish(execution, run, started_ms, notify)
    catch
      :throw, :pause_requested ->
        Logger.info("[workflow] run paused", run_id: run.id)
        {:ok, ExecutionStore.get_run!(execution.store)}

      :throw, :stale_workflow_attempt ->
        {:error, :stale_workflow_attempt}

      :throw, :execution_deadline_exceeded ->
        {:error, :execution_deadline_exceeded}
    end
  end

  defp pause_checkpoint!(store) do
    case ExecutionStore.get_run!(store) do
      %WorkflowRun{status: "paused"} -> throw(:pause_requested)
      _ -> :ok
    end
  end

  @doc "Builds the initial Runic fact from the run's source event."
  def initial_input(%WorkflowRun{source_event: event}), do: fetch_input(event)

  @doc "Determines and records the outcome once Runic has no more eligible nodes."
  def finish(execution, run, started_ms, notify) do
    Invocation.check_deadline!(execution.invocation)
    result = finalize(execution.store, run, started_ms, notify)

    case Execution.map_over_limit(execution) do
      {node, count, cap} -> {:error, {:map_over_limit, node, count, cap}}
      nil -> result
    end
  end

  @doc "Projects a settled run for the invocation caller without changing its lifecycle outcome."
  def reply({:ok, %WorkflowRun{status: "completed"} = run}, %Invocation{return: :output}, steps) do
    with leaves when is_list(leaves) <- leaf_node_names(run.steps_snapshot, :authored),
         %StepRun{} = step <- last_completed_leaf(leaves, steps.()) do
      ResultCheckpoint.terminal_output(StepRun.replay_results(step), step.result_checkpoint)
    else
      _missing -> {:error, :terminal_output_unavailable}
    end
  end

  def reply({:ok, %WorkflowRun{status: status} = run}, %Invocation{return: :output}, _steps) do
    case status do
      "paused" -> {:suspended, run}
      "waiting" -> {:suspended, run}
      "failed" -> {:error, {:failed, run}}
      "incomplete" -> {:error, {:incomplete, run}}
      "cancelled" -> {:error, {:cancelled, run}}
      "interrupted" -> {:error, {:interrupted, run}}
      _unexpected -> {:error, {:unsettled_workflow_run, status}}
    end
  end

  def reply(outcome, _invocation, _steps), do: outcome

  defp last_completed_leaf(leaves, step_runs) do
    completed =
      step_runs |> Enum.filter(&(&1.status == "completed")) |> Enum.group_by(& &1.step_name)

    leaves
    |> Enum.reverse()
    |> Enum.find_value(fn name ->
      completed
      |> Map.get(name, [])
      |> Enum.max_by(&step_order/1, fn -> nil end)
    end)
  end

  defp step_order(%StepRun{inserted_at: nil, id: id}), do: {nil, id}

  defp step_order(%StepRun{inserted_at: inserted_at, id: id}),
    do: {DateTime.to_unix(inserted_at, :microsecond), id}

  defp finalize(store, %WorkflowRun{} = run, started_ms, notify) do
    step_runs = ExecutionStore.steps(store)
    duration_ms = System.monotonic_time(:millisecond) - started_ms

    cond do
      # A "waiting" StepRun means a HumanInTheLoop step suspended execution.
      # StepRunner already marked the StepRun; we transition the run here.
      Enum.any?(step_runs, &(&1.status == "waiting")) ->
        Logger.info("[workflow] run waiting for human approval",
          workflow_id: run.workflow_id,
          run_id: run.id,
          duration_ms: duration_ms
        )

        result = ExecutionStore.update_run(store, run, %{status: "waiting"})
        notify.("run.waiting", result)
        result

      # A row stuck at "running" after execution means the action raised and
      # never updated itself — treat it as a failure (crash cursor).
      # `failed_fatal` rows (isolated per-fork `map` failures under
      # :skip_and_continue/:retry) are recorded for visibility but never fail the
      # run — they are not in this list, so the aggregate map row carries the
      # run-relevant status.
      Enum.any?(step_runs, &(&1.status in ["failed", "running"])) ->
        failed_steps =
          step_runs
          |> Enum.filter(&(&1.status in ["failed", "running"]))
          |> Enum.map(& &1.step_name)

        log_summary = build_log_summary(step_runs, failed_steps, duration_ms)

        Logger.error("[workflow] run failed",
          workflow_id: run.workflow_id,
          run_id: run.id,
          failed_steps: failed_steps,
          duration_ms: duration_ms
        )

        # Resolve the stuck row(s) themselves, not just the run's aggregate
        # status — otherwise a step is left "running" forever alongside a run
        # that shows "failed".
        ExecutionStore.fail_orphaned_steps(store)

        result =
          ExecutionStore.update_run(store, run, %{
            status: "failed",
            finished_at: DateTime.utc_now(:second),
            log_summary: log_summary
          })

        notify.("run.failed", result)
        result

      # No step errored, yet no terminal (leaf) step of the authored DAG completed.
      # Execution reached quiescence short of the workflow's end — a branch was
      # pruned by a false edge condition (EdgeStep leaves the downstream subgraph
      # rowless) or otherwise starved. This is the silent "stopped with no reason"
      # case: not a failure, but not a success. Mark it "incomplete" so it is
      # visible instead of masquerading as "completed".
      not completed_leaf?(run, step_runs) ->
        unreached = unreached_leaves(run, step_runs)

        log_summary =
          step_runs
          |> build_log_summary([], duration_ms)
          |> Map.put(:unreached_leaves, unreached)
          |> Map.put(
            :incomplete_reason,
            "no terminal (leaf) step completed — a branch was pruned or starved " <>
              "before reaching the workflow's end"
          )

        Logger.warning("[workflow] run incomplete — no terminal step completed",
          workflow_id: run.workflow_id,
          run_id: run.id,
          unreached_leaves: unreached,
          duration_ms: duration_ms
        )

        result =
          ExecutionStore.update_run(store, run, %{
            status: "incomplete",
            finished_at: DateTime.utc_now(:second),
            log_summary: log_summary
          })

        notify.("run.incomplete", result)
        result

      true ->
        log_summary = build_log_summary(step_runs, [], duration_ms)

        Logger.info("[workflow] run completed",
          workflow_id: run.workflow_id,
          run_id: run.id,
          step_count: length(step_runs),
          duration_ms: duration_ms
        )

        result =
          ExecutionStore.update_run(store, run, %{
            status: "completed",
            finished_at: DateTime.utc_now(:second),
            log_summary: log_summary
          })

        notify.("run.completed", result)
        result
    end
  end

  # True when at least one terminal (leaf) node of the authored DAG has a
  # "completed" StepRun row — i.e. execution reached the end of some branch.
  #
  # Leaves are read from `run.steps_snapshot` (the composition-expanded, authored
  # graph frozen at run creation) rather than the Runic `prepared_dag`, whose
  # graph also carries infrastructure nodes (EdgeStep guards, FanOut/FanIn) that
  # do not map 1:1 to StepRun `step_name`s. When the snapshot cannot be reasoned
  # about (e.g. a hand-injected garbage snapshot in tests), we return `true` so a
  # run is never downgraded on incomplete information.
  defp completed_leaf?(%WorkflowRun{} = run, step_runs) do
    case leaf_node_names(run.steps_snapshot) do
      :unknown ->
        true

      [] ->
        true

      leaves ->
        completed =
          for sr <- step_runs, sr.status == "completed", into: MapSet.new(), do: sr.step_name

        Enum.any?(leaves, &MapSet.member?(completed, &1))
    end
  end

  defp unreached_leaves(%WorkflowRun{} = run, step_runs) do
    case leaf_node_names(run.steps_snapshot) do
      names when is_list(names) ->
        completed =
          for sr <- step_runs, sr.status == "completed", into: MapSet.new(), do: sr.step_name

        Enum.reject(names, &MapSet.member?(completed, &1))

      _ ->
        []
    end
  end

  # Leaf = authored node whose name never appears as an edge `from`. Tolerates the
  # JSONB string-key shape (post-reload) and in-memory atom keys. Returns
  # `:unknown` when the snapshot has no usable `nodes`/`edges` lists.
  defp leaf_node_names(snapshot, order \\ :snapshot)

  defp leaf_node_names(%{} = snapshot, order) do
    nodes = snapshot_field(snapshot, "nodes")
    edges = snapshot_field(snapshot, "edges")

    if is_list(nodes) and is_list(edges) do
      froms = MapSet.new(edges, &snapshot_field(&1, "from"))

      nodes
      |> order_nodes(order)
      |> Enum.map(&snapshot_field(&1, "name"))
      |> Enum.reject(&(is_nil(&1) or MapSet.member?(froms, &1)))
    else
      :unknown
    end
  end

  defp leaf_node_names(_, _order), do: :unknown

  defp order_nodes(nodes, :snapshot), do: nodes
  defp order_nodes(nodes, :authored), do: Enum.sort_by(nodes, &(snapshot_field(&1, "index") || 0))

  defp snapshot_field(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, String.to_existing_atom(key))
    end
  end

  defp snapshot_field(_map, _key), do: nil

  defp build_log_summary(step_runs, failed_steps, duration_ms) do
    step_runs |> WorkflowRun.summarize_steps(failed_steps) |> Map.put(:duration_ms, duration_ms)
  end

  # Safely fetch the input from assigns, handling both atom and string keys
  # (JSONB round-trip converts atom keys to strings). The resolved input is
  # normalized to atom keys at this single point so action authors always see
  # `params.event.payload` as atoms, independent of whether the run was
  # reloaded from the DB (synchronous path keeps atoms; reloaded path is
  # deeply string-keyed by JSONB).
  defp fetch_input(source_event) when is_nil(source_event), do: %{}

  defp fetch_input(source_event) do
    assigns = source_event.assigns || %{}

    (Zaq.MapUtils.fetch_either(assigns, :input, "input") || %{})
    |> normalize_input()
    |> seed_start_namespace()
  end

  # Seeds the trigger payload into the persistent `start` namespace inside the
  # run's `__cascade__`. `start` behaves like a virtual origin node whose output
  # is the trigger payload: it rides the cascade through every step (StepRunner
  # accumulates `__cascade__`), so any edge `mapping` can reference `start.<field>`
  # at any stage — exactly as it references a real upstream node's output. The
  # raw payload also stays at the fact root so existing flat-field workflows are
  # unaffected.
  defp seed_start_namespace(input) when is_map(input) do
    cascade = Map.get(input, :__cascade__, Map.get(input, "__cascade__", %{}))
    start_payload = Map.drop(input, [:__cascade__, "__cascade__"])
    Map.put(input, :__cascade__, Map.put(cascade, :start, start_payload))
  end

  defp seed_start_namespace(input), do: input

  # Normalizes only the known event-envelope structural keys to atoms. Arbitrary
  # payload/assigns values are preserved verbatim. No dynamic atom creation
  # (atom-exhaustion safe) — only the fixed keys this module controls.
  defp normalize_input(%_{} = input),
    do: input |> WorkflowEvent.dump_payload() |> normalize_input()

  defp normalize_input(input) when is_map(input) do
    case Zaq.MapUtils.fetch_either(input, :event, "event") do
      event_map when is_map(event_map) ->
        input
        |> Map.drop([:event, "event"])
        |> Map.put(:event, normalize_event(event_map))

      _ ->
        input
    end
  end

  defp normalize_input(input), do: input

  defp normalize_event(event_map) do
    %{
      name: Zaq.MapUtils.fetch_either(event_map, :name, "name"),
      trace_id: Zaq.MapUtils.fetch_either(event_map, :trace_id, "trace_id"),
      payload: Zaq.MapUtils.fetch_either(event_map, :payload, "payload"),
      assigns: Zaq.MapUtils.fetch_either(event_map, :assigns, "assigns") || %{}
    }
  end

  # Safely fetch trigger_type from assigns, handling both atom and string keys.
  defp fetch_trigger_type(assigns) do
    Zaq.MapUtils.fetch_either(assigns, :trigger_type, "trigger_type")
  end
end
