defmodule Zaq.Agent.MCP.TimeoutTransition do
  @moduledoc """
  Holds the conservative request timeout while a shared MCP client is replaced.

  The agent node's existing Registry holds only the timeout and its temporary
  owner's PID. Readers do not wait on the writer or call the agent server.
  """

  alias Zaq.Agent.MCP.Runtime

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

  @doc "Publishes the timeout bound before replacing the client and retires it after settlement."
  def run(id, timeout, target_pid, replace) do
    writer = self()
    ref = make_ref()

    with {:ok, holder} <-
           Task.Supervisor.start_child(Zaq.TaskSupervisor, fn ->
             hold(writer, ref, id, timeout, target_pid)
           end) do
      await_marker(holder, ref, replace)
    end
  end

  defp await_marker(holder, ref, replace) do
    monitor = Process.monitor(holder)

    receive do
      {^ref, :ready} ->
        replace_with_marker(holder, ref, monitor, replace)

      {:DOWN, ^monitor, :process, ^holder, _reason} ->
        {:error, :mcp_timeout_transition_unavailable}

      {^ref, :busy} ->
        Process.demonitor(monitor, [:flush])
        {:error, :mcp_timeout_transition_in_progress}
    end
  end

  defp replace_with_marker(holder, ref, monitor, replace) do
    result = replace.()
    status = result_status(result)
    send(holder, {ref, status})
    finish_marker(holder, monitor, status)
    result
  catch
    kind, reason ->
      send(holder, {ref, :unresolved})
      Process.demonitor(monitor, [:flush])
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp finish_marker(_holder, monitor, :unresolved), do: Process.demonitor(monitor, [:flush])

  defp finish_marker(holder, monitor, :settled) do
    receive do
      {:DOWN, ^monitor, :process, ^holder, _reason} -> :ok
    end
  end

  defp result_status({:error, {:endpoint_replacement_unresolved, _, _}}), do: :unresolved
  defp result_status({:error, {:endpoint_restore_failed, _, _}}), do: :unresolved
  defp result_status(_result), do: :settled

  defp hold(writer, ref, id, timeout, target_pid) do
    monitor = Process.monitor(writer)

    case Registry.register(@registry, key(id), timeout) do
      {:ok, _partition} ->
        send(writer, {ref, :ready})

        try do
          await_result(ref, monitor, writer, target_pid, id)
        after
          Registry.unregister(@registry, key(id))
        end

      {:error, {:already_registered, _owner}} ->
        send(writer, {ref, :busy})
    end
  end

  defp await_result(ref, monitor, writer, target_pid, id) do
    receive do
      {^ref, :settled} -> :ok
      {^ref, :unresolved} -> await_settlement(monitor, writer, target_pid, id)
      {:DOWN, ^monitor, :process, ^writer, _reason} -> :ok
    end
  end

  defp await_settlement(monitor, writer, target_pid, id) do
    receive do
      {:DOWN, ^monitor, :process, ^writer, _reason} -> :ok
    after
      100 ->
        unless settled?(target_pid, id) do
          await_settlement(monitor, writer, target_pid, id)
        end
    end
  end

  defp settled?(target_pid, id) do
    # A missing definition is only definitive after the target has exited or
    # answered a call queued behind the mutation.
    target_settled? =
      not Process.alive?(target_pid) or
        match?(
          {:ok, _state},
          Runtime.mcp_call(:agent_call_failed, fn -> Jido.AgentServer.state(target_pid) end)
        )

    target_settled? and
      case Runtime.fetch_endpoint(id) do
        {:ok, _endpoint} -> true
        {:error, :unknown_endpoint} -> true
        {:error, _reason} -> false
      end
  end

  defp key(id), do: {__MODULE__, id}
end
