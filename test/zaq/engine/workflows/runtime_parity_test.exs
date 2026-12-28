defmodule Zaq.Engine.Workflows.RuntimeParityTest do
  use ExUnit.Case, async: true, group: :workflow_peers

  import Ecto.Query
  import Zaq.TestSupport.EngineRuntimeCase

  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.Audit.History
  alias Zaq.Engine.Workflows.Step.Run, as: StepRun
  alias Zaq.Engine.Workflows.StepApproval
  alias Zaq.Engine.Workflows.WorkflowRun
  alias Zaq.Event
  alias Zaq.Repo
  alias Zaq.TestSupport.WorkflowRuntimePeer

  @moduletag timeout: 60_000

  setup_all do
    setup_runtime([Workflows])
  end

  setup %{peer: peer, observer: observer} do
    Repo.put_dynamic_repo(observer)
    {:ok, workflow} = remote(peer, WorkflowRuntimePeer, :create_workflow)
    %{workflow: workflow, event: Event.new(%{}, :engine)}
  end

  for mode <- [:persisted, :ephemeral], destination <- [:database, :none] do
    @mode mode
    @destination destination

    test "#{mode} with #{destination} audit returns output and commits only its configured state",
         %{peer: peer, workflow: workflow, event: event} do
      assert {:ok, %{"value" => "done"}} = invoke(peer, workflow, event, @mode, @destination)

      assert_execution_storage(workflow.id, @mode, @destination)
      assert_audit_storage(workflow.id, @mode, @destination)
    end
  end

  for mode <- [:persisted, :ephemeral] do
    @mode mode

    test "#{mode} deadline settles and stops the running Action", %{peer: peer} do
      remote(peer, WorkflowRuntimePeer, :deadline, [@mode])
    end

    test "#{mode} concurrent cancellations have one winner", %{peer: peer} do
      remote(peer, WorkflowRuntimePeer, :concurrent_controls, [@mode])
    end

    test "#{mode} concurrent approval accepts one decision and resumes once", %{peer: peer} do
      remote(peer, WorkflowRuntimePeer, :concurrent_approvals, [@mode])
    end
  end

  test "an unexpected driver termination interrupts the run and leaves the caller alive", %{
    peer: peer
  } do
    remote(peer, WorkflowRuntimePeer, :unexpected_driver_termination)
  end

  test "losing the synchronous caller stops and interrupts an active attempt", %{peer: peer} do
    remote(peer, WorkflowRuntimePeer, :caller_termination)
  end

  test "a deadline stops a blocked step and returns only after durable settlement", %{peer: peer} do
    remote(peer, WorkflowRuntimePeer, :durable_deadline)
  end

  test "async execution keeps its budget after the caller gets an acknowledgement", %{peer: peer} do
    remote(peer, WorkflowRuntimePeer, :async_deadline)
  end

  test "a combined call uses the deadline for the run it creates", %{peer: peer} do
    {workflow_id, pending_id} = remote(peer, WorkflowRuntimePeer, :combined_deadline)

    assert [%{status: "failed", log_summary: %{"reason" => "execution_timeout"}}] =
             Enum.reject(Workflows.list_runs(workflow_id), &(&1.id == pending_id))

    assert Workflows.get_run!(pending_id).status == "pending"
  end

  test "an expired combined invocation settles the inserted run before any step starts", %{
    peer: peer
  } do
    run_id = remote(peer, WorkflowRuntimePeer, :deadline_before_claim)

    assert %{status: "failed", execution_attempt: nil} = Workflows.get_run!(run_id)
    assert Workflows.list_step_runs(run_id) == []
  end

  test "a stopped durable attempt cannot write while a resumed attempt is running", %{peer: peer} do
    remote(peer, WorkflowRuntimePeer, :stale_claim)
  end

  test "a completion notification is observable after its run and step commits", %{
    peer: peer,
    workflow: workflow
  } do
    remote(peer, WorkflowRuntimePeer, :completion_notification, [workflow])
  end

  test "Engine restart expires ephemeral review but preserves durable review", %{peer: peer} do
    remote(peer, WorkflowRuntimePeer, :restart)
  end

  test "recovery interrupts an unclaimed durable run but preserves a fenced claim", %{peer: peer} do
    remote(peer, WorkflowRuntimePeer, :recover_abandoned_runs)
  end

  test "an edit queued behind a workflow lock cannot save a stale definition", %{
    peer: peer,
    workflow: workflow
  } do
    assert {:ok, edit} =
             Repo.transact(fn ->
               assert {:ok, %{locked: true}} = Workflows.lock_workflow(workflow)

               edit =
                 Task.async(fn ->
                   remote(peer, Workflows, :update_workflow, [workflow, %{name: "Stale edit"}])
                 end)

               await_blocked_writer()
               {:ok, edit}
             end)

    assert {:error, :workflow_locked} = Task.await(edit, 10_000)
    assert %{locked: true, name: name} = Workflows.get_workflow!(workflow.id)
    assert name == workflow.name
  end

  test "deleting a workflow preserves a trigger that gained a different workflow", %{
    peer: peer,
    workflow: workflow
  } do
    {:ok, other} = remote(peer, WorkflowRuntimePeer, :create_workflow)

    {:ok, trigger} =
      remote(peer, Workflows, :create_trigger, [
        %{trigger_type: "event", event_name: "test.runtime.#{Ecto.UUID.generate()}"}
      ])

    assert {:ok, _link} =
             remote(peer, Workflows, :assign_workflow_to_trigger, [trigger, workflow])

    assert {:ok, deletion} =
             Repo.transact(fn ->
               Repo.query!("SELECT id FROM triggers WHERE id = $1 FOR NO KEY UPDATE", [
                 Ecto.UUID.dump!(trigger.id)
               ])

               deletion =
                 Task.async(fn -> remote(peer, Workflows, :delete_workflow, [workflow]) end)

               await_blocked_writer()

               assert {:ok, _link} = Workflows.assign_workflow_to_trigger(trigger, other)
               {:ok, deletion}
             end)

    assert {:ok, _deleted} = Task.await(deletion, 10_000)
    assert [%{id: id}] = Workflows.list_triggers_for_workflow(other.id)
    assert id == trigger.id
  end

  test "a retryable audit write commits one ordered history", %{
    peer: peer,
    event: event
  } do
    {:ok, workflow} = remote(peer, WorkflowRuntimePeer, :create_counted_workflow)
    Repo.query!("CREATE TABLE runtime_action_calls (id bigserial PRIMARY KEY)")
    Repo.query!("CREATE SEQUENCE runtime_audit_attempt")

    try do
      Repo.query!("""
      CREATE FUNCTION retry_runtime_audit_write() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN
        IF NEW.workflow_id = '#{workflow.id}'::uuid
           AND NEW.changes[1]->>'kind' = 'run'
           AND NEW.changes[1]->>'status' = 'completed' THEN
          IF nextval('runtime_audit_attempt') = 1 THEN
            RAISE EXCEPTION 'fixture retries terminal audit write' USING ERRCODE = '40001';
          END IF;
        END IF;
        RETURN NEW;
      END
      $$
      """)

      Repo.query!("""
      CREATE TRIGGER retry_runtime_audit_write BEFORE INSERT ON workflow_audit_entries
      FOR EACH ROW EXECUTE FUNCTION retry_runtime_audit_write()
      """)

      assert {:ok, %{"value" => "done"}} = invoke(peer, workflow, event, :ephemeral, :database)
      assert %{rows: [[2]]} = Repo.query!("SELECT last_value FROM runtime_audit_attempt")
      assert %{rows: [[1]]} = Repo.query!("SELECT count(*) FROM runtime_action_calls")
      assert_audit_storage(workflow.id, :ephemeral, :database)
    after
      Repo.query!("DROP TRIGGER IF EXISTS retry_runtime_audit_write ON workflow_audit_entries")
      Repo.query!("DROP FUNCTION IF EXISTS retry_runtime_audit_write()")
      Repo.query!("DROP SEQUENCE runtime_audit_attempt")
      Repo.query!("DROP TABLE runtime_action_calls")
    end
  end

  test "failure to commit required terminal audit reaches the caller", %{
    peer: peer,
    workflow: workflow,
    event: event
  } do
    Repo.query!("""
    ALTER TABLE workflow_audit_entries ADD CONSTRAINT reject_runtime_terminal_audit
    CHECK (workflow_id <> '#{workflow.id}'::uuid OR changes[1]->>'status' <> 'completed')
    """)

    try do
      assert {:error, :audit_delivery_failed} =
               invoke(peer, workflow, event, :ephemeral, :database)

      assert ["pending", "running"] = audit_statuses(workflow.id, "run")
    after
      Repo.query!(
        "ALTER TABLE workflow_audit_entries DROP CONSTRAINT reject_runtime_terminal_audit"
      )
    end
  end

  defp invoke(peer, workflow, event, mode, destination) do
    opts = [mode: mode, audit_destination: destination, return: :output, timeout_ms: 30_000]
    remote(peer, Workflows, :create_and_start_run, [workflow, event, %{}, opts])
  end

  defp assert_execution_storage(workflow_id, :persisted, destination) do
    assert [%{id: run_id, status: "completed"}] = Workflows.list_runs(workflow_id)
    assert [%{status: "completed", logs: logs}] = Workflows.list_step_runs(run_id)
    assert logs != [] == (destination == :database)
  end

  defp assert_execution_storage(workflow_id, :ephemeral, _destination) do
    assert [] == Workflows.list_runs(workflow_id)
  end

  defp assert_audit_storage(workflow_id, :ephemeral, :database) do
    assert [run_id] =
             Repo.all(
               from entry in History,
                 where: entry.workflow_id == ^workflow_id,
                 distinct: true,
                 select: entry.run_id
             )

    entries = History.list(run_id, workflow_id)
    assert Enum.map(entries, & &1.sequence) == Enum.to_list(1..length(entries))
    assert ["pending", "running", "completed"] == audit_statuses(workflow_id, "run")
    assert ["running", "completed"] == audit_statuses(workflow_id, "step")
    refute Repo.get(WorkflowRun, run_id)
    refute Repo.exists?(from step in StepRun, where: step.workflow_run_id == ^run_id)
    refute Repo.exists?(from approval in StepApproval, where: approval.workflow_run_id == ^run_id)
  end

  defp assert_audit_storage(workflow_id, _mode, _destination) do
    refute Repo.exists?(from entry in History, where: entry.workflow_id == ^workflow_id)
  end

  defp audit_statuses(workflow_id, kind) do
    changes =
      Repo.all(
        from entry in History,
          where: entry.workflow_id == ^workflow_id,
          order_by: entry.sequence,
          select: entry.changes
      )

    for %{"kind" => ^kind, "status" => status} <- List.flatten(changes), do: status
  end

  defp await_blocked_writer do
    await_blocked_writer(System.monotonic_time(:millisecond) + 5_000)
  end

  defp await_blocked_writer(deadline) do
    Repo.query!("SELECT pg_stat_clear_snapshot()")

    case Repo.query!("""
         SELECT EXISTS (
           SELECT 1 FROM pg_stat_activity
           WHERE datname = current_database()
             AND pg_backend_pid() = ANY(pg_blocking_pids(pid))
         )
         """) do
      %{rows: [[true]]} ->
        :ok

      %{rows: [[false]]} ->
        assert System.monotonic_time(:millisecond) < deadline,
               "peer writer did not reach the database lock"

        Process.sleep(10)
        await_blocked_writer(deadline)
    end
  end
end
