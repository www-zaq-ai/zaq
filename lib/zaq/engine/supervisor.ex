defmodule Zaq.Engine.Supervisor do
  @moduledoc """
  Top-level supervisor for the Engine service.

  The Engine is the orchestrator of ZAQ. It manages ingestion channel adapters
  (document sources) and retrieval channel adapters (messaging platforms).

  ## Startup

  Started when `:engine` is included in the `:roles` config or `ROLES` env var.

      # config/dev.exs
      config :zaq, roles: [:bo, :agent, :ingestion, :channels, :engine]

      # or via env
      ROLES=engine iex --sname engine@localhost --cookie zaq_dev -S mix

  ## Children

  - `Zaq.Engine.Telemetry.Supervisor` — runtime telemetry collection
  - `Zaq.People.AuthRateLimiter` — distributed OTP Person/IP issuance budgets only
  - `Zaq.Engine.Extension` — optional local gateway connectivity cache
  - `Zaq.Engine.Extension.ActionSupervisor` — Action workers that outlive a stream runtime
  - `Zaq.Engine.Connect.DeviceSupervisor` — temporary device sign-in workers, never recovered
  - `Zaq.Engine.IngestionSupervisor` — supervises all ingestion channel adapters
  - `Zaq.Engine.RetrievalSupervisor` — supervises all retrieval channel adapters
  - `Zaq.Engine.Workflows.StartupRecovery` — one-shot task that enqueues a recovery job per stale run
  """

  use Supervisor

  alias Zaq.Engine.Extension.ActionWorkers
  alias Zaq.Engine.GrpcSettings

  def start_link(opts \\ []) do
    GrpcSettings.load()
    Supervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(opts) do
    children = [
      {Registry, keys: :unique, name: Zaq.Engine.Workflows.RunRegistry},
      {DynamicSupervisor,
       strategy: :one_for_one, name: Zaq.Engine.Workflows.EphemeralRun.Supervisor},
      Zaq.Engine.Telemetry.Supervisor,
      Zaq.Engine.ResourceLifecycle.Supervisor,
      Zaq.People.AuthRateLimiter,
      %{
        id: Zaq.Engine.Extension.ActionSupervisor,
        start: {ActionWorkers, :start_pool_link, []},
        type: :supervisor
      },
      {Zaq.Engine.Extension, Keyword.take(opts, [:ui_catalog])},
      {DynamicSupervisor, strategy: :one_for_one, name: Zaq.Engine.Connect.DeviceSupervisor},
      Zaq.Engine.IngestionSupervisor,
      Zaq.Engine.RetrievalSupervisor,
      Zaq.Engine.EventRegistry,
      Zaq.Engine.Workflows.StartupRecovery
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end
end
