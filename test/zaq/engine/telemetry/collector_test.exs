defmodule Zaq.Engine.Telemetry.CollectorTest do
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Zaq.Engine.Telemetry.Collector
  alias Zaq.Repo
  alias Zaq.System, as: SystemConfig

  @policy_key {Collector, :policy}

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
end
