defmodule Zaq.Engine.Workflows.RunWatcher do
  @moduledoc """
  Monitors a persisted workflow driver and interrupts its exact attempt
  when the driver dies before settling the run.

  `watch/3` spawns one **disposable, per-run** sentinel (via
  `Zaq.TaskSupervisor` — not a shared/centralized process) that monitors the
  driving process. Deliberately not centralized: a slow recovery for one run
  must never delay another run's start or another run's recovery, and there is
  no shared mailbox for concurrent `watch/3` calls to queue behind.

  ## Lifecycle

  The sentinel's job ends the instant either:
  - `done/1` is called — the persisted driver returned after settling the
    run or its claim was rejected. Neither outcome needs orphan recovery.
  - the driver dies unexpectedly. The watcher rechecks the run's current
    status and attempt before interrupting it. Pause and cancellation commit
    their new state before terminating the driver.

  Either way the sentinel terminates immediately after — it is scoped to *this
  invocation's* outcome, not to the calling process's entire remaining
  lifetime. A blanket `after`-based cleanup in the caller would be wrong here:
  `WorkflowRunAgent` deliberately lets an unexpected Runic-level crash
  propagate to its caller uncaught (see its moduledoc), and if `done/1` fired
  unconditionally on that unwind, orphan-recovery would be defeated for
  exactly the case it exists to catch. `PersistedDriver` calls `done/1` only
  after a normal return.

  For an isolated synchronous invocation, the watcher monitors the caller and
  owns the execution task from preparation onward. The task must acknowledge
  its prepared attempt with the watcher before claiming it.
  """

  require Logger

  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.Invocation
  alias Zaq.Engine.Workflows.RunRegistry

  @grace_period_ms 200
  @watch_timeout_ms 1_000

  @doc """
  Watches `driver_pid` for the supplied run and attempt.
  Blocks briefly until the sentinel confirms its monitor is live, so a driver
  that dies immediately after this call is never missed. Returns
  `{:ok, watcher_pid}` — pass it to `done/1` once the run's execution reaches a
  normal, finalized outcome.
  """
  @spec watch(String.t(), pid(), Ecto.UUID.t() | nil) :: {:ok, pid()} | {:error, term()}
  def watch(run_id, driver_pid, attempt)
      when is_binary(run_id) and is_pid(driver_pid) do
    ack = :erlang.alias([:reply])

    try do
      with {:ok, watcher_pid} <-
             Task.Supervisor.start_child(Zaq.TaskSupervisor, fn ->
               mon_ref = Process.monitor(driver_pid)
               send(ack, {ack, :watching})
               await_outcome(run_id, attempt, mon_ref)
             end) do
        receive do
          {^ack, :watching} -> {:ok, watcher_pid}
        after
          @watch_timeout_ms ->
            done(watcher_pid)
            {:error, :watch_timeout}
        end
      end
    after
      :erlang.unalias(ack)
    end
  end

  @doc "Stops the watcher after the driver returns normally."
  @spec done(pid()) :: :ok
  def done(watcher_pid) when is_pid(watcher_pid) do
    send(watcher_pid, :done)
    :ok
  end

  @doc "Runs an opt-in synchronous invocation separately from the calling process."
  def isolate(run_id, invocation, :sync, created?, drive) do
    caller = self()

    watcher =
      Task.Supervisor.async_nolink(Zaq.TaskSupervisor, fn ->
        supervise_driver(run_id, invocation, caller, created?, drive)
      end)

    case Task.yield(watcher, :infinity) do
      {:ok, outcome} -> outcome
      {:exit, reason} -> {:error, {:workflow_watcher_exited, reason}}
    end
  end

  def isolate(run_id, invocation, :async, created?, drive) do
    with {:ok, _watcher} <-
           Task.Supervisor.start_child(Zaq.TaskSupervisor, fn ->
             supervise_driver(run_id, invocation, nil, created?, drive)
           end) do
      :ok
    end
  end

  @doc "Hands the committed control result to the watcher of the exact isolated attempt."
  def finish_control(run, updated) do
    case Registry.lookup(RunRegistry, watcher_key(run.id, run.execution_attempt)) do
      [{watcher, _value}] ->
        ref = Process.monitor(watcher)
        send(watcher, {:control_settled, run.execution_attempt, updated})

        # A resume can claim the run as soon as the worker exits. The original
        # caller still needs the pause snapshot from its own attempt.
        receive do
          {:DOWN, ^ref, :process, ^watcher, _reason} -> :ok
        end

      [] ->
        :no_watcher
    end
  end

  defp watcher_key(run_id, attempt), do: {:invocation_watcher, run_id, attempt}

  @doc "Confirms that the isolated driver is monitored before it takes its exact claim."
  def watch_isolated(watcher, attempt, previous_status) do
    tag = :erlang.alias([:reply])

    try do
      send(watcher, {:watch, self(), tag, attempt, previous_status})

      receive do
        {^tag, :watching} -> :ok
      after
        @watch_timeout_ms -> {:error, :watch_timeout}
      end
    after
      :erlang.unalias(tag)
    end
  end

  defp supervise_driver(run_id, invocation, caller, created?, drive) do
    Process.flag(:trap_exit, true)

    if Invocation.remaining_ms(invocation) == 0 do
      {:error, :timeout}
    else
      caller_ref = if caller, do: Process.monitor(caller)
      watcher = self()
      worker = Task.Supervisor.async(Zaq.TaskSupervisor, fn -> drive.(watcher) end)
      await_isolated(run_id, caller_ref, worker, {nil, nil}, invocation, created?)
    end
  end

  defp await_isolated(
         run_id,
         caller_ref,
         %Task{ref: ref, pid: pid} = worker,
         {attempt, previous_status} = claim,
         invocation,
         created?
       ) do
    receive do
      {:watch, ^pid, tag, new_attempt, status} ->
        if Invocation.remaining_ms(invocation) == 0 do
          expire_driver(run_id, worker, claim, created?)
        else
          {:ok, _registry} = Registry.register(RunRegistry, watcher_key(run_id, new_attempt), nil)
          send(tag, {tag, :watching})
          await_isolated(run_id, caller_ref, worker, {new_attempt, status}, invocation, created?)
        end

      {:claimed, ^pid, ^attempt} ->
        await_isolated(run_id, caller_ref, worker, {attempt, "running"}, invocation, created?)

      {:control_settled, ^attempt, %{id: ^run_id} = run} ->
        Task.shutdown(worker, :brutal_kill)
        {:ok, run}

      {^ref, {:error, :execution_deadline_exceeded}} ->
        Process.demonitor(ref, [:flush])
        settle_timeout(run_id, claim, created?)

      {^ref, outcome} ->
        Process.demonitor(ref, [:flush])
        outcome

      {:DOWN, ^caller_ref, :process, _caller, _reason} ->
        Task.shutdown(worker, :brutal_kill)
        if attempt, do: handle_driver_down(run_id, attempt, :caller_terminated)

      {:DOWN, ^ref, :process, ^pid, reason} ->
        isolated_exit(run_id, attempt, previous_status, reason)
    after
      Invocation.receive_timeout(invocation) ->
        if Invocation.remaining_ms(invocation) == 0 do
          expire_driver(run_id, worker, claim, created?)
        else
          await_isolated(run_id, caller_ref, worker, claim, invocation, created?)
        end
    end
  end

  defp expire_driver(run_id, worker, claim, created?) do
    case Task.shutdown(worker, :brutal_kill) do
      {:ok, {:error, :execution_deadline_exceeded}} -> settle_timeout(run_id, claim, created?)
      {:ok, outcome} -> outcome
      _stopped -> settle_timeout(run_id, claim, created?)
    end
  end

  defp settle_timeout(run_id, {attempt, previous_status}, created?) do
    case Workflows.record_execution_timeout(run_id, attempt, created?) do
      {:ok, :expired} -> {:error, :timeout}
      {:ok, %{status: "paused"}} when previous_status == "paused" -> {:error, :timeout}
      {:ok, _run} = outcome -> outcome
      {:error, reason} -> {:error, {:timeout_settlement_failed, reason}}
    end
  end

  defp isolated_exit(run_id, attempt, previous_status, reason) do
    case attempt && handle_driver_down(run_id, attempt, reason) do
      {:ok, %{status: "paused", execution_attempt: nil} = run} when previous_status != "paused" ->
        {:ok, run}

      {:ok, %{execution_attempt: ^attempt} = run} ->
        {:ok, run}

      {:error, _reason} = error ->
        error

      _unclaimed ->
        {:error, {:workflow_worker_exited, reason}}
    end
  end

  defp await_outcome(run_id, attempt, mon_ref) do
    receive do
      :done ->
        :ok

      {:DOWN, ^mon_ref, :process, _pid, reason} ->
        handle_driver_down(run_id, attempt, reason)
    end
  end

  defp handle_driver_down(run_id, attempt, reason) do
    # Give a concurrent shutdown interruption a chance to settle the same run.
    Process.sleep(@grace_period_ms)

    case Workflows.get_run(run_id) do
      %{status: status, execution_attempt: ^attempt} = run
      when status in ["running", "pending"] ->
        Logger.warning(
          "[workflow] driving process died unexpectedly — recovering orphaned run " <>
            "run_id=#{run_id} exit_reason=#{inspect(reason)}"
        )

        Workflows.interrupt_run(run,
          recovery: true,
          reason: "process_terminated",
          message:
            "The process running this workflow was terminated unexpectedly: " <>
              describe_exit_reason(reason)
        )

      %{status: status, execution_attempt: ^attempt} = run
      when status in ["completed", "failed", "incomplete", "waiting", "cancelled", "interrupted"] ->
        {:ok, run}

      %{status: "paused", execution_attempt: nil} = run ->
        {:ok, run}

      _other ->
        :unclaimed
    end
  end

  # `:killed` is the special, untrappable reason OTP always reports for
  # `Process.exit(pid, :kill)` regardless of what the killer intended (an
  # external `kill -9`, an OOM-kill, etc.) — worth a plain-language gloss
  # rather than the bare atom. An uncaught `raise` is delivered as
  # `{exception, stacktrace}`; surface the exception's own message rather than
  # the raw tuple. Anything else (opaque supervisor/infra exit reasons) is
  # inspected verbatim — the point is to never collapse an unrecognized reason
  # into a generic label.
  defp describe_exit_reason(:killed),
    do: "the process was killed (e.g. an out-of-memory kill or a forced termination)"

  defp describe_exit_reason({exception, _stacktrace}) when is_exception(exception),
    do: Exception.message(exception)

  defp describe_exit_reason(reason), do: inspect(reason)
end
