defmodule Zaq.Engine.Workflows.StepRunner do
  @moduledoc """
  Runs workflow actions through Jido and records step outcomes in the execution
  store. Persisted runs keep a database row per step execution; ephemeral runs
  keep step state in memory.

  The store records a running step before the action is called so execution can
  distinguish unfinished work from a saved outcome. If the action raises, the
  runner records the failure before re-raising. A single-attempt Action cannot
  claim a step that already ran or was interrupted.

  ## Log trail

  When audit retains step logs, a completed or failed action starts its log with
  a timing entry:

  - `%{event: "step_completed", at: DateTime, duration_ms: non_neg_integer}` on success.
  - `%{event: "step_failed", at: DateTime, duration_ms: non_neg_integer, reason: string}` on failure.

  When the wrapped action returns a `{:ok, result, logs: action_logs}` 3-tuple,
  the step-level timing entry is prepended and the action logs follow.

  Wrapper keys (`wrapped_module`, `run_id`, `step_name`, `step_index`) are stripped
  from params before the wrapped module is called, so the wrapped module only sees
  its own domain params.

  The Action contract may attach diagnostic results to an execution failure.
  Those opaque results are stored on the failed step, never injected into cascade
  or included in the step failure log. The original error is returned unchanged.

  ## Context injection

    Each step's context is enriched with `run_id`, `step_name`, `step_index`, the run's
    canonical `source_event.actor`, optional `source_event.request` as
    `source_request`, and `skip_permissions` — `true` only when `source_event.assigns` carries an
  explicit `skip_permissions: true` flag (set at run creation for machine/cron
  and BO manual runs), `false` otherwise. A missing actor never implies the
  bypass.

  After the step is recorded, context also receives `tool_call_id` rooted at
  `workflow_step:<step_run_uuid>`, its `tool_invocation_path`, and an inherited
  `on_tool_event` callback. The callback records nested Action evidence
  synchronously according to the run's audit destination. It is runtime-only,
  never part of snapshots or results.

  ## Resume idempotency

  On resume after a pause, the runner looks up the step's saved outcome. A
  completed step returns its stored results without calling the action again.
  """

  require Logger

  use Jido.Action, name: "workflow_step_runner", schema: []

  alias Jido.Action.Catalog.Entry
  alias Jido.Action.Error.ExecutionFailureError
  alias Jido.Action.Error.InvalidInputError
  alias Jido.Action.Error.TimeoutError
  alias Jido.AI.ToolAdapter
  alias Jido.Instruction
  alias Zaq.Agent.Tools.ActionContract
  alias Zaq.Contracts.Record
  alias Zaq.Engine.Workflows.Action
  alias Zaq.Engine.Workflows.AuditDestination
  alias Zaq.Engine.Workflows.Conditions.ConditionNotMet
  alias Zaq.Engine.Workflows.Conditions.WaitingForApproval
  alias Zaq.Engine.Workflows.Execution
  alias Zaq.Engine.Workflows.ExecutionStore
  alias Zaq.Engine.Workflows.Invocation
  alias Zaq.Engine.Workflows.Step.Run, as: StepRun
  alias Zaq.Engine.Workflows.Steps.HumanInTheLoop
  alias Zaq.Types.WorkflowEvent

  @timeout_keys [:timeout_ms, "timeout_ms"]
  @wrapper_keys [:wrapped_module, :run_id, :step_name, :step_index] ++ @timeout_keys

  # Keys carried only to support `map` fan-out fork identity (see `Steps.MapExtract`).
  # `__map_index__` is stripped from the wrapped action's params but is used to name
  # the per-fork StepRun (`"<step>[i]"`) and is propagated into the result so a
  # multi-step body keeps the index across steps.
  @map_index_keys [:__map_index__, "__map_index__"]
  @map_strategy_keys [:__map_strategy__, "__map_strategy__"]
  # Keys stripped from the wrapped action's params (map plumbing, not domain data).
  @map_keys @map_index_keys ++ @map_strategy_keys ++ [:__map_item__, "__map_item__"]
  @max_map_attempts 3

  @impl true
  def run(params, context) do
    %{wrapped_module: mod, run_id: run_id, step_index: step_index} = params

    action =
      case context do
        %{action_entry: %Entry{module: ^mod} = entry} -> entry
        _ -> mod
      end

    map_index = first_present(params, @map_index_keys)
    strategy = first_present(params, @map_strategy_keys)

    step_name =
      fork_step_name(Map.get(params, :step_name) || Map.get(params, "step_name"), map_index)

    # An earlier body step in this fork already failed (isolated). Short-circuit the
    # rest of the fork: pass the `__map_error__` sentinel through untouched so no
    # further StepRun rows are written and exactly one fact still reaches the FanIn.
    # This is what makes multi-step map bodies isolate correctly.
    if map_error_input?(params) do
      {:ok, %{"__map_index__" => map_index, "__map_error__" => true}}
    else
      run_step(params, context, run_id, step_index, action, map_index, strategy, step_name)
    end
  end

  defp map_error_input?(params),
    do: Map.get(params, "__map_error__") == true or Map.get(params, :__map_error__) == true

  defp run_step(params, context, run_id, step_index, action, map_index, strategy, step_name) do
    execution = Execution.from_context(context)
    check_pause!(execution.store)
    Invocation.check_deadline!(execution.invocation)

    case ExecutionStore.terminal_step(execution.store, step_name) do
      %StepRun{status: "completed"} = step ->
        Logger.debug("[workflow] step skipped — already completed on resume",
          run_id: run_id,
          step_name: step_name
        )

        {:ok, StepRun.replay_results(step)}

      %StepRun{status: "failed_fatal"} ->
        Logger.debug("[workflow] step skipped — already failed in isolation",
          run_id: run_id,
          step_name: step_name
        )

        {:ok, %{"__map_index__" => map_index, "__map_error__" => true}}

      %StepRun{status: "failed", errors: errors} ->
        Logger.debug("[workflow] step skipped — already failed",
          run_id: run_id,
          step_name: step_name
        )

        {:error, errors}

      %StepRun{status: "skipped"} ->
        Logger.debug("[workflow] step skipped — condition already evaluated",
          run_id: run_id,
          step_name: step_name
        )

        {:error, :condition_not_met}

      %StepRun{status: "waiting"} ->
        Logger.debug("[workflow] step skipped — already waiting for approval",
          run_id: run_id,
          step_name: step_name
        )

        {:error, :waiting_for_human}

      nil ->
        execute_step(action, step_name, step_index, params, context, map_index, strategy)
    end
  end

  defp check_pause!(store) do
    case ExecutionStore.get_run!(store).status do
      "paused" -> throw(:pause_requested)
      _ -> :ok
    end
  end

  defp first_present(params, keys), do: Enum.find_value(keys, &Map.get(params, &1))

  defp fork_step_name(name, nil), do: name
  defp fork_step_name(name, index), do: "#{name}[#{index}]"

  # A failed map fork is "isolated" (does not fail the whole run) under
  # :skip_and_continue / :retry. Such a fork is written with the `failed_fatal`
  # status — recorded for visibility, recovered by `MapCollect`, but ignored by
  # `finalize/2` (which only fails the run on `failed`/`running`). A non-isolated
  # fork (`:fail_workflow`) or any non-fork step keeps the plain `failed` status.
  defp isolated_fork?(nil, _strategy), do: false

  defp isolated_fork?(_index, strategy)
       when strategy in [:skip_and_continue, "skip_and_continue", :retry, "retry"],
       do: true

  defp isolated_fork?(_index, _strategy), do: false

  # The status written when a fork/step fails: `failed_fatal` for an isolated fork
  # (kept out of the run-fail check), plain `failed` otherwise.
  defp failure_status(map_index, strategy) do
    if isolated_fork?(map_index, strategy), do: "failed_fatal", else: "failed"
  end

  # Isolate-and-collect: an isolated map fork that fails must still emit a fact so the
  # FanIn reaches its fan-out cardinality and fires (otherwise the aggregate `MapCollect`
  # never runs and the failure is invisible). The error sentinel carries the fork index
  # and an `__map_error__` marker; the FanIn reducer drops it from `results`, and the
  # `failed_fatal` `StepRun` row (already written above) is where `MapCollect` recovers
  # the error. Non-isolated forks (`:fail_workflow`, or non-fork steps) propagate the error.
  defp fork_failure_return(err, map_index, strategy) do
    if isolated_fork?(map_index, strategy) do
      {:ok, %{"__map_index__" => map_index, "__map_error__" => true}}
    else
      err
    end
  end

  # Propagate the fan-out index into the result so the next body step (and the
  # reducer) can keep identifying the fork.
  defp put_map_index(result, nil), do: result

  defp put_map_index(result, index) when is_map(result),
    do: Map.put(result, "__map_index__", index)

  defp put_map_index(result, _index), do: result

  defp call_action(%Instruction{action: mod} = instruction, nil) do
    case Jido.Exec.run(instruction) do
      {:error,
       %ExecutionFailureError{
         details: %{action: ^mod, original_exception: exception, stacktrace: stacktrace}
       }}
      when is_exception(exception) and is_list(stacktrace) ->
        reraise exception, stacktrace

      {:error, %TimeoutError{}} ->
        {:error, :timeout}

      {:error, reason, _metadata} ->
        {:error, reason}

      other ->
        other
    end
  end

  # Keep the deadline on the workflow task so nested Actions are interrupted
  # with the step and do not inherit a separate Jido deadline.
  defp call_action(instruction, timeout_ms) do
    task = Task.async(fn -> call_action(instruction, nil) end)

    case yield_action(task, timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      nil -> {:error, :timeout}
    end
  end

  @max_receive_ms 4_294_967_295

  defp yield_action(task, timeout_ms)
       when is_integer(timeout_ms) and timeout_ms > @max_receive_ms do
    started_ms = System.monotonic_time(:millisecond)

    Task.yield(task, @max_receive_ms) ||
      yield_action(task, max(started_ms + timeout_ms - System.monotonic_time(:millisecond), 0))
  end

  defp yield_action(task, timeout_ms), do: Task.yield(task, timeout_ms)

  defp call_budgeted_action(instruction, step_timeout, invocation) do
    Invocation.check_deadline!(invocation)

    result =
      case Keyword.fetch!(instruction.opts, :timeout) do
        0 ->
          call_action(instruction, Invocation.step_timeout(invocation, step_timeout))

        exec_timeout ->
          timeout = Invocation.step_timeout(invocation, exec_timeout)
          opts = Keyword.put(instruction.opts, :timeout, timeout)
          call_action(%{instruction | opts: opts}, nil)
      end

    Invocation.check_deadline!(invocation)
    result
  end

  # Map retries are workflow policy. Jido's own retries are disabled.
  defp retry_call(instruction, step_timeout, invocation, attempts_left) do
    case call_budgeted_action(instruction, step_timeout, invocation) do
      {:error, %InvalidInputError{}} = failure ->
        failure

      {:error, _} when attempts_left > 1 ->
        retry_call(instruction, step_timeout, invocation, attempts_left - 1)

      other ->
        other
    end
  end

  defp inject_cascade(result, prev_cascade, step_name) when is_map(result) do
    Map.put(result, :__cascade__, Map.put(prev_cascade, step_name, result))
  end

  defp inject_cascade(result, _prev_cascade, _step_name), do: result

  defp reason_text(reason) when is_binary(reason), do: reason
  defp reason_text(reason) when is_exception(reason), do: Exception.message(reason)
  defp reason_text(reason), do: inspect(reason)

  defp workflow_result({:error, %ExecutionFailureError{details: %{reason: reason, retry: retry}}})
       when is_atom(reason) and not is_nil(reason) and is_boolean(retry),
       do: {:error, reason}

  defp workflow_result(result), do: result

  defp failure_options(%ExecutionFailureError{details: %{workflow_results: results}}, status)
       when is_map(results),
       do: [status: status, results: results]

  defp failure_options(_reason, status), do: [status: status]

  defp execute_step(action, step_name, step_index, params, context, map_index, strategy) do
    action_params = Map.drop(params, @wrapper_keys ++ @map_keys ++ [:__cascade__, "__cascade__"])
    input = if ActionContract.confidential?(action), do: %{}, else: json_safe(action_params)

    attrs = %{
      step_name: step_name,
      step_index: step_index,
      status: "running",
      input: input,
      single_attempt: ToolAdapter.single_attempt?(action)
    }

    with {:ok, step_run} <- ExecutionStore.start_step(context.workflow_execution.store, attrs) do
      execute_claimed_step(action, step_run, params, action_params, context, map_index, strategy)
    end
  end

  defp execute_claimed_step(action, step_run, params, action_params, context, map_index, strategy) do
    %StepRun{workflow_run_id: run_id, step_name: step_name, step_index: step_index} = step_run
    mod = ToolAdapter.action_module(action)
    execution = context.workflow_execution
    store = execution.store
    t0 = Action.log_start()

    Logger.debug("[workflow] step started",
      run_id: run_id,
      step_name: step_name,
      step_index: step_index,
      module: inspect(mod)
    )

    timeout_ms = first_present(params, @timeout_keys)
    prev_cascade = Map.get(params, :__cascade__, Map.get(params, "__cascade__", %{}))

    enriched_context =
      context
      |> enrich_context(store, step_name, step_index, prev_cascade)
      |> put_step_trace_context(execution, step_run)

    try do
      result = execute_instruction(action, action_params, enriched_context, timeout_ms, strategy)

      Invocation.check_deadline!(execution.invocation)

      case workflow_result(result) do
        {:ok, result, logs: action_logs} ->
          cascaded = result |> inject_cascade(prev_cascade, step_name) |> put_map_index(map_index)
          step_log = Action.log_entry(:step_completed, t0)
          finish_step(execution, step_run, {:completed, cascaded, [step_log | action_logs]})

          Logger.info("[workflow] step completed",
            run_id: run_id,
            step_name: step_name,
            step_index: step_index,
            duration_ms: System.monotonic_time(:millisecond) - t0
          )

          {:ok, cascaded}

        {:ok, result} ->
          cascaded = result |> inject_cascade(prev_cascade, step_name) |> put_map_index(map_index)
          step_log = Action.log_entry(:step_completed, t0)
          finish_step(execution, step_run, {:completed, cascaded, [step_log]})

          Logger.info("[workflow] step completed",
            run_id: run_id,
            step_name: step_name,
            step_index: step_index,
            duration_ms: System.monotonic_time(:millisecond) - t0
          )

          {:ok, cascaded}

        {:error, :timeout} ->
          step_log = Action.log_entry(:step_failed, t0, %{reason: "timeout"})

          opts = [status: failure_status(map_index, strategy)]
          finish_step(execution, step_run, {:failed, %{reason: "timeout"}, [step_log], opts})

          Logger.error("[workflow] step timed out timeout_ms=#{timeout_ms}",
            run_id: run_id,
            step_name: step_name,
            step_index: step_index,
            duration_ms: System.monotonic_time(:millisecond) - t0
          )

          fork_failure_return({:error, :timeout}, map_index, strategy)

        {:error, %WaitingForApproval{run_id: ^run_id, step_name: ^step_name}}
        when mod == HumanInTheLoop ->
          finish_step(execution, step_run, :waiting)

          Logger.info(
            "[workflow] step waiting for human approval",
            run_id: run_id,
            step_name: step_name
          )

          {:error, :waiting_for_human}

        {:error, reason} = err ->
          # A string reason (e.g. the Condition node's "Condition not met: …" sentence)
          # is already human-readable — store it verbatim so the run view shows it
          # cleanly. Only non-string reasons (atoms, tuples) are inspected.
          reason_text = reason_text(reason)
          step_log = Action.log_entry(:step_failed, t0, %{reason: reason_text})

          opts = failure_options(reason, failure_status(map_index, strategy))
          finish_step(execution, step_run, {:failed, %{reason: reason_text}, [step_log], opts})

          Logger.error("[workflow] step failed",
            run_id: run_id,
            step_name: step_name,
            step_index: step_index,
            error: reason_text,
            duration_ms: System.monotonic_time(:millisecond) - t0
          )

          fork_failure_return(err, map_index, strategy)
      end
    rescue
      e in ConditionNotMet ->
        metadata = %{
          field: e.field,
          op: e.op,
          actual: e.actual,
          expected: e.expected
        }

        finish_step(execution, step_run, {:skipped, metadata})

        Logger.info(
          "[workflow] condition not met — skipping branch field=#{e.field} op=#{e.op} actual=#{inspect(e.actual)}",
          run_id: run_id,
          step_name: step_name,
          step_index: step_index
        )

        reraise e, __STACKTRACE__

      e ->
        step_log = Action.log_entry(:step_failed, t0, %{reason: Exception.message(e)})

        finish_step(
          execution,
          step_run,
          {:failed, %{reason: Exception.message(e)}, [step_log], []}
        )

        Logger.error("[workflow] step crashed",
          run_id: run_id,
          step_name: step_name,
          step_index: step_index,
          error: Exception.message(e),
          duration_ms: System.monotonic_time(:millisecond) - t0
        )

        reraise e, __STACKTRACE__
    end
  end

  defp execute_instruction(action, params, context, timeout, strategy) do
    {exec_timeout, task_timeout} =
      if ToolAdapter.execution_timeout(action), do: {timeout || 0, nil}, else: {0, timeout}

    opts = [timeout: exec_timeout, max_retries: 0, log_level: :emergency, telemetry: :silent]

    with {:ok, instruction} <- ActionContract.prepare(action, params, context, opts) do
      attempts =
        if strategy in [:retry, "retry"] and instruction.action != HumanInTheLoop and
             not ToolAdapter.single_attempt?(action),
           do: @max_map_attempts,
           else: 1

      retry_call(instruction, task_timeout, context.workflow_execution.invocation, attempts)
    end
  end

  defp finish_step(execution, step_run, outcome) do
    outcome = project_logs(execution.audit, outcome)
    ExecutionStore.finish_step(execution.store, step_run, outcome)
    ExecutionStore.update_summary(execution.store)
  end

  defp project_logs(audit, {:completed, results, logs}),
    do: {:completed, results, AuditDestination.step_logs(audit, logs)}

  defp project_logs(audit, {:failed, errors, logs, opts}),
    do: {:failed, errors, AuditDestination.step_logs(audit, logs), opts}

  defp project_logs(_audit, outcome), do: outcome

  defp put_step_trace_context(context, execution, %StepRun{id: step_id, workflow_run_id: run_id}) do
    root = "workflow_step:#{step_id}"

    Map.merge(context, %{
      tool_call_id: root,
      tool_invocation_path: [root],
      request_id: run_id,
      run_id: run_id,
      workflow_step_id: step_id,
      on_tool_event: fn event ->
        AuditDestination.record_step_event(execution.audit, execution.store, step_id, event)
      end
    })
  end

  defp enrich_context(context, store, step_name, step_index, prev_cascade) do
    run = ExecutionStore.get_run!(store)
    source_event = run.source_event

    context
    |> Map.merge(%{
      run_id: run.id,
      workflow_id: run.workflow_id,
      step_name: step_name,
      step_index: step_index,
      actor: source_event && source_event.actor,
      source_request: source_event && source_event.request,
      skip_permissions: skip_permissions?(source_event),
      # `__cascade__` is stripped from `action_params` (it is engine plumbing, not
      # a domain param) but exposed here so evaluation nodes like `Condition` can
      # resolve node-qualified (`step.field`) and `start.*` references via
      # `FactLookup`, exactly as `EdgeStep` does on edges.
      __cascade__: prev_cascade
    })
    |> Map.put(:node_router, Zaq.RuntimeDeps.workflow_step_node_router())
    |> maybe_put_context_window(run.settings_snapshot)
  end

  defp maybe_put_context_window(context, %{
         "context_window" => %{"max_context_tokens" => capacity}
       })
       when is_integer(capacity) and capacity > 0 do
    window = Map.get(context, :context_window)
    window = if is_map(window), do: window, else: %{}
    window = Map.put(window, :max_context_tokens, capacity)

    Map.put(context, :context_window, window)
  end

  defp maybe_put_context_window(context, _settings), do: context

  # Recursively converts action_params to a JSON-safe structure for Postgres JSONB.
  # Tuples (e.g. {Module, params} pipeline steps) become lists; atoms become strings.
  #
  # Temporal structs serialize to their ISO8601 string form (never the generic
  # `Map.from_struct` field-map) so date/datetime `Condition`s downstream can coerce
  # them via `DateOperand`. Mirrors `Zaq.Agent.StreamEvents.json_safe/1`.
  defp json_safe(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp json_safe(%NaiveDateTime{} = ndt), do: NaiveDateTime.to_iso8601(ndt)
  defp json_safe(%Date{} = d), do: Date.to_iso8601(d)
  defp json_safe(%Time{} = t), do: Time.to_iso8601(t)

  defp json_safe(%Record{} = record), do: WorkflowEvent.dump_payload(record)

  defp json_safe(%_{} = struct) do
    struct |> Map.from_struct() |> json_safe()
  end

  defp json_safe(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {json_safe_key(k), json_safe(v)} end)
  end

  defp json_safe(list) when is_list(list), do: Enum.map(list, &json_safe/1)
  defp json_safe(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> json_safe()
  defp json_safe(atom) when is_atom(atom), do: Atom.to_string(atom)
  defp json_safe(other), do: other

  defp json_safe_key(k) when is_atom(k), do: Atom.to_string(k)
  defp json_safe_key(k), do: k

  # The bypass must be an explicit flag persisted on the run's source_event
  # (string keys after the JSONB round-trip, atom keys in-process); anything
  # else — including a missing actor — means no bypass.
  defp skip_permissions?(%{assigns: assigns}) when is_map(assigns) do
    Map.get(assigns, :skip_permissions) == true or
      Map.get(assigns, "skip_permissions") == true
  end

  defp skip_permissions?(_), do: false
end
