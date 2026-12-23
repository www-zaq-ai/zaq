defmodule Zaq.Engine.Workflows.PersistedDriver do
  @moduledoc """
  Runs a durable workflow inline or in the existing supervised task. The
  executing PID remains the one registered and watched for interruption.
  """

  require Logger

  alias Zaq.Engine.Workflows

  alias Zaq.Engine.Workflows.{
    DatabaseState,
    Execution,
    RunRegistry,
    RunWatcher,
    WorkflowRun,
    WorkflowRunAgent
  }

  alias Zaq.Event

  defstruct []

  @doc "Claims and executes a prepared run in the calling process."
  def execute_prepared(%WorkflowRun{prepared_dag: nil}, _opts),
    do: {:error, :missing_prepared_dag}

  def execute_prepared(%WorkflowRun{prepared_dag_attempt: attempt} = run, opts)
      when is_binary(attempt) do
    case Registry.register(RunRegistry, run.id, attempt) do
      {:ok, _registry} ->
        try do
          execute_claim(run, attempt, opts)
        after
          Registry.unregister(RunRegistry, run.id)
        end

      {:error, {:already_registered, _pid}} ->
        DatabaseState.claim_error(run, Workflows.get_run(run.id))
    end
  end

  defp execute_claim(prepared, attempt, opts) do
    watcher = start_watcher(prepared.id, attempt)

    result =
      with {:ok, run} <- DatabaseState.claim(prepared, attempt) do
        if opts[:notify_started], do: Workflows.notify_run_started(prepared)
        execution = Execution.persisted(run.id, run.audit_destination, attempt)
        release = fn -> Registry.unregister(RunRegistry, run.id) end
        WorkflowRunAgent.run_prepared(run, execution, release)
      end

    RunWatcher.done(watcher)
    result
  end

  defp start_watcher(run_id, attempt) do
    case RunWatcher.watch(run_id, self(), attempt) do
      {:ok, pid} ->
        pid

      {:error, reason} ->
        Logger.warning("[workflow] failed to start orphan watcher",
          run_id: run_id,
          reason: inspect(reason)
        )

        nil
    end
  end

  @doc "Returns the local PID registered for this exact durable attempt."
  def local_driver(%{id: run_id, execution_attempt: attempt}) do
    case Registry.lookup(RunRegistry, run_id) do
      [{pid, ^attempt}] -> if Process.alive?(pid), do: pid
      _other -> nil
    end
  end

  @doc "Locates a durable driver without using database topology or mutating the run."
  def locate_node(run, router) do
    probe =
      Event.new(
        %{action: "run.locate_owner", run_id: run.id, attempt: run.execution_attempt},
        :engine,
        opts: [action: :workflow, confidential: true]
      )

    with {:ok, replies} <- router.dispatch_all(probe),
         [owner] <- for(%Event{response: {:ok, owner}} <- replies, is_atom(owner), do: owner) do
      {:ok, owner}
    else
      _no_unique_owner -> {:error, :execution_unavailable}
    end
  end
end

defimpl Zaq.Engine.Workflows.ExecutionDriver, for: Zaq.Engine.Workflows.PersistedDriver do
  require Logger

  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.Execution
  alias Zaq.Engine.Workflows.PersistedDriver

  def start(driver, run, opts, :async) do
    launch(fn -> start(driver, run, opts, :sync) end, run.id)
  end

  def start(_driver, run, opts, :sync) do
    with :ok <- Execution.check_transition(:start, run.status),
         {:ok, run} <- Workflows.ensure_prepared_dag(run, Keyword.get(opts, :config)) do
      PersistedDriver.execute_prepared(run, Keyword.put(opts, :notify_started, true))
    end
  end

  def resume(driver, run, opts, :async) do
    launch(fn -> resume(driver, run, opts, :sync) end, run.id)
  end

  def resume(_driver, run, opts, :sync) do
    with :ok <- Execution.check_transition(:resume, run.status),
         {:ok, run} <- Workflows.ensure_prepared_dag(run, Keyword.get(opts, :config)) do
      PersistedDriver.execute_prepared(run, opts)
    end
  end

  def pause(_driver, run) do
    stop_after_transition(run, &Workflows.record_pause/1)
  end

  def cancel(_driver, run) do
    stop_after_transition(run, &Workflows.record_cancellation/1)
  end

  defp stop_after_transition(run, transition) do
    driver = PersistedDriver.local_driver(run)

    with :ok <- require_driver(run, driver),
         {:ok, updated} <- transition.(run) do
      stop_driver(driver)
      {:ok, updated}
    end
  end

  defp require_driver(%{status: "running", execution_attempt: attempt}, nil)
       when is_binary(attempt),
       do: {:error, :execution_unavailable}

  defp require_driver(_run, _driver), do: :ok

  defp stop_driver(nil), do: :ok

  defp stop_driver(pid) do
    monitor = Process.monitor(pid)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
    end
  end

  defp launch(fun, run_id) do
    case Task.Supervisor.start_child(Zaq.TaskSupervisor, fun) do
      {:ok, _pid} ->
        :ok

      {:error, reason} ->
        Logger.error("[workflow] failed to launch supervised run task",
          run_id: run_id,
          reason: inspect(reason)
        )

        {:error, reason}
    end
  end
end
