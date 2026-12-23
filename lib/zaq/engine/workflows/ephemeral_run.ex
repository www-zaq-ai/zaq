defmodule Zaq.Engine.Workflows.EphemeralRun do
  @moduledoc """
  Owns a workflow's volatile state through execution, pause and review.

  At most one Runic cycle runs at a time. A worker sends transitions to this
  process synchronously; it never owns a copy of the mutable step history.
  """

  use GenServer, restart: :temporary

  require Logger

  alias Runic.Workflow, as: Dag
  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.AuditDestination
  alias Zaq.Engine.Workflows.DagBuilder
  alias Zaq.Engine.Workflows.EphemeralState
  alias Zaq.Engine.Workflows.Execution
  alias Zaq.Engine.Workflows.Invocation
  alias Zaq.Engine.Workflows.RunRegistry
  alias Zaq.Engine.Workflows.Step.Run, as: StepRun
  alias Zaq.Engine.Workflows.StepApproval
  alias Zaq.Engine.Workflows.WorkflowRun
  alias Zaq.Engine.Workflows.WorkflowRunAgent

  @terminal ~w(completed failed failed_fatal skipped waiting)

  defstruct [
    :run,
    :attempt,
    :task,
    :waiter,
    :started_ms,
    :execution,
    :config,
    :audit,
    :caller_ref,
    :deadline_timer,
    invocation: %Invocation{},
    created_by_invocation?: false,
    audit_sequence: 0,
    steps: %{},
    approvals: %{}
  ]

  def start_link(run) do
    GenServer.start_link(__MODULE__, run, name: name(run.execution_reference))
  end

  def call({owner_node, id, incarnation} = reference, message)
      when owner_node == node() and is_binary(id) and is_binary(incarnation) do
    case GenServer.whereis(name(reference)) do
      nil -> {:error, :execution_expired}
      pid -> call_owner(pid, message)
    end
  end

  def call(_reference, _message), do: {:error, :execution_unavailable}

  defp name(reference), do: {:via, Registry, {RunRegistry, {:ephemeral, reference}}}

  defp call_owner(pid, message) do
    GenServer.call(pid, message, :infinity)
  catch
    :exit, {:noproc, _call} -> {:error, :execution_expired}
    :exit, {:normal, _call} -> {:error, :execution_expired}
    :exit, {:shutdown, _call} -> {:error, :execution_expired}
    :exit, {:killed, _call} -> {:error, :execution_expired}
  end

  @impl true
  def init(run) do
    Process.flag(:trap_exit, true)
    audit = Execution.ephemeral(run, %EphemeralState{}).audit
    state = %__MODULE__{run: run, config: run.prepared_dag_config, audit: audit}

    case record(state, [run]) do
      {:ok, state} -> {:ok, state}
      {{:error, reason}, _state} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call({:drive, operation, opts, launch}, from, state)
      when launch in [:sync, :async, {:created, :sync}] do
    case check_start(state, operation) do
      :ok -> start_work(state, opts, launch, from)
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  def handle_call(:pause, _from, state) do
    case Execution.check_transition(:pause, state.run.status) do
      :ok ->
        finish_suspension(state, "paused")

      {:error, _reason} = error ->
        {:reply, error, state}
    end
  end

  def handle_call(:cancel, _from, state) do
    case Execution.check_transition(:cancel, state.run.status) do
      :ok ->
        finish_suspension(state, "cancelled")

      {:error, _reason} = error ->
        {:reply, error, state}
    end
  end

  def handle_call(:snapshot, _from, state), do: {:reply, {:ok, state.run}, state}

  def handle_call(:pending_approval, _from, state) do
    approvals = Map.new(state.approvals, fn {_id, approval} -> {approval.step_name, approval} end)

    approval =
      Enum.find_value(steps(state), fn
        %{status: "waiting", step_name: name} -> Map.get(approvals, name)
        _other -> nil
      end)

    {:reply, approval, state}
  end

  def handle_call({:decide, approval_id, decision, actor}, _from, state) do
    case decide(state, approval_id, decision, actor) do
      {:ok, step, state} ->
        case record(state, [step, state.run]) do
          {:ok, %{run: %{status: "failed"}} = state} ->
            {:stop, :normal, {:ok, state.run}, state}

          {:ok, state} ->
            {:reply, {:ok, state.run}, state}

          {error, state} ->
            stop_for_audit_error(state, error)
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:execution, attempt, operation}, _from, %{attempt: attempt} = state)
      when not is_nil(attempt) do
    if Invocation.remaining_ms(state.invocation) == 0 do
      {:reply, {:error, :execution_deadline_exceeded}, state}
    else
      respond_to_transition(transition(operation, state))
    end
  end

  def handle_call({:execution, _attempt, _operation}, _from, state) do
    {:reply, {:error, :stale_workflow_attempt}, state}
  end

  @impl true
  def handle_info({ref, {:prepared, outcome}}, %{task: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    state = %{state | task: nil}

    if Invocation.remaining_ms(state.invocation) == 0 do
      expire_invocation(state)
    else
      continue_prepared(outcome, state)
    end
  end

  def handle_info({:invocation_deadline, attempt}, %{attempt: attempt} = state)
      when not is_nil(attempt) do
    if Invocation.remaining_ms(state.invocation) == 0 do
      expire_invocation(state)
    else
      {:noreply, arm_deadline(state)}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{caller_ref: ref} = state) do
    if state.run.status == "waiting" || unclaimed_existing?(state) do
      {:noreply, state |> stop_attempt() |> reply_waiter({:error, :caller_terminated})}
    else
      {:stop, :normal, stop_attempt(state)}
    end
  end

  def handle_info({ref, :execution_deadline_exceeded}, %{task: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    expire_invocation(%{state | task: nil})
  end

  def handle_info({ref, {:continue, dag}}, %{task: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, schedule(state, fn -> Dag.react(dag, []) end)}
  end

  def handle_info({ref, {:done, outcome}}, %{task: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    finish_outcome(%{state | task: nil, attempt: nil, execution: nil}, outcome)
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{task: %{ref: ref}} = state) do
    state = reply_waiter(state, {:error, {:workflow_worker_exited, reason}})
    {:stop, :normal, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{task: %Task{pid: pid}}), do: Process.exit(pid, :kill)
  def terminate(_reason, _state), do: :ok

  defp start_work(state, opts, launch, from) do
    invocation = Keyword.get(opts, :invocation, %Invocation{})
    prepared = prepare_attempt(state, opts, invocation)

    if Invocation.opt_in?(invocation) do
      start_invocation(prepared, launch, from)
    else
      start_default(prepared, launch, from)
    end
  end

  defp start_default(prepared, launch, from) do
    case finish_preparation(build_dag(prepared), prepared) do
      {:ok, state} when launch == :async -> {:reply, :ok, state}
      {:ok, state} -> {:noreply, %{state | waiter: from}}
      {:build_error, _reason, state} when launch == :async -> {:stop, :normal, :ok, state}
      {:build_error, reason, state} -> {:stop, :normal, {:error, reason}, state}
      {{:error, :audit_delivery_failed} = error, state} -> stop_for_audit_error(state, error)
    end
  end

  defp start_invocation(state, launch, from) do
    state = %{state | created_by_invocation?: launch == {:created, :sync}}
    state = state |> monitor_caller(from, launch) |> arm_deadline() |> start_preparation()
    if launch == :async, do: {:reply, :ok, state}, else: {:noreply, state}
  end

  defp check_start(state, operation) do
    with :ok <- Execution.check_transition(operation, state.run.status) do
      if state.task, do: {:error, :workflow_already_starting}, else: :ok
    end
  end

  defp prepare_attempt(state, opts, invocation) do
    attempt = make_ref()
    store = %EphemeralState{owner: self(), attempt: attempt}
    execution = %{Execution.ephemeral(state.run, store) | invocation: invocation}
    config = Keyword.get(opts, :config, state.config)
    %{state | attempt: attempt, execution: execution, invocation: invocation, config: config}
  end

  defp monitor_caller(state, _from, :async), do: state

  defp monitor_caller(state, {caller, _tag} = from, _sync),
    do: %{state | waiter: from, caller_ref: Process.monitor(caller)}

  defp arm_deadline(%{invocation: %Invocation{deadline_ms: nil}} = state), do: state

  defp arm_deadline(state) do
    message = {:invocation_deadline, state.attempt}
    timer = Process.send_after(self(), message, Invocation.receive_timeout(state.invocation))
    %{state | deadline_timer: timer}
  end

  defp start_preparation(state) do
    task = Task.Supervisor.async(Zaq.TaskSupervisor, fn -> {:prepared, build_dag(state)} end)
    %{state | task: task}
  end

  defp build_dag(state) do
    DagBuilder.build(state.run.steps_snapshot,
      run_id: state.run.id,
      config: state.config,
      workflow_execution: state.execution
    )
  end

  defp continue_prepared(outcome, state) do
    case finish_preparation(outcome, state) do
      {:ok, state} -> {:noreply, state}
      {:build_error, reason, state} -> {:stop, :normal, reply_waiter(state, {:error, reason})}
      {error, state} -> {:stop, :normal, reply_waiter(state, error)}
    end
  end

  defp finish_preparation({:ok, dag}, state) do
    input = WorkflowRunAgent.initial_input(state.run)

    run = %{
      state.run
      | status: "running",
        started_at: state.run.started_at || DateTime.utc_now(:second)
    }

    state = %{state | run: run, started_ms: System.monotonic_time(:millisecond)}

    with {:ok, state} <- record(state, [run]) do
      {:ok, schedule(state, fn -> Dag.react(dag, input, []) end)}
    end
  end

  defp finish_preparation({:error, reason}, state) do
    failed = %{state.run | status: "failed", finished_at: DateTime.utc_now(:second)}

    with {:ok, state} <- record(%{state | run: failed}, [failed]) do
      {:build_error, reason, state}
    end
  end

  defp schedule(state, react) do
    %{execution: execution, run: run, started_ms: started_ms} = state

    task =
      Task.Supervisor.async(Zaq.TaskSupervisor, fn ->
        run_cycle(execution, run, started_ms, react)
      end)

    %{state | task: task}
  end

  defp run_cycle(execution, run, started_ms, react) do
    Invocation.check_deadline!(execution.invocation)
    dag = react.()

    if Dag.is_runnable?(dag) do
      {:continue, dag}
    else
      {:done, WorkflowRunAgent.finish(execution, run, started_ms, fn _, _ -> :ok end)}
    end
  catch
    :throw, :execution_deadline_exceeded -> :execution_deadline_exceeded
  end

  defp expire_invocation(%{run: %{status: status}} = state)
       when status in ["waiting", "completed", "failed", "incomplete", "cancelled"] do
    finish_outcome(stop_attempt(state), {:ok, state.run})
  end

  defp expire_invocation(state) do
    stopped = stop_attempt(state)

    if unclaimed_existing?(state) do
      {:noreply, reply_waiter(stopped, {:error, :timeout})}
    else
      record_expiry(stopped)
    end
  end

  defp unclaimed_existing?(state),
    do: state.run.status in ["pending", "paused"] && !state.created_by_invocation?

  defp record_expiry(state) do
    updated = %{state | steps: Map.new(state.steps, fn {id, step} -> {id, expire_step(step)} end)}
    attrs = WorkflowRun.execution_timeout_attrs(steps(updated), DateTime.utc_now(:second))
    run = struct!(state.run, attrs)

    case record(%{updated | run: run}, changed_steps(updated, state) ++ [run]) do
      {:ok, state} -> {:stop, :normal, reply_waiter(state, {:error, :timeout})}
      {error, state} -> {:stop, :normal, reply_waiter(state, error)}
    end
  end

  defp expire_step(%{status: status} = step) when status in ["running", "waiting"],
    do: finish_step(step, {:failed, WorkflowRun.execution_timeout_error(), step.logs || [], []})

  defp expire_step(step), do: step

  defp finish_outcome(state, outcome) do
    state = reply_waiter(state, outcome)
    if state.run.status == "waiting", do: {:noreply, state}, else: {:stop, :normal, state}
  end

  defp suspend(state, status) do
    state = stop_attempt(state)
    now = DateTime.utc_now(:second)

    attrs =
      if status == "cancelled", do: %{status: status, finished_at: now}, else: %{status: status}

    run = struct!(state.run, attrs)

    state = mark_steps(state, status, now)

    approvals =
      Map.filter(state.approvals, fn {_id, approval} ->
        not is_nil(waiting_step(state, approval.step_name))
      end)

    %{state | run: run, approvals: approvals}
  end

  defp stop_attempt(state) do
    if state.task, do: Task.shutdown(state.task, :brutal_kill)
    %{state | task: nil, attempt: nil, execution: nil}
  end

  defp finish_suspension(state, status) do
    suspended = suspend(state, status)
    changes = [suspended.run | changed_steps(suspended, state)]

    case record(suspended, changes) do
      {:ok, state} ->
        outcome = {:ok, state.run}
        state = reply_waiter(state, outcome)

        case status do
          "cancelled" -> {:stop, :normal, outcome, state}
          "paused" -> {:reply, outcome, state}
        end

      {error, state} ->
        stop_for_audit_error(state, error)
    end
  end

  defp mark_steps(state, status, now) do
    affected = if status == "cancelled", do: ~w(running waiting paused), else: ["running"]

    steps =
      Map.new(state.steps, fn {id, step} ->
        if step.status in affected,
          do: {id, %{step | status: status, finished_at: now}},
          else: {id, step}
      end)

    %{state | steps: steps}
  end

  defp reply_waiter(state, reply) do
    if state.waiter do
      outcome = WorkflowRunAgent.reply(reply, state.invocation, fn -> steps(state) end)
      GenServer.reply(state.waiter, outcome)
    end

    if state.deadline_timer, do: Process.cancel_timer(state.deadline_timer)
    if state.caller_ref, do: Process.demonitor(state.caller_ref, [:flush])

    %{
      state
      | waiter: nil,
        caller_ref: nil,
        deadline_timer: nil,
        invocation: %Invocation{},
        created_by_invocation?: false
    }
  end

  defp transition(:get_run, state), do: {state.run, state}

  defp transition({:update_run, attrs}, state) do
    run = struct!(state.run, attrs)
    {{:ok, run}, %{state | run: run}, [run]}
  end

  defp transition(:steps, state), do: {steps(state), state}

  defp transition({:find_step, name}, state) do
    {latest_step(state, &(&1.step_name == name)), state}
  end

  defp transition({:terminal_step, name}, state) do
    {latest_step(state, &(&1.step_name == name and &1.status in @terminal)), state}
  end

  defp transition({:start_step, attrs}, state) do
    now = DateTime.utc_now(:second)

    step =
      struct!(
        StepRun,
        Map.merge(attrs, %{
          id: Ecto.UUID.generate(),
          workflow_run_id: state.run.id,
          started_at: now,
          inserted_at: DateTime.utc_now()
        })
      )

    {{:ok, step}, put_step(state, step), [step]}
  end

  defp transition({:finish_step, id, outcome}, state) do
    step = state.steps |> Map.fetch!(id) |> finish_step(outcome)
    {{:ok, step}, put_step(state, step), [step]}
  end

  defp transition(:fail_orphaned_steps, state) do
    updated = mark_steps(state, "failed", DateTime.utc_now(:second))
    {:ok, updated, changed_steps(updated, state)}
  end

  defp transition({:create_approval, attrs}, state) do
    approval = struct!(StepApproval, Map.put(attrs, :id, Ecto.UUID.generate()))
    {{:ok, approval}, %{state | approvals: Map.put(state.approvals, approval.id, approval)}}
  end

  defp transition({:step_event, id, event}, state) do
    with %StepRun{} = step <- Map.get(state.steps, id),
         {:ok, evidence} <- Workflows.step_event(id, state.run.id, event) do
      if Enum.any?(step.trace_events, &(&1["id"] == evidence["id"])) do
        {{:ok, step}, state}
      else
        step = %{step | trace_events: step.trace_events ++ [evidence]}
        {{:ok, step}, put_step(state, step), {:diagnostic, {:step_event, id, evidence}}}
      end
    else
      nil -> {{:error, :step_not_found}, state}
      {:error, reason} -> {{:error, reason}, state}
    end
  end

  defp respond_to_transition({result, state}), do: {:reply, result, state}

  defp respond_to_transition({result, state, {:diagnostic, entry}}) do
    case record(state, [entry]) do
      {:ok, state} -> {:reply, result, state}
      {error, state} -> {:reply, error, state}
    end
  end

  defp respond_to_transition({result, state, changes}) do
    case record(state, changes) do
      {:ok, state} -> {:reply, result, state}
      {error, state} -> stop_for_audit_error(state, error)
    end
  end

  defp record(state, []), do: {:ok, state}

  defp record(state, changes) do
    sequence = state.audit_sequence + 1
    state = %{state | audit_sequence: sequence}

    case AuditDestination.record_independent_transition(state.audit, state.run, sequence, changes) do
      :ok -> {:ok, state}
      {:error, _reason} = error -> {error, state}
    end
  end

  defp stop_for_audit_error(state, error) do
    Logger.error("[workflow] independent audit delivery failed", run_id: state.run.id)
    {:stop, :normal, error, reply_waiter(state, error)}
  end

  defp changed_steps(updated, previous) do
    updated
    |> steps()
    |> Enum.reject(&(&1 == Map.get(previous.steps, &1.id)))
  end

  defp steps(state), do: state.steps |> Map.values() |> Enum.sort_by(& &1.step_index)

  defp latest_step(state, matches?) do
    state.steps
    |> Map.values()
    |> Enum.filter(matches?)
    |> Enum.max_by(&{DateTime.to_unix(&1.inserted_at, :microsecond), &1.id}, fn -> nil end)
  end

  defp put_step(state, step), do: %{state | steps: Map.put(state.steps, step.id, step)}

  defp finish_step(step, {:completed, results, logs}),
    do: %{
      step
      | status: "completed",
        results: results,
        logs: logs,
        finished_at: DateTime.utc_now(:second)
    }

  defp finish_step(step, {:failed, errors, logs, opts}) do
    %{
      step
      | status: Keyword.get(opts, :status, "failed"),
        errors: errors,
        logs: logs,
        results: Keyword.get(opts, :results, step.results),
        finished_at: DateTime.utc_now(:second)
    }
  end

  defp finish_step(step, {:skipped, metadata}),
    do: %{step | status: "skipped", results: metadata, finished_at: DateTime.utc_now(:second)}

  defp finish_step(step, :waiting), do: %{step | status: "waiting"}

  defp decide(%{task: nil} = state, id, decision, actor) do
    approval = Map.get(state.approvals, id)

    with :ok <- Workflows.validate_pending_review(state.run, approval),
         %StepRun{} = step <- waiting_step(state, approval.step_name) do
      {_approval_attrs, outcome} = Workflows.review_decision(decision, actor)
      step = finish_review_step(step, outcome, state)
      state = put_step(state, step)
      attrs = Workflows.review_run_attrs(decision, step.step_name, fn -> steps(state) end)
      run = struct!(state.run, attrs)
      {:ok, step, %{state | run: run, approvals: Map.delete(state.approvals, approval.id)}}
    else
      nil -> {:error, :already_decided}
      {:error, _reason} = error -> error
    end
  end

  defp decide(_state, _id, _decision, _actor), do: {:error, :not_waiting}

  defp waiting_step(state, name) do
    latest_step(state, &(&1.step_name == name and &1.status == "waiting"))
  end

  defp finish_review_step(step, {:completed, results}, state) do
    results = Workflows.approved_step_results(steps(state), step, results)
    finish_step(step, {:completed, results, []})
  end

  defp finish_review_step(step, {:failed, errors}, _state),
    do: finish_step(step, {:failed, errors, [], []})
end
