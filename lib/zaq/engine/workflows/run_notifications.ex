defmodule Zaq.Engine.Workflows.RunNotifications do
  @moduledoc "Publishes durable workflow lifecycle events through the Engine role."

  alias Zaq.Event

  @doc "Publishes the lifecycle event for a committed run transition."
  def publish(action, run) do
    %{action: action, run_id: run.id, workflow_id: run.workflow_id}
    |> Event.new(:engine, name: :workflow, actor: run.source_event && run.source_event.actor)
    |> router().dispatch()
  end

  @doc "Announces that the persisted driver has claimed the run."
  def started(run), do: broadcast("workflow:#{run.workflow_id}", {:run_started, snapshot(run)})

  @doc "Broadcasts a successful run write after its enclosing transaction commits."
  def broadcast_run({:ok, run} = result) do
    snapshot = snapshot(run)
    broadcast("workflow_run:#{run.id}", {:run_updated, snapshot})

    if run.status in ["completed", "failed", "cancelled", "incomplete"] do
      broadcast("workflow:#{run.workflow_id}", {:run_finished, snapshot})
    end

    result
  end

  def broadcast_run(result), do: result

  @doc "Broadcasts a workflow notification through the Channels role."
  def broadcast(topic, message) when is_binary(topic) do
    Event.new({:broadcast, topic, message}, :channels, type: :async, opts: [action: :broadcast])
    |> router().dispatch()

    :ok
  end

  defp router, do: Application.get_env(:zaq, :node_router, Zaq.NodeRouter)

  defp snapshot(run),
    do: %{
      run
      | prepared_dag: nil,
        prepared_dag_config: nil,
        prepared_dag_attempt: nil,
        prepared_dag_deadline_ms: nil
    }
end
