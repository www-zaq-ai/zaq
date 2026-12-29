defmodule Zaq.TestSupport.EngineRuntimeCase do
  @moduledoc """
  Starts an isolated Engine peer and PostgreSQL database for process-lifecycle tests.
  The peer and observer use ordinary pools and see only committed data.
  """

  import ExUnit.Callbacks

  alias Ecto.Adapters.Postgres
  alias Zaq.Repo
  alias Zaq.TestSupport.WorkflowControlPeer

  def setup_runtime(coverage_namespaces) do
    config =
      Keyword.merge(Repo.config(),
        database: "zaq_engine_runtime_#{Ecto.UUID.generate()}",
        pool: DBConnection.ConnectionPool,
        pool_size: 6
      )

    :ok = Postgres.storage_up(config)
    on_exit(fn -> :ok = Postgres.storage_down(config) end)

    paths = Enum.flat_map(:code.get_path(), &[~c"-pa", &1])

    {:ok, peer, _node} =
      :peer.start_link(%{
        connection: :standard_io,
        args: [~c"+S", ~c"2:2", ~c"+sbwt", ~c"none" | paths]
      })

    Process.unlink(peer)
    on_exit(fn -> :peer.stop(peer) end)

    {:ok, _apps} = remote(peer, Application, :ensure_all_started, [:ex_unit])
    :ok = remote(peer, __MODULE__, :migrate, [config])
    collect_peer_coverage(peer, coverage_namespaces)
    :ok = remote(peer, WorkflowControlPeer, :start_full_engine, [config, [sandbox: false]])

    observer = start_supervised!({Repo, Keyword.put(config, :name, nil)})
    %{peer: peer, observer: observer}
  end

  def remote(peer, module, function, args \\ []),
    do: :peer.call(peer, module, function, args, 40_000)

  defp collect_peer_coverage(peer, namespaces) do
    if Process.whereis(:cover_server) do
      prefixes = Enum.map(namespaces, &(Atom.to_string(&1) <> "."))

      modules =
        Enum.filter(:cover.modules(), fn module ->
          module in namespaces or String.starts_with?(Atom.to_string(module), prefixes)
        end)

      :ok = remote(peer, __MODULE__, :instrument, [modules])
      path = Path.join(System.tmp_dir!(), "zaq_engine_#{Ecto.UUID.generate()}.coverdata")
      file = String.to_charlist(path)

      on_exit(fn ->
        try do
          :ok = remote(peer, :cover, :export, [file])
          :ok = :cover.import(file)
        after
          File.rm(path)
        end
      end)
    end
  end

  @doc "Instruments the selected modules on the Engine peer for coverage export."
  def instrument(modules) do
    {:ok, _pid} = :cover.start()

    for result <- :cover.compile_beam(modules) do
      {:ok, _module} = result
    end

    :ok
  end

  @doc "Installs the vector extension and runs migrations before Engine boot."
  def migrate(config) do
    {:ok, _apps} = Application.ensure_all_started(:ecto_sql)
    {:ok, _apps} = Application.ensure_all_started(:postgrex)
    {:ok, repo} = Repo.start_link(config)

    try do
      Repo.query!("CREATE EXTENSION vector WITH SCHEMA public")

      Ecto.Migrator.run(Repo, Application.app_dir(:zaq, "priv/repo/migrations"), :up,
        all: true,
        log: false
      )

      :ok
    after
      Supervisor.stop(repo)
    end
  end
end
