defmodule Zaq.TestSupport.TelemetryCollectorRuntime do
  @moduledoc false

  import ExUnit.Assertions

  alias Zaq.Engine.Telemetry.Collector
  alias Zaq.Engine.Telemetry.Supervisor, as: TelemetrySupervisor

  @handler_id "zaq-engine-telemetry-collector"
  @policy_key {Collector, :policy}
  @events [
    [:phoenix, :router_dispatch, :stop],
    [:phoenix, :router_dispatch, :exception],
    [:zaq, :repo, :query],
    [:oban, :job, :stop],
    [:oban, :job, :exception]
  ]

  def graceful_shutdown(policy) do
    with_temporary_collector(fn _supervisor, pid ->
      assert :persistent_term.get(@policy_key) == policy
      assert_single_handler_per_event()

      ref = Process.monitor(pid)
      assert :ok = GenServer.stop(pid, :normal)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
      assert_detached()
    end)
  end

  def supervisor_restart(policy) do
    for _ <- 1..2 do
      pid = Process.whereis(Collector)
      ref = Process.monitor(pid)

      assert :ok = Supervisor.terminate_child(TelemetrySupervisor, Collector)
      assert_receive {:DOWN, ^ref, :process, ^pid, :shutdown}
      assert_detached()

      assert {:ok, replacement} = Supervisor.restart_child(TelemetrySupervisor, Collector)
      refute replacement == pid
      assert_single_handler_per_event()
      assert :persistent_term.get(@policy_key) == policy
    end
  after
    restore_collector()
  end

  def forced_replacement(policy) do
    with_temporary_collector(fn supervisor, pid ->
      ref = Process.monitor(pid)
      assert Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
      assert_single_handler_per_event()

      replacement_spec = %{temporary_child() | id: :replacement_collector}
      assert {:ok, replacement} = Supervisor.start_child(supervisor, replacement_spec)
      refute replacement == pid
      assert_single_handler_per_event()
      assert :persistent_term.get(@policy_key) == policy
      assert :ok = Supervisor.terminate_child(supervisor, :replacement_collector)
    end)
  end

  defp with_temporary_collector(test) do
    assert :ok = Supervisor.terminate_child(TelemetrySupervisor, Collector)

    try do
      {:ok, supervisor} = Supervisor.start_link([temporary_child()], strategy: :one_for_one)

      try do
        test.(supervisor, Process.whereis(Collector))
      after
        assert :ok = Supervisor.stop(supervisor)
      end
    after
      restore_collector()
    end
  end

  defp temporary_child, do: Supervisor.child_spec(Collector, restart: :temporary)

  defp restore_collector do
    if is_nil(Process.whereis(Collector)) do
      assert {:ok, _pid} = Supervisor.restart_child(TelemetrySupervisor, Collector)
    end
  end

  defp assert_detached do
    for event <- @events, do: assert(handlers(event) == [])
    assert :persistent_term.get(@policy_key, :missing) == :missing
  end

  defp assert_single_handler_per_event do
    for event <- @events, do: assert([%{id: @handler_id}] = handlers(event))
  end

  defp handlers(event),
    do: Enum.filter(:telemetry.list_handlers(event), &(&1.id == @handler_id))
end
