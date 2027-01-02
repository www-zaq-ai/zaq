defmodule Zaq.Release do
  @moduledoc """
  Exposes methods to handle DB tasks on released environment
  where mix is not available
  """
  alias Zaq.Accounts.PeoplePermission

  @app :zaq

  def migrate do
    {:ok, _} = Application.ensure_all_started(:ssl)

    for repo <- repos() do
      {:ok, _, _} =
        Ecto.Migrator.with_repo(repo, fn repo ->
          versions = Ecto.Migrator.run(repo, :up, all: true)
          {:ok, :ok} = PeoplePermission.sync_native(repo)
          versions
        end)
    end
  end

  def rollback(repo, version) do
    {:ok, _} = Application.ensure_all_started(:ssl)

    {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :down, to: version))
  end

  defp repos do
    Application.load(@app)
    Application.fetch_env!(@app, :ecto_repos)
  end
end
