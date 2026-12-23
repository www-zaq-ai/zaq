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
  """

  require Logger

  alias Zaq.Engine.Workflows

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

        :ok

      _ ->
        :ok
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
