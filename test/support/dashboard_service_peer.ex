defmodule Zaq.TestSupport.DashboardServicePeer do
  @moduledoc false

  def start_ingestion do
    {:ok, _applications} = Application.ensure_all_started(:elixir)
    {:ok, _applications} = Application.ensure_all_started(:phoenix_pubsub)

    children = [
      {Phoenix.PubSub, name: Zaq.PubSub},
      %{
        id: Zaq.Ingestion.Supervisor,
        start: {Zaq.Ingestion.Supervisor, :start_link, [[]]},
        type: :supervisor
      }
    ]

    {:ok, root} = Supervisor.start_link(children, strategy: :one_for_one)
    Process.unlink(root)
    root
  end
end
