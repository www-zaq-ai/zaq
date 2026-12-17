defmodule Zaq.Repo do
  @moduledoc """
  Application PostgreSQL repository. URL and CA validation happens at Repo
  initialization so configuration files remain readable before application loading.
  """

  use Boundary, top_level?: true, check: [out: false]

  use Ecto.Repo,
    otp_app: :zaq,
    adapter: Ecto.Adapters.Postgres

  import Ecto.Query

  @doc "Reads an ID-ordered page or selects a single ID within the given query."
  def all_by_id(query, opts) do
    case opts[:id] do
      nil ->
        after_id = Keyword.get(opts, :after_id, 0)
        limit = Keyword.get(opts, :limit, 50)
        all(from row in query, where: row.id > ^after_id, order_by: row.id, limit: ^limit)

      id ->
        all(from row in query, where: row.id == ^id)
    end
  end

  @impl true
  def init(_type, config) do
    {ca_file, config} = Keyword.pop(config, :database_ssl_ca_cert_file)

    case Keyword.pop(config, :url) do
      {nil, config} -> {:ok, config}
      {url, config} -> {:ok, Keyword.merge(config, Zaq.DatabaseConfig.from_url!(url, ca_file))}
    end
  end
end
