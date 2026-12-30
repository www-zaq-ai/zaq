defmodule Zaq.Channels.JidoChatBridge.ListenerStatus do
  @moduledoc false

  @auth_timeout 250

  def runtime_status(mode, bridge_id, %{listener_pids: pids, state_pid: pid}, recorded) do
    details = %{
      bridge_id: bridge_id,
      state_pid: inspect(pid),
      state_alive: is_pid(pid) and Process.alive?(pid),
      listeners_total: length(pids),
      listeners_alive: Enum.count(pids, &Process.alive?/1)
    }

    status = preferred_status(recorded, query_listener_pids(pids))

    cond do
      mode == :linked_device and details.listeners_alive == 0 ->
        %{
          status: :error,
          mode: "linked_device",
          summary: "Linked device listener stopped",
          details: %{bridge_id: bridge_id}
        }

      is_map(status) ->
        status
        |> Map.put_new(:mode, Atom.to_string(mode))
        |> Map.update(:details, %{bridge_id: bridge_id}, &add_bridge_id(&1, bridge_id))

      not details.state_alive and details.listeners_alive == 0 ->
        %{
          status: :error,
          mode: Atom.to_string(mode),
          summary: "Ingress runtime exists but no process is alive",
          reason: :runtime_not_alive,
          details: %{bridge_id: bridge_id}
        }

      true ->
        Map.merge(status_from_auth(:pending), %{mode: Atom.to_string(mode), details: details})
    end
  end

  defp preferred_status(%{status: status} = recorded, _) when status in [:error, "error"],
    do: recorded

  defp preferred_status(%{"status" => status} = recorded, _) when status in [:error, "error"],
    do: recorded

  defp preferred_status(recorded, auth), do: auth || recorded

  defp add_bridge_id(details, id) when is_map(details), do: Map.put_new(details, :bridge_id, id)
  defp add_bridge_id(details, id), do: %{details: details, bridge_id: id}

  def auth_status(pid, timeout \\ @auth_timeout) when is_pid(pid) do
    ref = make_ref()
    monitor_ref = Process.monitor(pid)

    send(pid, {:auth_status, self(), ref})

    receive do
      {^ref, status} ->
        Process.demonitor(monitor_ref, [:flush])
        {:ok, status}

      {:DOWN, ^monitor_ref, :process, ^pid, reason} ->
        {:error, reason}
    after
      timeout ->
        Process.demonitor(monitor_ref, [:flush])
        {:error, :timeout}
    end
  end

  def status_from_auth(:ok) do
    %{status: :ok, summary: "Ingress listener authenticated"}
  end

  def status_from_auth(status) when status in [:pending, :unknown] do
    %{status: :pending, summary: "Ingress listener is connecting and authenticating"}
  end

  def status_from_auth({:error, :timeout}) do
    %{status: :pending, summary: "Ingress listener authentication status is pending"}
  end

  def status_from_auth({:error, reason}), do: from_exit_reason(reason)

  def status_from_auth(_status) do
    %{status: :pending, summary: "Ingress listener authentication status is unknown"}
  end

  def from_exit_reason(:normal), do: nil
  def from_exit_reason(:shutdown), do: nil
  def from_exit_reason({:shutdown, _reason}), do: nil

  def from_exit_reason({:auth_failed, reason}) do
    %{
      status: :error,
      summary: "Ingress listener authentication failed",
      reason: reason
    }
  end

  def from_exit_reason({:transport_failed, reason}) do
    %{
      status: :error,
      summary: "Ingress listener connection failed",
      reason: reason
    }
  end

  def from_exit_reason(reason) do
    %{
      status: :error,
      summary: "Ingress listener stopped",
      reason: reason
    }
  end

  def query_listener_pids(listener_pids) when is_list(listener_pids) do
    listener_pids
    |> Enum.filter(&(is_pid(&1) and Process.alive?(&1)))
    |> Enum.map(&auth_status/1)
    |> status_from_auth_results()
  end

  defp status_from_auth_results([]), do: nil

  defp status_from_auth_results(results) do
    cond do
      Enum.any?(results, &(&1 == {:ok, :ok})) ->
        status_from_auth(:ok)

      error = Enum.find(results, &match?({:error, reason} when reason != :timeout, &1)) ->
        status_from_auth(error)

      true ->
        %{status: :pending, summary: "Ingress listener is connecting and authenticating"}
    end
  end
end
