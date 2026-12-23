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
    Invocation,
    RunNotifications,
    RunRegistry,
    RunWatcher,
    WorkflowRun,
    WorkflowRunAgent
  }

  alias Zaq.Event

  defstruct []

  @doc "Runs an opt-in invocation with its own monitored driver and deadline."
  def invoke(run_id, invocation, delivery, created?, drive) do
    run_id
    |> RunWatcher.isolate(invocation, delivery, created?, drive)
    |> WorkflowRunAgent.reply(invocation, fn -> Workflows.list_step_runs(run_id) end)
  end

  @doc "Claims and executes a prepared run in the calling process."
  def execute_prepared(run, opts, watcher \\ nil)

  def execute_prepared(%WorkflowRun{prepared_dag: nil}, _opts, _watcher),
    do: {:error, :missing_prepared_dag}

  def execute_prepared(%WorkflowRun{prepared_dag_attempt: attempt} = run, opts, watcher)
      when is_binary(attempt) do
    case Registry.register(RunRegistry, run.id, attempt) do
      {:ok, _registry} ->
        try do
          execute_claim(run, attempt, opts, watcher)
        after
          Registry.unregister(RunRegistry, run.id)
        end

      {:error, {:already_registered, _pid}} ->
        DatabaseState.claim_error(run, Workflows.get_run(run.id))
    end
  end

  defp execute_claim(prepared, attempt, opts, nil) do
    with {:ok, watcher} <- RunWatcher.watch(prepared.id, self(), attempt) do
      result = claim_and_run(prepared, attempt, opts, nil)
      RunWatcher.done(watcher)
      result
    end
  end

  defp execute_claim(prepared, attempt, opts, watcher) do
    with :ok <- RunWatcher.watch_isolated(watcher, attempt, prepared.status) do
      claim_and_run(prepared, attempt, opts, watcher)
    end
  end

  defp claim_and_run(prepared, attempt, opts, watcher) do
    invocation = Keyword.get(opts, :invocation, %Invocation{})

    with {:ok, run} <- DatabaseState.claim(prepared, attempt, invocation) do
      if watcher, do: send(watcher, {:claimed, self(), attempt})
      run_claimed(run, attempt, invocation, opts)
    end
  end

  defp run_claimed(run, attempt, invocation, opts) do
    if opts[:notify_started], do: RunNotifications.started(run)
    execution = Execution.persisted(run.id, run.audit_destination, attempt, invocation)
    release = fn -> Registry.unregister(RunRegistry, run.id) end
    WorkflowRunAgent.run_prepared(run, execution, release)
  end

  @doc "Prepares the saved run's graph before claiming and entering the driver."
  def prepare_and_execute(run, opts, watcher \\ nil) do
    invocation = Keyword.get(opts, :invocation, %Invocation{})

    with {:ok, prepared} <- Workflows.ensure_prepared_dag(run, opts[:config], invocation) do
      execute_prepared(prepared, opts, watcher)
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
  alias Zaq.Engine.Workflows.RunWatcher

  def start(_driver, run, opts, delivery),
    do: drive(run, Keyword.put(opts, :notify_started, true), :start, delivery)

  def resume(_driver, run, opts, delivery), do: drive(run, opts, :resume, delivery)

  defp drive(run, opts, operation, {:isolated, watcher}) do
    with :ok <- Execution.check_transition(operation, run.status) do
      PersistedDriver.prepare_and_execute(run, opts, watcher)
    end
  end

  defp drive(run, opts, operation, :sync), do: drive(run, opts, operation, {:isolated, nil})

  defp drive(run, opts, operation, :async),
    do: launch(fn -> drive(run, opts, operation, :sync) end, run.id)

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
      if RunWatcher.finish_control(run, updated) == :no_watcher, do: stop_driver(driver)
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
