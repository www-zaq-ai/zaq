defmodule Zaq.TestSupport.ResourceLifecyclePeer do
  @moduledoc false

  alias Zaq.Agent.Tools.Web.CloseBrowserSession
  alias Zaq.Engine.ResourceLifecycle

  def start_engine do
    {:ok, supervisor} =
      Supervisor.start_link([ResourceLifecycle.Supervisor],
        strategy: :one_for_one,
        name: Zaq.Engine.Supervisor
      )

    Process.unlink(supervisor)
    :ok
  end

  def start_agent(engine_node) do
    true = Node.connect(engine_node)
    {:ok, _} = Application.ensure_all_started(:jido_action)

    {:ok, supervisor} =
      Supervisor.start_link([], strategy: :one_for_one, name: Zaq.Agent.Supervisor)

    Process.unlink(supervisor)
    :ok
  end

  def start_owner, do: spawn(:timer, :sleep, [:infinity])

  def cleanup_event(session), do: CloseBrowserSession.event(session)
end
