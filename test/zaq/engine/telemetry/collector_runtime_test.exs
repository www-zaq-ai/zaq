defmodule Zaq.Engine.Telemetry.CollectorRuntimeTest do
  use ExUnit.Case, async: true, group: :workflow_peers

  import Zaq.TestSupport.EngineRuntimeCase

  alias Zaq.Engine.Telemetry.Collector
  alias Zaq.Repo
  alias Zaq.System, as: SystemConfig
  alias Zaq.TestSupport.TelemetryCollectorRuntime

  setup_all do
    setup_runtime([Collector])
  end

  setup %{observer: observer} do
    Repo.put_dynamic_repo(observer)

    policy = %{
      capture_infra_metrics: true,
      request_duration_threshold_ms: 250,
      repo_query_duration_threshold_ms: 75
    }

    for {field, value} <- policy do
      assert {:ok, _} = SystemConfig.set_config("telemetry.#{field}", value)
    end

    %{policy: policy}
  end

  test "graceful shutdown detaches handlers and removes the cached policy", ctx do
    remote(ctx.peer, TelemetryCollectorRuntime, :graceful_shutdown, [ctx.policy])
  end

  test "supervisor shutdown cleans up the handler and policy across restarts", ctx do
    remote(ctx.peer, TelemetryCollectorRuntime, :supervisor_restart, [ctx.policy])
  end

  test "a replacement reclaims the handler after the collector is killed", ctx do
    remote(ctx.peer, TelemetryCollectorRuntime, :forced_replacement, [ctx.policy])
  end
end
