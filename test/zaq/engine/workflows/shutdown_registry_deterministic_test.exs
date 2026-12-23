defmodule Zaq.Engine.Workflows.ShutdownRegistryDeterministicTest do
  use ExUnit.Case, async: true, group: :workflow_peers

  alias Ecto.Adapters.SQL.Sandbox
  alias Zaq.Accounts.People
  alias Zaq.Engine.Supervisor, as: EngineSupervisor
  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.Audit.History
  alias Zaq.Engine.Workflows.RunRecoveryWorker
  alias Zaq.Event
  alias Zaq.NodeRouter
  alias Zaq.RegistryLookupProbe
  alias Zaq.Repo
  alias Zaq.TestSupport.ResourceLifecyclePeer
  alias Zaq.TestSupport.WorkflowControlPeer

  test "registry owner dies while selection is in progress" do
    {:ok, peer, _node} =
      :peer.start_link(%{
        connection: :standard_io,
        args: Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
      })

    try do
      assert {:ok, :ok} = :peer.call(peer, Zaq.RegistryLookupProbe, :run, [], 15_000)
    after
      :peer.stop(peer)
    end
  end

  test "a real peer probe finds only the exact attempt and never targets another Engine on disconnect" do
    cookie = Ecto.UUID.generate() |> String.to_charlist()
    {engine, engine_node} = start_peer(cookie)
    {other, other_node} = start_peer(cookie)
    {caller, _caller_node} = start_peer(cookie)

    assert :ok = :peer.call(engine, WorkflowControlPeer, :start, [Zaq.Repo.config()])
    assert :ok = :peer.call(other, ResourceLifecyclePeer, :start_engine, [])
    assert :ok = :peer.call(caller, ResourceLifecyclePeer, :start_agent, [engine_node], 15_000)
    assert true = :peer.call(caller, Node, :connect, [other_node])

    {run, operator_id, owner} = :peer.call(engine, WorkflowControlPeer, :start_blocked_run, [])
    run_id = run.id
    attempt = run.execution_attempt
    other_attempt = Ecto.UUID.generate()
    :peer.call(other, RegistryLookupProbe, :register_workflow_driver, [run_id, other_attempt])

    probe =
      Event.new(%{action: "run.locate_owner", run_id: run_id, attempt: attempt}, :engine,
        opts: [action: :workflow, confidential: true]
      )

    assert {:ok, responses} = :peer.call(caller, NodeRouter, :dispatch_all, [probe])

    assert Enum.sort(Enum.map(responses, & &1.response)) ==
             [{:error, :execution_unavailable}, {:ok, engine_node}]

    targeted = put_in(probe.next_hop.target_node, engine_node)

    assert %{response: {:ok, ^engine_node}} =
             :peer.call(caller, NodeRouter, :dispatch, [targeted])

    stale = put_in(targeted.request.attempt, other_attempt)

    assert %{response: {:error, :execution_unavailable}} =
             :peer.call(caller, NodeRouter, :dispatch, [stale])

    assert true = :peer.call(caller, Node, :disconnect, [engine_node])

    assert %{response: {:error, {:service_unavailable, :engine}}} =
             :peer.call(caller, NodeRouter, :dispatch, [targeted])

    assert :peer.call(engine, Process, :alive?, [owner])

    cancel =
      Event.new(%{action: "run.cancel", run_id: run_id}, :engine,
        actor: %{person: %{id: operator_id}},
        target_node: engine_node,
        opts: [action: :workflow, confidential: true, expected_workflow_attempt: attempt]
      )

    assert %{response: {:error, {:service_unavailable, :engine}}} =
             :peer.call(caller, NodeRouter, :dispatch, [cancel])

    assert %{status: "running", execution_attempt: ^attempt} =
             :peer.call(engine, Workflows, :get_run!, [run_id])

    assert true = :peer.call(caller, Node, :connect, [engine_node])

    assert %{response: {:ok, ^engine_node}} =
             :peer.call(caller, NodeRouter, :dispatch, [targeted])

    stale_cancel = put_in(cancel.opts[:expected_workflow_attempt], other_attempt)

    assert %{response: {:error, :stale_workflow_attempt}} =
             :peer.call(caller, NodeRouter, :dispatch, [stale_cancel])

    assert %{response: {:ok, %{status: "cancelled"}}} =
             :peer.call(caller, NodeRouter, :dispatch, [cancel])

    assert :ok = :peer.call(engine, WorkflowControlPeer, :await_driver_exit, [owner])

    assert %{status: "cancelled"} =
             :peer.call(engine, Workflows, :get_run!, [run_id])

    assert [%{status: "cancelled"}] = :peer.call(engine, Workflows, :list_step_runs, [run_id])
  end

  test "real remote ephemeral controls act only on their owner and expire after owner loss" do
    relay_actor =
      Sandbox.unboxed_run(Repo, &WorkflowControlPeer.create_operator/0)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        {:ok, _deleted} = People.delete_person(relay_actor)
      end)
    end)

    cookie = Ecto.UUID.generate() |> String.to_charlist()
    owner_name = :peer.random_name()
    {owner, owner_node} = start_peer(cookie, owner_name)
    {relay, _relay_node} = start_peer(cookie)
    boot_engine(owner)
    assert :ok = :peer.call(relay, WorkflowControlPeer, :start, [Zaq.Repo.config()])
    assert true = :peer.call(relay, Node, :connect, [owner_node])

    {other_run, relay_operator, _other_driver} =
      :peer.call(relay, WorkflowControlPeer, :start_blocked_run, [])

    {review, blocked, operator, outsider} =
      :peer.call(owner, WorkflowControlPeer, :create_ephemeral_fixtures, [])

    assert_remote_reviews(owner, relay, review, operator, outsider)
    assert_remote_cancellation(owner, relay, blocked, operator)

    assert {:ok, _grant} =
             :peer.call(owner, Zaq.Permissions, :grant, [
               review,
               %{person_id: relay_actor.id, access_rights: ["run"]}
             ])

    {forwarded, approval} = start_ephemeral_review(owner, review)

    assert {:ok, %{status: "completed"}} =
             dispatch(relay, forwarded, relay_actor.id, %{
               action: "run.approve",
               approval_id: approval.id
             })

    {waiting, approval} = start_ephemeral_review(owner, review)
    request = %{action: "run.approve", approval_id: approval.id}
    audit = :peer.call(owner, History, :list, [waiting.id, review.id])
    assert %{changes: [%{"kind" => "run", "status" => "waiting"}]} = List.last(audit)

    assert true = :peer.call(relay, Node, :disconnect, [owner_node])
    assert {:error, :execution_unavailable} = dispatch(relay, waiting, relay_operator, request)
    assert %{id: approval_id} = :peer.call(owner, Workflows, :get_pending_approval, [waiting])
    assert approval_id == approval.id

    assert true = :peer.call(relay, Node, :connect, [owner_node])
    assert {:ok, %{status: "completed"}} = dispatch(relay, waiting, operator, request, owner_node)

    {lost, approval} = start_ephemeral_review(owner, review)
    request = %{action: "run.approve", approval_id: approval.id}
    audit = :peer.call(owner, History, :list, [lost.id, review.id])

    assert :ok =
             :peer.call(owner, Supervisor, :terminate_child, [Zaq.Supervisor, EngineSupervisor])

    assert {:error, :execution_unavailable} = dispatch(relay, lost, relay_operator, request)

    assert {:ok, _engine} =
             :peer.call(owner, Supervisor, :restart_child, [Zaq.Supervisor, EngineSupervisor])

    assert {:error, :execution_expired} = dispatch(relay, lost, operator, request, owner_node)
    assert {:ok, ^audit} = dispatch_audit(relay, lost, operator, owner_node)

    assert :ok =
             :peer.call(owner, RunRecoveryWorker, :perform, [
               %Oban.Job{args: %{"run_id" => lost.id}}
             ])

    assert nil == :peer.call(owner, Workflows, :get_run, [lost.id])
    assert {:ok, ^audit} = dispatch_audit(relay, lost, operator, owner_node)

    {lost, approval} = start_ephemeral_review(owner, review)
    request = %{action: "run.approve", approval_id: approval.id}
    assert :ok = :peer.stop(owner)
    assert {:error, :execution_unavailable} = dispatch(relay, lost, relay_operator, request)

    {replacement, ^owner_node} = start_peer(cookie, owner_name)
    boot_engine(replacement)
    assert true = :peer.call(relay, Node, :connect, [owner_node])
    replacement_operator = :peer.call(replacement, WorkflowControlPeer, :create_operator, [])

    assert {:error, :execution_expired} =
             dispatch(relay, lost, replacement_operator.id, request, owner_node)

    assert %{status: "running", execution_attempt: attempt} =
             :peer.call(relay, Workflows, :get_run!, [other_run.id])

    assert attempt == other_run.execution_attempt
    assert {:ok, %{status: "cancelled"}} = :peer.call(relay, Workflows, :cancel_run, [other_run])
  end

  test "a persisted run does not claim or execute when the watcher cannot start" do
    cookie = Ecto.UUID.generate() |> String.to_charlist()
    {engine, _node} = start_peer(cookie)

    assert :ok =
             :peer.call(engine, WorkflowControlPeer, :start, [
               Zaq.Repo.config(),
               [max_children: 0]
             ])

    {review, _blocked, _operator, _outsider} =
      :peer.call(engine, WorkflowControlPeer, :create_ephemeral_fixtures, [])

    assert {:ok, run} =
             :peer.call(engine, Workflows, :create_run, [review, Event.new(nil, :engine)])

    assert {:error, :max_children} = :peer.call(engine, Workflows, :start_run, [run])

    assert %{status: "pending", execution_attempt: nil} =
             :peer.call(engine, Workflows, :get_run!, [run.id])

    assert [] == :peer.call(engine, Workflows, :list_step_runs, [run.id])
  end

  defp assert_remote_reviews(owner, relay, workflow, operator, outsider) do
    for {action, status, downstream_count} <- [
          {"run.approve", "completed", 1},
          {"run.reject", "failed", 0}
        ] do
      {waiting, approval} = start_ephemeral_review(owner, workflow)
      owner_node = elem(waiting.execution_reference, 0)
      request = %{action: action, approval_id: approval.id}

      assert {:error, :unauthorized} = dispatch(relay, waiting, outsider, request, owner_node)
      assert {:ok, %{status: ^status}} = dispatch(relay, waiting, operator, request, owner_node)

      assert {:error, :execution_expired} =
               dispatch(relay, waiting, operator, request, owner_node)

      assert {:ok, audit} = dispatch_audit(relay, waiting, operator, owner_node)

      delivered =
        for %{changes: changes} <- audit,
            %{"kind" => "step", "step_name" => "deliver", "status" => "completed"} <- changes,
            do: :delivered

      assert length(delivered) == downstream_count

      assert Enum.any?(
               List.last(audit).changes,
               &match?(%{"kind" => "run", "status" => ^status}, &1)
             )
    end
  end

  defp assert_remote_cancellation(owner, relay, workflow, operator) do
    {run, worker} =
      :peer.call(owner, WorkflowControlPeer, :start_ephemeral_blocked_run, [workflow])

    owner_node = elem(run.execution_reference, 0)

    assert [{owner_pid, _}] =
             :peer.call(owner, Registry, :lookup, [
               Workflows.RunRegistry,
               {:ephemeral, run.execution_reference}
             ])

    request = %{action: "run.cancel"}
    assert {:ok, %{status: "cancelled"}} = dispatch(relay, run, operator, request, owner_node)
    assert :ok = :peer.call(owner, WorkflowControlPeer, :await_driver_exit, [worker])
    assert :ok = :peer.call(owner, WorkflowControlPeer, :await_driver_exit, [owner_pid])
    assert {:error, :execution_expired} = dispatch(relay, run, operator, request, owner_node)
  end

  defp start_ephemeral_review(owner, workflow) do
    assert {:ok, %{status: "waiting"} = run} =
             :peer.call(owner, Workflows, :create_and_start_run, [
               workflow,
               Event.new(%{}, :engine),
               %{},
               [mode: :ephemeral, audit_destination: :database]
             ])

    assert %{status: "pending"} =
             approval =
             :peer.call(owner, Workflows, :get_pending_approval, [run])

    {run, approval}
  end

  defp dispatch(relay, run, actor, request, target \\ nil) do
    route(relay, Map.put(request, :execution_reference, run.execution_reference), actor, target)
  end

  defp dispatch_audit(relay, run, actor, target) do
    route(relay, %{action: "run.audit", run_id: run.id}, actor, target)
  end

  defp route(relay, request, actor, target) do
    event =
      Event.new(request, :engine,
        actor: %{person: %{id: actor}},
        target_node: target,
        opts: [action: :workflow, confidential: true]
      )

    :peer.call(relay, NodeRouter, :dispatch, [event]).response
  end

  defp boot_engine(peer) do
    assert :ok =
             :peer.call(
               peer,
               WorkflowControlPeer,
               :start_full_engine,
               [Zaq.Repo.config()],
               15_000
             )
  end

  defp start_peer(cookie, name \\ :peer.random_name()) do
    paths = Enum.flat_map(:code.get_path(), &[~c"-pa", &1])

    {:ok, peer, name} =
      :peer.start_link(%{
        name: name,
        host: ~c"127.0.0.1",
        longnames: true,
        connection: :standard_io,
        args: [
          ~c"+S",
          ~c"2:2",
          ~c"-setcookie",
          cookie,
          ~c"-kernel",
          ~c"connect_all",
          ~c"false" | paths
        ]
      })

    Process.unlink(peer)
    on_exit(fn -> if Process.alive?(peer), do: :peer.stop(peer) end)
    {peer, name}
  end
end
