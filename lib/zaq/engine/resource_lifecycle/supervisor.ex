defmodule Zaq.Engine.ResourceLifecycle.Supervisor do
  @moduledoc false

  use Supervisor

  alias Zaq.Engine.ResourceLifecycle

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    children = [
      {Task.Supervisor, name: ResourceLifecycle.Tasks},
      ResourceLifecycle
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end
end
