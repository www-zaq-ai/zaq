defmodule Zaq.Agent.MCP.TimeoutTransition do
  @moduledoc """
  Runs a shared MCP client replacement and publishes its conservative timeout.

  A supervised task owns the marker through completion, including when the
  caller stops waiting. Readers do not wait on the task or call the agent server.
  """

  @registry Jido.registry_name(Zaq.Agent.Jido)

  @doc "Returns the timeout for an in-progress replacement, if any."
  def lookup(id) do
    case Registry.lookup(@registry, key(id)) do
      [{_owner, timeout}] -> timeout
      [] -> nil
    end
  rescue
    ArgumentError -> {:error, :mcp_timeout_transition_unavailable}
  end

  @doc "Runs a replacement with a published timeout and bounds how long the caller waits."
  def run(id, request_timeout, wait_ms, replace) do
    caller = self()
    start_ref = make_ref()

    task =
      Task.Supervisor.async_nolink(Zaq.TaskSupervisor, fn ->
        own_transition(id, request_timeout, caller, start_ref, replace)
      end)

    await_marker(task, start_ref, wait_ms)
  end

  defp own_transition(id, request_timeout, caller, start_ref, replace) do
    case Registry.register(@registry, key(id), request_timeout) do
      {:ok, _partition} ->
        try do
          await_start(caller, start_ref, replace)
        after
          Registry.unregister(@registry, key(id))
        end

      {:error, {:already_registered, _owner}} ->
        {:error, :mcp_timeout_transition_in_progress}
    end
  end

  defp await_start(caller, start_ref, replace) do
    monitor = Process.monitor(caller)
    send(caller, {start_ref, :ready})

    receive do
      ^start_ref ->
        Process.demonitor(monitor, [:flush])
        replace.()

      {:DOWN, ^monitor, :process, ^caller, _reason} ->
        {:error, :mcp_timeout_transition_abandoned}
    end
  end

  defp await_marker(%Task{ref: task_ref} = task, start_ref, wait_ms) do
    receive do
      {^start_ref, :ready} ->
        # A caller holding the endpoint lock cannot time out before the marker is visible.
        send(task.pid, start_ref)
        await_replacement(task, wait_ms)

      {^task_ref, result} ->
        Process.demonitor(task_ref, [:flush])
        result

      {:DOWN, ^task_ref, :process, _pid, _reason} ->
        {:error, :mcp_timeout_transition_unavailable}
    end
  end

  defp await_replacement(task, wait_ms) do
    case Task.yield(task, wait_ms) do
      {:ok, result} ->
        result

      {:exit, _reason} ->
        {:error, :mcp_timeout_transition_unavailable}

      nil ->
        Task.ignore(task)
        {:error, :mcp_endpoint_replacement_timeout}
    end
  end

  defp key(id), do: {__MODULE__, id}
end
