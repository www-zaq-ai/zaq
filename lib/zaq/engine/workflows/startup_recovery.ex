defmodule Zaq.Engine.Workflows.StartupRecovery do
  @moduledoc """
  One-shot task that runs when the engine node starts.

  Enqueues a `RunRecoveryWorker` job for each unclaimed `"running"` or
  `"pending"` run. A claim stays fenced when the Engine cannot tell whether
  its driver stopped or is on an unreachable peer.
  """

  use Task, restart: :transient

  require Logger

  alias Zaq.Engine.Workflows.RunRecoveryWorker

  def start_link(opts \\ []) do
    Task.start_link(__MODULE__, :run, [opts])
  end

  def run(_opts) do
    case RunRecoveryWorker.enqueue_all() do
      0 ->
        Logger.info("[StartupRecovery] No stale workflow runs found")

      count ->
        Logger.info("[StartupRecovery] Enqueued recovery for #{count} stale workflow run(s)")
    end

    :ok
  end
end
