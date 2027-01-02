defmodule Zaq.Engine.Workflows.EngineRestartTest do
  use ExUnit.Case, async: true, group: :workflow_peers

  alias Zaq.Engine.Supervisor, as: EngineSupervisor
  alias Zaq.Engine.Telemetry.Collector
  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.Audit.History
  alias Zaq.Engine.Workflows.Steps.HumanInTheLoop
  alias Zaq.Event
  alias Zaq.TestSupport.WorkflowControlPeer

  test "a full Engine restart expires an ephemeral review but preserves its audit and durable reviews" do
    peer = start_engine_peer()

    assert {:ok, workflow} =
             :peer.call(peer, Workflows, :create_workflow, [
               %{
                 name: "Review across an Engine restart",
                 nodes: [
                   %{name: "review", type: "action", module: inspect(HumanInTheLoop), index: 0}
                 ],
                 edges: []
               }
             ])

    event = Event.new(%{}, :engine)

    assert {:ok, %{status: "waiting"} = persisted} =
             :peer.call(peer, Workflows, :create_and_start_run, [workflow, event])

    assert {:ok, %{status: "waiting"} = ephemeral} =
             :peer.call(peer, Workflows, :create_and_start_run, [
               workflow,
               event,
               %{},
               [mode: :ephemeral, audit_destination: :database]
             ])

    assert %{status: "pending"} =
             :peer.call(peer, Workflows, :get_pending_approval, [ephemeral])

    audit = :peer.call(peer, History, :list, [ephemeral.id, workflow.id])
    assert %{changes: [%{"kind" => "run", "status" => "waiting"}]} = List.last(audit)

    engine = :peer.call(peer, Process, :whereis, [EngineSupervisor])
    collector = :peer.call(peer, Process, :whereis, [Collector])
    assert is_pid(engine)
    assert is_pid(collector)

    assert :ok =
             :peer.call(peer, Supervisor, :terminate_child, [Zaq.Supervisor, EngineSupervisor])

    assert {:ok, replacement} =
             :peer.call(peer, Supervisor, :restart_child, [Zaq.Supervisor, EngineSupervisor])

    refute replacement == engine
    new_collector = :peer.call(peer, Process, :whereis, [Collector])
    assert is_pid(new_collector)
    refute new_collector == collector

    assert {:error, :execution_expired} =
             :peer.call(peer, Workflows, :resume_run, [ephemeral])

    assert nil == :peer.call(peer, Workflows, :get_run, [ephemeral.id])
    assert [] == :peer.call(peer, Workflows, :list_step_runs, [ephemeral.id])
    assert audit == :peer.call(peer, History, :list, [ephemeral.id, workflow.id])

    assert %{status: "waiting"} = :peer.call(peer, Workflows, :get_run!, [persisted.id])

    assert %{status: "pending"} =
             approval =
             :peer.call(peer, Workflows, :get_pending_approval, [persisted])

    assert {:ok, %{status: "completed"}} =
             :peer.call(peer, Zaq.TestSupport.WorkflowReview, :decide, [
               persisted,
               approval,
               {:approve, %{}},
               "reviewer"
             ])
  end

  defp start_engine_peer do
    paths = Enum.flat_map(:code.get_path(), &[~c"-pa", &1])

    {:ok, peer, _node} =
      :peer.start_link(%{connection: :standard_io, args: [~c"+S", ~c"2:2" | paths]})

    Process.unlink(peer)
    on_exit(fn -> :peer.stop(peer) end)

    assert :ok =
             :peer.call(
               peer,
               WorkflowControlPeer,
               :start_full_engine,
               [Zaq.Repo.config()],
               15_000
             )

    peer
  end
end
