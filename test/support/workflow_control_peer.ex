defmodule Zaq.TestSupport.WorkflowControlPeer do
  @moduledoc false

  alias Ecto.Adapters.SQL.Sandbox
  alias Zaq.Accounts.People
  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.Steps.HumanInTheLoop
  alias Zaq.Engine.Workflows.Test.{NotifyThenBlock, OkAction, SignalListener}
  alias Zaq.Event
  alias Zaq.NodeRouter
  alias Zaq.Permissions
  alias Zaq.Repo

  def start_full_engine(repo_config, opts \\ []) do
    start_dependencies([:oban])
    System.delete_env("ROLES")
    Application.put_env(:zaq, :roles, [:engine])
    Application.put_env(:zaq, Repo, repo_config)

    {:ok, supervisor} =
      Supervisor.start_link(
        [
          Repo,
          {Phoenix.PubSub, name: Zaq.PubSub},
          {Task.Supervisor, name: Zaq.TaskSupervisor},
          {Oban, repo: Repo, testing: :manual},
          SignalListener
        ],
        strategy: :one_for_one,
        name: Zaq.Supervisor
      )

    Process.unlink(supervisor)
    if Keyword.get(opts, :sandbox, true), do: Sandbox.start_owner!(Repo, shared: true)
    {:ok, _engine} = Supervisor.start_child(supervisor, Zaq.Engine.Supervisor)
    :ok
  end

  def start(repo_config, task_supervisor_opts \\ []) do
    start_dependencies([])
    Application.put_env(:zaq, Repo, repo_config)
    Application.put_env(:zaq, :node_router, NodeRouter)

    {:ok, supervisor} =
      Supervisor.start_link(
        [
          Repo,
          {Phoenix.PubSub, name: Zaq.PubSub},
          {Registry, keys: :unique, name: Workflows.RunRegistry},
          {Task.Supervisor, [name: Zaq.TaskSupervisor] ++ task_supervisor_opts},
          SignalListener
        ],
        strategy: :one_for_one,
        name: Zaq.Engine.Supervisor
      )

    Process.unlink(supervisor)
    owner = Sandbox.start_owner!(Repo, shared: true)
    Process.unlink(owner)
    :ok
  end

  def start_blocked_run do
    SignalListener.listen(self())

    {:ok, workflow} =
      Workflows.create_workflow(%{
        name: "Distributed workflow control",
        nodes: [%{name: "block", type: "action", module: inspect(NotifyThenBlock), index: 0}],
        edges: []
      })

    person = create_operator()
    {:ok, _grant} = Permissions.grant(workflow, %{person_id: person.id, access_rights: ["run"]})
    {:ok, run} = Workflows.create_run(workflow, Event.new(%{}, :engine))
    :ok = Workflows.start_run_async(run)
    driver = await_action()
    {Workflows.get_run!(run.id), person.id, driver}
  end

  def create_operator do
    {:ok, person} =
      People.create_person(%{
        full_name: "Remote workflow operator",
        email: "operator-#{Ecto.UUID.generate()}@example.com"
      })

    person
  end

  def create_ephemeral_fixtures do
    operator = create_operator()
    outsider = create_operator()

    {:ok, review} =
      Workflows.create_workflow(%{
        name: "Remote ephemeral review",
        nodes: [
          %{name: "review", type: "action", module: inspect(HumanInTheLoop), index: 0},
          %{name: "deliver", type: "action", module: inspect(OkAction), index: 1}
        ],
        edges: [%{from: "review", to: "deliver"}]
      })

    {:ok, blocked} =
      Workflows.create_workflow(%{
        name: "Remote ephemeral cancellation",
        nodes: [%{name: "block", type: "action", module: inspect(NotifyThenBlock), index: 0}],
        edges: []
      })

    for workflow <- [review, blocked] do
      {:ok, _grant} =
        Permissions.grant(workflow, %{person_id: operator.id, access_rights: ["run"]})
    end

    {review, blocked, operator.id, outsider.id}
  end

  def start_ephemeral_blocked_run(workflow) do
    SignalListener.listen(self())
    {:ok, run} = Workflows.create_run(workflow, Event.new(%{}, :engine), %{}, mode: :ephemeral)
    :ok = Workflows.start_run_async(run)
    {run, await_action()}
  end

  defp await_action do
    receive do
      {:fork_running, worker} -> worker
    after
      5_000 -> raise "workflow did not reach its blocked Action"
    end
  end

  def await_driver_exit(driver) do
    monitor = Process.monitor(driver)

    receive do
      {:DOWN, ^monitor, :process, ^driver, _reason} -> :ok
    after
      5_000 -> raise "workflow driver did not exit"
    end
  end

  defp start_dependencies(extra_apps) do
    for app <- [:ecto_sql, :postgrex, :jido_action, :phoenix_pubsub] ++ extra_apps do
      {:ok, _apps} = Application.ensure_all_started(app)
    end

    Logger.configure(level: :warning)
  end
end
