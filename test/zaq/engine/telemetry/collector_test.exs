defmodule Zaq.Engine.Telemetry.CollectorTest do
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Zaq.Engine.Telemetry.Collector
  alias Zaq.Engine.Telemetry.Supervisor, as: TelemetrySupervisor
  alias Zaq.Repo
  alias Zaq.System, as: SystemConfig

  @handler_id "zaq-engine-telemetry-collector"
  @policy_key {Collector, :policy}
  @events [
    [:phoenix, :router_dispatch, :stop],
    [:phoenix, :router_dispatch, :exception],
    [:zaq, :repo, :query],
    [:oban, :job, :stop],
    [:oban, :job, :exception]
  ]

  test "graceful shutdown detaches handlers and removes the cached policy" do
    original_policy = :persistent_term.get(@policy_key, :missing)
    restore_collector_on_exit(original_policy)

    assert :ok = Supervisor.terminate_child(TelemetrySupervisor, Collector)
    assert :ok = detach_handler()

    pid =
      start_supervised!(Supervisor.child_spec({Collector, []}, restart: :temporary))

    assert is_map(:persistent_term.get(@policy_key, :missing))
    assert Enum.all?(@events, &handler_registered?/1)

    ref = Process.monitor(pid)
    assert :ok = GenServer.stop(pid, :normal)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}

    refute Enum.any?(@events, &handler_registered?/1)
    assert :persistent_term.get(@policy_key, :missing) == :missing
  end

  test "supervisor shutdown cleans up the handler and policy across restarts" do
    restore_collector_on_exit(:persistent_term.get(@policy_key, :missing))

    for _ <- 1..2 do
      pid = Process.whereis(Collector)
      monitor = Process.monitor(pid)

      assert :ok = Supervisor.terminate_child(TelemetrySupervisor, Collector)
      assert_receive {:DOWN, ^monitor, :process, ^pid, :shutdown}
      refute Enum.any?(@events, &handler_registered?/1)
      assert :persistent_term.get(@policy_key, :missing) == :missing

      assert {:ok, replacement} = Supervisor.restart_child(TelemetrySupervisor, Collector)
      refute replacement == pid
      assert_single_handler_per_event()
    end
  end

  test "a replacement reclaims the handler after the collector is killed" do
    restore_collector_on_exit(:persistent_term.get(@policy_key, :missing))
    assert :ok = Supervisor.terminate_child(TelemetrySupervisor, Collector)
    assert :ok = detach_handler()

    spec = Supervisor.child_spec(Collector, restart: :temporary)
    pid = start_supervised!(spec)
    monitor = Process.monitor(pid)

    assert Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
    assert_single_handler_per_event()

    replacement = start_supervised!(%{spec | id: :replacement_collector})
    refute replacement == pid
    assert_single_handler_per_event()
    assert is_map(:persistent_term.get(@policy_key, :missing))
    assert :ok = stop_supervised(:replacement_collector)
  end

  test "policy reload falls back to safe defaults when the settings query raises" do
    collector_pid = Process.whereis(Collector)
    assert is_pid(collector_pid)

    original_policy = :persistent_term.get(@policy_key, :missing)
    restore_policy_on_exit(original_policy)

    assert :ok = Sandbox.checkout(Repo)
    assert :ok = Sandbox.allow(Repo, self(), collector_pid)

    assert {:ok, _} = SystemConfig.set_config("telemetry.capture_infra_metrics", true)
    assert {:ok, _} = SystemConfig.set_config("telemetry.request_duration_threshold_ms", 250)

    assert {:ok, _} =
             SystemConfig.set_config("telemetry.repo_query_duration_threshold_ms", 75)

    assert :ok = Collector.reload_policy()
    _ = :sys.get_state(collector_pid)

    assert :persistent_term.get(@policy_key, :missing) == %{
             capture_infra_metrics: true,
             request_duration_threshold_ms: 250,
             repo_query_duration_threshold_ms: 75
           }

    assert :ok = Sandbox.checkin(Repo)
    assert :ok = Collector.reload_policy()
    _ = :sys.get_state(collector_pid)

    assert :persistent_term.get(@policy_key, :missing) == %{
             capture_infra_metrics: false,
             request_duration_threshold_ms: 10,
             repo_query_duration_threshold_ms: 5
           }
  end

  defp restore_policy_on_exit(:missing) do
    on_exit(fn -> :persistent_term.erase(@policy_key) end)
  end

  defp restore_policy_on_exit(policy) do
    on_exit(fn -> :persistent_term.put(@policy_key, policy) end)
  end

  defp restore_collector_on_exit(original_policy) do
    on_exit(fn ->
      if is_nil(Process.whereis(Collector)) do
        _ = detach_handler()
        assert {:ok, _pid} = Supervisor.restart_child(TelemetrySupervisor, Collector)
      end

      case original_policy do
        :missing -> :persistent_term.erase(@policy_key)
        policy -> :persistent_term.put(@policy_key, policy)
      end
    end)
  end

  defp detach_handler do
    case :telemetry.detach(@handler_id) do
      :ok -> :ok
      {:error, :not_found} -> :ok
    end
  end

  defp handler_registered?(event) do
    Enum.any?(:telemetry.list_handlers(event), &(&1.id == @handler_id))
  end

  defp assert_single_handler_per_event do
    for event <- @events do
      assert [%{id: @handler_id}] =
               Enum.filter(:telemetry.list_handlers(event), &(&1.id == @handler_id))
    end
  end
end
