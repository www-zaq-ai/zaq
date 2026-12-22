defmodule Zaq.Engine.Workflows.PersistedDriver do
  @moduledoc """
  Runs a durable workflow inline or in the existing supervised task. The
  executing PID remains the one registered and watched for interruption.
  """

  defstruct []
end

defimpl Zaq.Engine.Workflows.ExecutionDriver, for: Zaq.Engine.Workflows.PersistedDriver do
  require Logger

  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.RunRegistry
  alias Zaq.Engine.Workflows.WorkflowRunAgent

  def start(driver, run, opts, :async) do
    launch(fn -> start(driver, run, opts, :sync) end, run.id)
  end

  def start(_driver, %{status: "pending"} = run, opts, :sync) do
    with {:ok, run} <- Workflows.ensure_prepared_dag(run, Keyword.get(opts, :config)) do
      Workflows.notify_run_started(run)
      WorkflowRunAgent.execute(run, opts)
    end
  end

  def start(_driver, run, _opts, :sync), do: {:error, {:invalid_run_status, run.status}}

  def resume(driver, run, opts, :async) do
    launch(fn -> resume(driver, run, opts, :sync) end, run.id)
  end

  def resume(_driver, %{status: "paused"} = run, opts, :sync) do
    with {:ok, run} <- Workflows.ensure_prepared_dag(run, Keyword.get(opts, :config)) do
      WorkflowRunAgent.execute(run, opts)
    end
  end

  def resume(_driver, _run, _opts, :sync), do: {:error, :not_paused}

  def pause(_driver, %{status: "running"} = run) do
    stop(run.id)
    Workflows.record_pause(run)
  end

  def pause(_driver, _run), do: {:error, :not_running}

  def cancel(_driver, %{status: status} = run)
      when status in ["pending", "running", "waiting", "paused"] do
    stop(run.id)
    Workflows.record_cancellation(run)
  end

  def cancel(_driver, _run), do: {:error, :already_finished}

  defp stop(run_id) do
    RunRegistry
    |> Registry.lookup(run_id)
    |> Enum.each(fn {pid, _value} -> Process.exit(pid, :kill) end)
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
