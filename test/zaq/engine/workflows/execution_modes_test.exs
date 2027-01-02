defmodule Zaq.Engine.Workflows.ExecutionModesTest do
  use Zaq.DataCase, async: false
  use ExUnitProperties

  import Zaq.TestSupport.WorkflowAuditParity
  import Zaq.TestSupport.WorkflowExecutionFixtures, only: [replay_workflow: 1]

  alias Runic.Workflow, as: Dag
  alias Zaq.Accounts.People
  alias Zaq.Agent.Tools.Workflow.Batch
  alias Zaq.Agent.Tools.Workflow.Increment
  alias Zaq.Agent.Tools.Workflow.Iterate
  alias Zaq.Engine.Api
  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.DatabaseState
  alias Zaq.Engine.Workflows.EphemeralRun
  alias Zaq.Engine.Workflows.Execution
  alias Zaq.Engine.Workflows.ExecutionStore
  alias Zaq.Engine.Workflows.PersistedDriver
  alias Zaq.Engine.Workflows.RunRecoveryWorker
  alias Zaq.Engine.Workflows.Steps.HumanInTheLoop
  alias Zaq.Engine.Workflows.Test.ErrorAction
  alias Zaq.Engine.Workflows.Test.OkAction
  alias Zaq.Event
  alias Zaq.Permissions
  alias Zaq.TestSupport.WorkflowExecutionFixtures.BlockingAction
  alias Zaq.TestSupport.WorkflowReview

  setup do
    stub(Zaq.NodeRouterMock, :dispatch, fn event -> event end)

    {:ok, workflow} =
      Workflows.create_workflow(%{
        name: "Run the same definition",
        status: "draft",
        nodes: [%{name: "finish", type: "action", module: inspect(OkAction), index: 0}],
        edges: []
      })

    event = %Zaq.Event{
      request: nil,
      next_hop: nil,
      trace_id: Ecto.UUID.generate(),
      assigns: %{input: %{}}
    }

    %{workflow: workflow, event: event}
  end

  test "a split invocation retains its default persisted history across reload", %{
    workflow: workflow,
    event: event
  } do
    assert {:ok, pending} = Workflows.create_run(workflow, event)
    assert [%{id: run_id, status: "pending"}] = Workflows.list_runs(workflow.id)
    assert pending.id == run_id

    assert {:ok, %{id: ^run_id, status: "completed"}} =
             run_id |> Workflows.get_run!() |> Workflows.start_run()

    assert %{
             status: "completed",
             steps: [%{step_name: "finish", status: "completed", results: %{"value" => "done"}}]
           } = Workflows.get_run_trace(run_id)
  end

  test "persisted single-attempt starts keep the first claim and leave other forks independent",
       %{workflow: workflow, event: event} do
    assert {:ok, run} = Workflows.create_run(workflow, event)
    assert {:ok, execution} = Execution.resolve(run.id)
    attrs = %{step_name: "write[0]", step_index: 0, status: "running", single_attempt: true}

    assert {:ok, first} = ExecutionStore.start_step(execution.store, attrs)
    assert {:error, :outcome_unknown} = ExecutionStore.start_step(execution.store, attrs)
    assert [^first] = ExecutionStore.steps(execution.store)
    assert {:ok, _} = ExecutionStore.start_step(execution.store, %{attrs | step_name: "write[1]"})
  end

  test "a Runic cycle in a task records the same validated step outcome", %{
    workflow: workflow,
    event: event
  } do
    assert {:ok, regular} = Workflows.create_and_start_run(workflow, event)
    assert {:ok, manual} = Workflows.create_run(workflow, event)
    assert {:ok, manual} = DatabaseState.claim(manual, manual.prepared_dag_attempt)
    dag = manual.prepared_dag

    input = %{__cascade__: %{start: %{}}}
    reacted = Task.async(fn -> Dag.react(dag, input, []) end) |> Task.await()

    refute Dag.is_runnable?(reacted)
    assert [%{status: status, results: results}] = Workflows.list_step_runs(regular.id)
    assert [%{status: ^status, results: ^results}] = Workflows.list_step_runs(manual.id)
  end

  test "an ephemeral invocation completes without inserting a workflow run or step", %{
    workflow: workflow,
    event: event
  } do
    assert {:ok, run} = Workflows.create_run(workflow, event, %{}, mode: :ephemeral)
    assert run.status == "pending"
    assert Workflows.get_run(run.id) == nil

    assert {:ok, %{id: run_id, status: "completed", log_summary: %{step_count: 1}}} =
             Workflows.start_run(run)

    assert run.id == run_id
    assert Workflows.get_run(run_id) == nil
    assert Workflows.list_step_runs(run_id) == []
  end

  test "a persisted run can opt out of diagnostic logs without losing replay state", %{
    workflow: workflow,
    event: event
  } do
    assert {:ok, pending} = Workflows.create_run(workflow, event, %{}, audit_destination: :none)
    run = Workflows.get_run!(pending.id)
    assert run.audit_destination == "none"

    assert {:error, :audit_destination_conflict} =
             Workflows.start_run(run, audit_destination: :database)

    assert {:ok, %{status: "completed"}} = Workflows.start_run(run)
    assert [%{logs: [], results: %{"value" => "done"}}] = Workflows.list_step_runs(run.id)
  end

  test "an invalid mode or a late mode change cannot insert or convert a run", %{
    workflow: workflow,
    event: event
  } do
    assert {:error, {:invalid_execution_mode, :invalid}} =
             Workflows.create_run(workflow, event, %{}, mode: :invalid)

    assert Workflows.list_runs(workflow.id) == []
    assert {:ok, run} = Workflows.create_run(workflow, event, %{}, mode: :persisted)
    assert {:error, :execution_mode_conflict} = Workflows.start_run(run, mode: :ephemeral)
    assert Workflows.get_run!(run.id).status == "pending"
  end

  test "an ephemeral review retains its state after the first caller returns", %{event: event} do
    workflow = review_workflow()

    assert {:ok, %{status: "waiting"} = waiting} =
             Workflows.create_and_start_run(workflow, event, %{}, mode: :ephemeral)

    assert Workflows.get_run(waiting.id) == nil
    assert %{status: "pending"} = approval = Workflows.get_pending_approval(waiting)

    assert {:ok, %{status: "completed", log_summary: %{step_count: 2}}} =
             WorkflowReview.decide(waiting, approval, {:approve, %{}}, "reviewer")

    assert {:error, :execution_expired} =
             EphemeralRun.call(waiting.execution_reference, :snapshot)

    assert Workflows.list_step_runs(waiting.id) == []
  end

  test "resolution reloads run state and distinguishes a stale owner from a missing row", %{
    workflow: workflow,
    event: event
  } do
    {:ok, persisted} = Workflows.create_run(workflow, event)
    persisted_id = persisted.id
    assert {:ok, _} = Workflows.cancel_run(persisted)
    assert {:ok, %{run: %{id: ^persisted_id, status: "cancelled"}}} = Execution.resolve(persisted)
    assert {:error, :run_not_found} = Execution.resolve(Ecto.UUID.generate())

    {:ok, ephemeral} = Workflows.create_run(workflow, event, %{}, mode: :ephemeral)
    {owner_node, id, _incarnation} = reference = ephemeral.execution_reference
    assert {:ok, %{run: %{id: ^id, status: "pending"}}} = Execution.resolve(reference)

    assert {:error, :execution_expired} =
             Execution.resolve({owner_node, id, Ecto.UUID.generate()})

    assert {:error, :run_not_found} = Execution.resolve(id)
    assert {:ok, _} = Workflows.cancel_run(reference)
    assert {:error, :execution_expired} = Execution.resolve(ephemeral)
  end

  test "Engine supervises ephemeral owners as temporary children", %{
    event: event
  } do
    supervisor = Process.whereis(EphemeralRun.Supervisor)

    assert {EphemeralRun.Supervisor, ^supervisor, :supervisor, _} =
             List.keyfind(Supervisor.which_children(Zaq.Engine.Supervisor), supervisor, 1)

    event = %{event | assigns: %{input: %{caller: self()}}}
    {:ok, run} = Workflows.create_run(blocking_workflow(), event, %{}, mode: :ephemeral)
    assert :ok = Workflows.start_run_async(run)
    assert_receive {:step_started, worker}, 1_000
    worker_monitor = Process.monitor(worker)

    [{owner, _}] =
      Registry.lookup(Workflows.RunRegistry, {:ephemeral, run.execution_reference})

    monitor = Process.monitor(owner)
    assert :ok = DynamicSupervisor.terminate_child(supervisor, owner)
    assert_receive {:DOWN, ^monitor, :process, ^owner, :shutdown}
    assert_receive {:DOWN, ^worker_monitor, :process, ^worker, _reason}, 1_000
    assert {:error, :execution_expired} = EphemeralRun.call(run.execution_reference, :snapshot)
  end

  test "a stopped durable attempt cannot write after a resume claims the run", %{event: event} do
    caller = self() |> :erlang.pid_to_list() |> List.to_string()
    event = %{event | assigns: %{input: %{caller: caller}}}
    {:ok, run} = Workflows.create_run(blocking_workflow(), event)
    assert :ok = Workflows.start_run_async(run)
    assert_receive {:step_started, _worker}, 1_000
    first = Workflows.get_run!(run.id)
    assert is_binary(first.execution_attempt)
    assert {:error, {:invalid_run_status, "running"}} = Workflows.start_run(run)

    [{driver, _}] = Registry.lookup(Workflows.RunRegistry, run.id)
    monitor = Process.monitor(driver)
    assert {:ok, paused} = Workflows.pause_run(first)
    assert_receive {:DOWN, ^monitor, :process, ^driver, :killed}, 1_000
    resumed_task = Task.async(fn -> Workflows.resume_run(paused) end)
    assert_receive {:step_started, resumed_worker}, 1_000
    resumed = Workflows.get_run!(run.id)
    refute resumed.execution_attempt == first.execution_attempt

    stale = %DatabaseState{run_id: run.id, attempt: first.execution_attempt}

    assert catch_throw(ExecutionStore.update_run(stale, first, %{status: "failed"})) ==
             :stale_workflow_attempt

    assert {:ok, %{status: "running"}} = Workflows.interrupt_run(first, recovery: true)
    send(resumed_worker, :finish)
    assert {:ok, %{status: "completed"}} = Task.await(resumed_task)
  end

  test "resuming with the original prepared graph never reclaims its old attempt", %{event: event} do
    caller = self() |> :erlang.pid_to_list() |> List.to_string()
    event = %{event | assigns: %{input: %{caller: caller}}}
    {:ok, run} = Workflows.create_run(blocking_workflow(), event)
    assert :ok = Workflows.start_run_async(run)
    assert_receive {:step_started, _worker}, 1_000
    first = Workflows.get_run!(run.id)

    [{driver, _}] = Registry.lookup(Workflows.RunRegistry, run.id)
    monitor = Process.monitor(driver)
    assert {:ok, paused} = Workflows.pause_run(first)
    assert_receive {:DOWN, ^monitor, :process, ^driver, :killed}, 1_000
    assert is_nil(paused.execution_attempt)

    resumed_task = Task.async(fn -> Workflows.resume_run(run) end)
    assert_receive {:step_started, worker}, 1_000
    resumed = Workflows.get_run!(run.id)
    refute resumed.execution_attempt == first.execution_attempt

    for attempt <- [nil, first.execution_attempt] do
      store = %DatabaseState{run_id: run.id, attempt: attempt}

      assert catch_throw(ExecutionStore.update_run(store, resumed, %{status: "failed"})) ==
               :stale_workflow_attempt
    end

    send(worker, :finish)
    assert {:ok, %{status: "completed"}} = Task.await(resumed_task)
  end

  test "an unreachable execution is routed once to its exact Engine node", %{
    workflow: workflow,
    event: event
  } do
    {:ok, person} =
      People.create_person(%{full_name: "Remote reviewer", email: "remote-review@example.com"})

    assert {:ok, _grant} =
             Permissions.grant(workflow, %{person_id: person.id, access_rights: ["run"]})

    {:ok, run} = Workflows.create_run(workflow, event, %{}, mode: :ephemeral)
    reference = {:workflow_owner@other_host, run.id, elem(run.execution_reference, 2)}

    expect(Zaq.NodeRouterMock, :dispatch, fn routed ->
      assert routed.next_hop.target_node == "workflow_owner@other_host"
      assert routed.opts[:confidential]
      assert routed.request.execution_reference == reference
      %{routed | response: {:error, {:service_unavailable, :engine}}}
    end)

    request = %{action: "run.cancel", execution_reference: reference}

    event =
      Event.new(request, :engine,
        actor: %{person: %{id: person.id}},
        opts: [confidential: true, action: :workflow]
      )

    received = %{event | next_hop: nil, hops: [event.next_hop]}

    assert %{response: {:error, :execution_unavailable}} =
             Api.handle_event(received, :workflow, nil)

    assert {:ok, %{status: "pending"}} = EphemeralRun.call(run.execution_reference, :snapshot)
    assert {:ok, _} = Workflows.cancel_run(run)
  end

  test "a durable control discovers its attempt and rejects a stale forwarded command", %{
    workflow: workflow,
    event: source
  } do
    {:ok, person} =
      People.create_person(%{full_name: "Operator", email: "durable-control@example.com"})

    assert {:ok, _grant} =
             Permissions.grant(workflow, %{person_id: person.id, access_rights: ["run"]})

    {:ok, prepared} = Workflows.create_run(workflow, source)
    {:ok, run} = DatabaseState.claim(prepared, prepared.prepared_dag_attempt)
    attempt = run.execution_attempt

    expect(Zaq.NodeRouterMock, :dispatch_all, fn probe ->
      assert probe.opts[:confidential]
      assert %{action: "run.locate_owner", run_id: id, attempt: ^attempt} = probe.request
      assert id == run.id
      {:ok, [%{probe | response: {:ok, :durable_owner@other_host}}]}
    end)

    expect(Zaq.NodeRouterMock, :dispatch, fn routed ->
      assert routed.next_hop.target_node == "durable_owner@other_host"
      assert routed.opts[:expected_workflow_attempt] == attempt

      stale = %{
        routed
        | opts: Keyword.put(routed.opts, :expected_workflow_attempt, Ecto.UUID.generate())
      }

      Api.handle_event(stale, :workflow, nil)
    end)

    control =
      Event.new(%{action: "run.cancel", execution_reference: run.id}, :engine,
        actor: %{person: %{id: person.id}},
        opts: [confidential: true, action: :workflow]
      )

    assert %{response: {:error, :stale_workflow_attempt}} =
             Api.handle_event(control, :workflow, nil)

    assert %{status: "running", execution_attempt: ^attempt} = Workflows.get_run!(run.id)
  end

  test "an unreachable claimed run is not cancelled, recovered or reclaimed", %{
    workflow: workflow,
    event: source
  } do
    {:ok, person} =
      People.create_person(%{full_name: "Operator", email: "disconnected-owner@example.com"})

    assert {:ok, _grant} =
             Permissions.grant(workflow, %{person_id: person.id, access_rights: ["run"]})

    {:ok, prepared} = Workflows.create_run(workflow, source)
    {:ok, run} = DatabaseState.claim(prepared, prepared.prepared_dag_attempt)
    attempt = run.execution_attempt

    expect(Zaq.NodeRouterMock, :dispatch_all, fn probe ->
      assert %{action: "run.locate_owner", run_id: id, attempt: ^attempt} = probe.request
      assert id == run.id
      {:error, {:service_unavailable, :engine}}
    end)

    control =
      Event.new(%{action: "run.cancel", execution_reference: run.id}, :engine,
        actor: %{person: %{id: person.id}},
        opts: [confidential: true, action: :workflow]
      )

    assert %{response: {:error, :execution_unavailable}} =
             Api.handle_event(control, :workflow, nil)

    assert :ok = RunRecoveryWorker.perform(%Oban.Job{args: %{"run_id" => run.id}})
    assert {:error, {:invalid_run_status, "running"}} = Workflows.start_run(prepared)
    assert %{status: "running", execution_attempt: ^attempt} = Workflows.get_run!(run.id)
  end

  property "changing the incarnation never resolves the run with the same id", %{
    workflow: workflow,
    event: event
  } do
    {:ok, run} = Workflows.create_run(workflow, event, %{}, mode: :ephemeral)
    {owner, id, incumbent} = run.execution_reference

    check all(incarnation <- string(:alphanumeric, min_length: 1), max_runs: 20) do
      refute incarnation == incumbent
      assert {:error, :execution_expired} = Execution.resolve({owner, id, incarnation})
    end

    assert {:ok, _} = Workflows.cancel_run(run)
  end

  property "replaying any sequence of decisions accepts only one decision per approval", %{
    event: event
  } do
    workflow = review_workflow()

    check all(
            mode <- member_of([:persisted, :ephemeral]),
            decisions <- list_of(member_of([:approve, :reject]), min_length: 2, max_length: 5),
            max_runs: 8
          ) do
      {:ok, waiting} = Workflows.create_and_start_run(workflow, event, %{}, mode: mode)
      approval = Workflows.get_pending_approval(waiting)

      results =
        Enum.map(decisions, fn
          :approve ->
            WorkflowReview.decide(waiting, approval, {:approve, %{}}, "reviewer")

          :reject ->
            WorkflowReview.decide(
              waiting,
              approval,
              {:reject, "Needs revision"},
              "reviewer"
            )
        end)

      assert [{:ok, terminal} | replays] = results
      assert terminal.status == if(hd(decisions) == :approve, do: "completed", else: "failed")
      assert Enum.all?(replays, &match?({:error, _reason}, &1))
    end
  end

  test "two decisions cannot both resume an ephemeral execution", %{event: event} do
    {:ok, waiting} =
      Workflows.create_and_start_run(review_workflow(), event, %{}, mode: :ephemeral)

    approval = Workflows.get_pending_approval(waiting)

    [first, second] =
      for actor <- ["first", "second"] do
        Task.async(fn ->
          WorkflowReview.decide(waiting, approval, {:approve, %{}}, actor)
        end)
      end
      |> Task.await_many()

    assert Enum.count([first, second], &match?({:ok, %{status: "completed"}}, &1)) == 1
    assert Enum.count([first, second], &match?({:error, _}, &1)) == 1
  end

  test "a published durable review can resume before the previous caller returns", %{event: event} do
    reviewer = self()

    stub(Zaq.NodeRouterMock, :dispatch, fn
      %Event{request: %{action: "run.waiting"}} = event ->
        send(reviewer, {:waiting_published, self()})

        receive do
          :return_waiting -> event
        after
          2_000 -> raise "review did not resume while the original notification was in flight"
        end

      event ->
        event
    end)

    {:ok, run} = Workflows.create_run(review_workflow(), event)
    original = Task.async(fn -> Workflows.start_run(run) end)
    assert_receive {:waiting_published, original_pid}, 1_000

    approval = Workflows.get_pending_approval(run.id)

    assert {:ok, %{status: "completed"}} =
             WorkflowReview.decide(run.id, approval, {:approve, %{}}, "reviewer")

    send(original_pid, :return_waiting)
    assert {:ok, %{status: "waiting"}} = Task.await(original)
  end

  test "a pending approval with no waiting step cannot decide a different persisted review", %{
    event: event
  } do
    {:ok, waiting} = Workflows.create_and_start_run(review_workflow(), event)
    selected = Workflows.get_pending_approval(waiting)

    {:ok, stale} =
      Workflows.create_approval(%{
        workflow_run_id: waiting.id,
        step_name: "earlier_review",
        approval_token: Ecto.UUID.generate(),
        status: "pending"
      })

    assert Workflows.get_pending_approval(waiting).id == selected.id

    assert {:error, :already_decided} =
             WorkflowReview.decide(waiting, stale, {:approve, %{}}, "reviewer")

    assert {:ok, %{status: "completed"}} =
             WorkflowReview.decide(waiting, selected, {:approve, %{}}, "reviewer")
  end

  test "ephemeral review uses the trusted actor, not a person ID in the request", %{event: event} do
    workflow = review_workflow()

    {:ok, person} =
      People.create_person(%{
        full_name: "Ephemeral reviewer",
        email: "ephemeral-reviewer@example.com"
      })

    {:ok, _grant} = Permissions.grant(workflow, %{person_id: person.id, access_rights: ["run"]})

    assert {:ok, run} =
             Workflows.create_and_start_run(workflow, event, %{}, mode: :ephemeral)

    request = %{
      action: "run.approve",
      execution_reference: run.execution_reference,
      approval_id: Workflows.get_pending_approval(run).id,
      person_id: person.id
    }

    assert %{response: {:error, :unauthorized}} =
             Api.handle_event(
               Event.new(request, :engine, opts: [confidential: true]),
               :workflow,
               nil
             )

    event =
      Event.new(request, :engine,
        actor: %{person: %{id: person.id}},
        target_node: node(),
        opts: [action: :workflow, confidential: true]
      )

    assert %{response: {:ok, %{status: "completed"}}} = Api.handle_event(event, :workflow, nil)
  end

  test "an authenticated control can decide only the selected approval in either mode", %{
    event: event
  } do
    workflow = review_workflow()

    {:ok, person} =
      People.create_person(%{full_name: "Reviewer", email: "selected-review@example.com"})

    assert {:ok, _grant} =
             Permissions.grant(workflow, %{person_id: person.id, access_rights: ["run"]})

    for mode <- [:persisted, :ephemeral] do
      {:ok, waiting} = Workflows.create_and_start_run(workflow, event, %{}, mode: mode)
      approval = Workflows.get_pending_approval(waiting)

      request = %{
        action: "run.reject",
        execution_reference: waiting.execution_reference || waiting.id,
        approval_id: Ecto.UUID.generate(),
        reason: "Needs revision"
      }

      control =
        Event.new(request, :engine,
          actor: %{person: %{id: person.id}},
          opts: [confidential: true, action: :workflow]
        )

      assert %{response: {:error, :already_decided}} = Api.handle_event(control, :workflow, nil)
      assert %{id: id} = Workflows.get_pending_approval(waiting)
      assert id == approval.id

      control = put_in(control.request.approval_id, approval.id)
      assert %{response: {:ok, %{status: "failed"}}} = Api.handle_event(control, :workflow, nil)
    end
  end

  test "pause stops an ephemeral cycle while leaving its runner available to resume", %{
    event: event
  } do
    event = %{event | assigns: %{input: %{caller: self()}}}
    {:ok, run} = Workflows.create_run(blocking_workflow(), event, %{}, mode: :ephemeral)
    assert :ok = Workflows.start_run_async(run)
    assert_receive {:step_started, first_worker}, 1_000
    worker_monitor = Process.monitor(first_worker)

    assert {:ok, %{status: "paused"} = paused} = Workflows.pause_run(run)
    assert_receive {:DOWN, ^worker_monitor, :process, ^first_worker, :killed}, 1_000

    resumed = Task.async(fn -> Workflows.resume_run(paused) end)
    assert_receive {:step_started, second_worker}, 1_000
    refute first_worker == second_worker
    send(second_worker, :finish)
    assert {:ok, %{status: "completed"}} = Task.await(resumed)
    assert Workflows.get_run(run.id) == nil
  end

  test "cancel stops the active ephemeral action and expires the run", %{event: event} do
    event = %{event | assigns: %{input: %{caller: self()}}}
    {:ok, run} = Workflows.create_run(blocking_workflow(), event, %{}, mode: :ephemeral)
    assert :ok = Workflows.start_run_async(run)
    assert_receive {:step_started, worker}, 1_000
    worker_monitor = Process.monitor(worker)

    assert {:ok, %{status: "cancelled"}} = Workflows.cancel_run(run)
    assert_receive {:DOWN, ^worker_monitor, :process, ^worker, :killed}, 1_000
    assert {:error, :execution_expired} = Workflows.resume_run(run)
    assert Workflows.get_run(run.id) == nil
  end

  test "approval after the first caller exits runs downstream once; rejection never runs it", %{
    event: event
  } do
    workflow = replay_workflow("review")

    for opts <- audit_configurations(), decision <- [:approve, :reject] do
      first_call =
        Task.async(fn -> Workflows.create_and_start_run(workflow, event, %{}, opts) end)

      assert_receive {:tagged_step_started, "first", worker}, 2_000
      send(worker, :finish)
      assert {:ok, %{status: "waiting"} = waiting} = Task.await(first_call)
      approval = Workflows.get_pending_approval(waiting)

      request = %{
        action: "run.approve",
        execution_reference: waiting.execution_reference || waiting.id
      }

      unauthorized = Event.new(request, :engine, opts: [confidential: true])
      assert %{response: {:error, :unauthorized}} = Api.handle_event(unauthorized, :workflow, nil)
      assert Workflows.get_pending_approval(waiting).id == approval.id

      finished =
        case decision do
          :approve ->
            approve =
              Task.async(fn ->
                WorkflowReview.decide(
                  waiting,
                  approval,
                  {:approve, %{}},
                  "reviewer"
                )
              end)

            assert_receive {:tagged_step_started, "last", downstream}, 2_000

            assert {:error, _reason} =
                     WorkflowReview.decide(
                       waiting,
                       approval,
                       {:reject, "Second decision"},
                       "reviewer"
                     )

            send(downstream, :finish)
            assert {:ok, %{status: "completed"} = finished} = Task.await(approve)
            finished

          :reject ->
            assert {:ok, %{status: "failed"} = finished} =
                     WorkflowReview.decide(
                       waiting,
                       approval,
                       {:reject, "Needs revision"},
                       "reviewer"
                     )

            finished
        end

      assert_audit_retention(finished, opts)
      refute_received {:tagged_step_started, _, _}
    end
  end

  test "resume in either mode reuses completed steps and retries only the paused step", %{
    event: event
  } do
    workflow = replay_workflow("pause")

    for opts <- audit_configurations() do
      {:ok, run} = Workflows.create_run(workflow, event, %{}, opts)
      assert :ok = Workflows.start_run_async(run)
      assert_receive {:tagged_step_started, "first", first}, 2_000
      send(first, :finish)
      assert_receive {:tagged_step_started, "last", last}, 2_000
      assert {:ok, paused} = Workflows.pause_run(run)

      monitor = Process.monitor(last)
      assert_receive {:DOWN, ^monitor, :process, ^last, _reason}, 2_000

      resume = Task.async(fn -> Workflows.resume_run(paused) end)
      assert_receive {:tagged_step_started, "last", restarted}, 2_000
      refute last == restarted
      send(restarted, :finish)
      assert {:ok, %{status: "completed"} = finished} = Task.await(resume)
      assert_audit_retention(finished, opts)
      refute_received {:tagged_step_started, _, _}
    end
  end

  test "cancelling after a completed Action retains only configured evidence", %{event: event} do
    workflow = replay_workflow("pause")

    for opts <- audit_configurations() do
      {:ok, run} = Workflows.create_run(workflow, event, %{}, opts)
      assert :ok = Workflows.start_run_async(run)
      assert_receive {:tagged_step_started, "first", first}, 2_000
      send(first, :finish)
      assert_receive {:tagged_step_started, "last", last}, 2_000
      monitor = Process.monitor(last)

      assert {:ok, %{status: "cancelled"} = cancelled} = Workflows.cancel_run(run)
      assert_receive {:DOWN, ^monitor, :process, ^last, _reason}, 2_000
      assert {:error, _reason} = Workflows.resume_run(run)
      assert_audit_retention(cancelled, opts)
      refute_received {:tagged_step_started, _, _}
    end
  end

  test "failed runs retain the same retry contract across audit configurations", %{event: event} do
    failing_step = %{name: "deliver", type: "action", module: inspect(ErrorAction), index: 0}
    fixed_step = %{failing_step | module: inspect(OkAction)}

    for opts <- audit_configurations() do
      {:ok, workflow} =
        Workflows.create_workflow(%{
          name: "Retry a failed delivery",
          nodes: [failing_step],
          edges: []
        })

      assert {:ok, %{status: "failed"} = failed} =
               Workflows.create_and_start_run(workflow, event, %{}, opts)

      assert_audit_retention(failed, opts)
      assert {:ok, _workflow} = Workflows.update_workflow(workflow, %{nodes: [fixed_step]})

      case opts[:mode] do
        :persisted ->
          assert {:ok, retry} = Workflows.retry_run(failed, opts)
          refute retry.id == failed.id
          assert {:ok, %{status: "completed"} = finished} = Workflows.start_run(retry)
          assert_audit_retention(finished, opts)
          assert_audit_retention(failed, opts)

        :ephemeral ->
          assert {:error, :not_retryable} = Workflows.retry_run(failed, opts)
      end
    end
  end

  test "an Action timeout stops its worker and records a failed step in both modes", %{
    event: event
  } do
    caller = self() |> :erlang.pid_to_list() |> List.to_string()

    {:ok, workflow} =
      Workflows.create_workflow(%{
        name: "Time out an Action",
        nodes: [
          %{
            name: "block",
            type: "action",
            module: inspect(BlockingAction),
            index: 0,
            params: %{caller: caller, timeout_ms: 500}
          }
        ],
        edges: []
      })

    for opts <- audit_configurations() do
      task =
        Task.async(fn ->
          Workflows.create_and_start_run(workflow, event, %{}, opts)
        end)

      assert_receive {:step_started, worker}, 2_000
      monitor = Process.monitor(worker)
      assert_receive {:DOWN, ^monitor, :process, ^worker, _reason}, 2_000

      assert {:ok, %{status: "failed", log_summary: %{timeline: [step]}} = finished} =
               Task.await(task)

      assert %{step_name: "block", status: "failed", logs: logs} = step

      case finished.audit_destination do
        "database" ->
          assert [log] = logs
          assert Map.get(log, :reason, log["reason"]) == "timeout"

        "none" ->
          assert logs == []
      end

      assert_audit_retention(finished, opts)
      refute_received {:step_started, _}
    end
  end

  @tag timeout: 120_000
  test "repeated ephemeral completions and cancellations retire their owners and cycle workers",
       %{
         event: event
       } do
    workflow = blocking_workflow()
    event = %{event | assigns: %{input: %{caller: self()}}}

    retired =
      for index <- 1..200 do
        {:ok, run} = Workflows.create_run(workflow, event, %{}, mode: :ephemeral)
        key = {:ephemeral, run.execution_reference}
        [{owner, _}] = Registry.lookup(Workflows.RunRegistry, key)
        owner_ref = Process.monitor(owner)

        assert :ok = Workflows.start_run_async(run)
        assert_receive {:step_started, worker}, 2_000
        worker_ref = Process.monitor(worker)

        if rem(index, 2) == 0 do
          send(worker, :finish)
        else
          assert {:ok, %{status: "cancelled"}} = Workflows.cancel_run(run)
        end

        assert_receive {:DOWN, ^worker_ref, :process, ^worker, _}, 2_000
        assert_receive {:DOWN, ^owner_ref, :process, ^owner, :normal}, 2_000
        assert {:error, :execution_expired} = Execution.resolve(run.execution_reference)
        {owner, key}
      end

    children = DynamicSupervisor.which_children(EphemeralRun.Supervisor)

    for {owner, key} <- retired do
      refute List.keymember?(children, owner, 1)
      assert {:ok, _partition} = Registry.register(Workflows.RunRegistry, key, nil)
      :ok = Registry.unregister(Workflows.RunRegistry, key)
      assert Registry.lookup(Workflows.RunRegistry, key) == []
    end
  end

  property "bounded saved workflow DAGs produce the same successful step set in both modes", %{
    event: event
  } do
    check all(parents <- list_of(non_negative_integer(), max_length: 5), max_runs: 12) do
      indexes = 0..length(parents)

      nodes =
        for index <- indexes do
          %{name: "parity_step_#{index}", type: "action", module: inspect(OkAction), index: index}
        end

      edges =
        for {parent_seed, index} <- Enum.with_index(parents, 1) do
          %{from: "parity_step_#{rem(parent_seed, index)}", to: "parity_step_#{index}"}
        end

      {:ok, workflow} =
        Workflows.create_workflow(%{name: "Bounded parity DAG", nodes: nodes, edges: edges})

      expected = for index <- indexes, do: {"parity_step_#{index}", "completed"}

      for opts <- audit_configurations() do
        assert {:ok, %{status: "completed", log_summary: %{timeline: timeline}} = finished} =
                 Workflows.create_and_start_run(workflow, event, %{}, opts)

        assert Enum.map(timeline, &{&1.step_name, &1.status}) == expected
        assert_audit_retention(finished, opts)
      end
    end
  end

  test "both modes execute the same guarded branch through a composed workflow", %{
    event: event,
    workflow: child
  } do
    {:ok, workflow} =
      Workflows.create_workflow(%{
        name: "Select a composed workflow",
        status: "draft",
        nodes: [
          %{name: "route", type: "agent", module: inspect(OkAction), index: 0},
          %{name: "child", type: "workflow", params: %{"workflow_ref" => child.id}, index: 1},
          %{name: "wrong_branch", type: "action", module: inspect(ErrorAction), index: 2}
        ],
        edges: [
          %{from: "route", to: "child", condition: %{field: "value", op: :eq, value: "done"}},
          %{
            from: "route",
            to: "wrong_branch",
            condition: %{field: "value", op: :eq, value: "unexpected"}
          }
        ]
      })

    timelines =
      for opts <- audit_configurations() do
        assert {:ok, %{status: "completed", log_summary: %{timeline: timeline}} = finished} =
                 Workflows.create_and_start_run(workflow, event, %{}, opts)

        assert_audit_retention(finished, opts)

        timeline
        |> Enum.map(&{&1.step_name, &1.status})
        |> Enum.sort()
      end

    assert [timeline] = Enum.uniq(timelines)
    assert {"route", "completed"} in timeline
    assert {"child/finish", "completed"} in timeline
    assert {"route__to__wrong_branch__edge", "skipped"} in timeline
    refute List.keymember?(timeline, "wrong_branch", 0)
  end

  test "Batch and Iterate use the same fork lifecycle in both modes", %{event: event} do
    for action <- [Batch, Iterate] do
      {:ok, workflow} =
        Workflows.create_workflow(%{
          name: "Run each item",
          status: "draft",
          nodes: [
            %{
              name: "each",
              type: "action",
              module: inspect(action),
              index: 0,
              params: %{
                "delivery" => "item",
                "process" => [
                  %{
                    "name" => "item",
                    "type" => "action",
                    "module" => inspect(Increment),
                    "params" => %{}
                  }
                ]
              }
            }
          ],
          edges: []
        })

      input = %{event | assigns: %{input: %{"items" => [1, 2]}}}

      assert {:ok, %{status: "completed", log_summary: %{step_count: 3}}} =
               Workflows.create_and_start_run(workflow, input)

      assert {:ok, %{id: id, status: "completed", log_summary: %{step_count: 3}}} =
               Workflows.create_and_start_run(workflow, input, %{}, mode: :ephemeral)

      assert Workflows.list_step_runs(id) == []
    end
  end

  test "Batch delivers transformed values in input order to the downstream Action in either mode",
       %{
         event: event
       } do
    caller = self() |> :erlang.pid_to_list() |> List.to_string()

    {:ok, workflow} =
      Workflows.create_workflow(%{
        name: "Observe collected Batch results",
        nodes: [
          %{
            name: "each",
            type: "action",
            module: inspect(Batch),
            index: 0,
            params: %{
              "delivery" => "item",
              "process" => [
                %{
                  "name" => "increment",
                  "type" => "action",
                  "module" => inspect(Increment),
                  "params" => %{}
                }
              ]
            }
          },
          %{
            name: "observe",
            type: "action",
            module: inspect(BlockingAction),
            index: 1,
            params: %{caller: caller, tag: "batch"}
          }
        ],
        edges: [%{from: "each", to: "observe", mapping: %{"observed" => "each.results"}}]
      })

    input = %{event | assigns: %{input: %{"items" => [7, 2, 7]}}}

    for opts <- audit_configurations() do
      task =
        Task.async(fn -> Workflows.create_and_start_run(workflow, input, %{}, opts) end)

      assert_receive {:step_observed, "batch", results, worker}, 2_000
      send(worker, :finish)
      assert {:ok, %{status: "completed"} = finished} = Task.await(task)
      assert_audit_retention(finished, opts)

      outputs =
        for result <- results do
          assert Map.get(result, :status, result["status"]) == "completed"
          value = Map.get(result, :result, result["result"])
          {Map.get(result, :index, result["index"]), Map.get(value, :value, value["value"])}
        end

      assert length(results) == 3
      assert outputs == [{0, 8}, {1, 3}, {2, 8}]
      refute_received {:step_observed, "batch", _, _}
    end
  end

  defp blocking_workflow do
    {:ok, workflow} =
      Workflows.create_workflow(%{
        name: "Wait during an action",
        status: "draft",
        nodes: [%{name: "block", type: "action", module: inspect(BlockingAction), index: 0}],
        edges: []
      })

    workflow
  end

  defp review_workflow do
    {:ok, workflow} =
      Workflows.create_workflow(%{
        name: "Review before finishing",
        status: "draft",
        nodes: [
          %{name: "review", type: "action", module: inspect(HumanInTheLoop), index: 0},
          %{name: "finish", type: "action", module: inspect(OkAction), index: 1}
        ],
        edges: [%{from: "review", to: "finish"}]
      })

    workflow
  end
end

defmodule Zaq.Engine.Workflows.ExecutionLifecycleTest do
  use Zaq.DataCase, async: true
  use ExUnitProperties

  import Zaq.TestSupport.WorkflowExecutionFixtures, only: [replay_workflow: 1]

  alias Zaq.Accounts.People
  alias Zaq.Engine.Api
  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.{Execution, PersistedDriver}
  alias Zaq.Event
  alias Zaq.Permissions

  property "mixed workflow controls preserve the lifecycle model and fence old attempts" do
    stub(Zaq.NodeRouterMock, :dispatch, fn event -> event end)

    event = %Event{
      request: nil,
      next_hop: nil,
      trace_id: Ecto.UUID.generate(),
      assigns: %{input: %{}}
    }

    workflow = replay_workflow("review")

    {:ok, person} =
      People.create_person(%{full_name: "Lifecycle reviewer", email: "lifecycle@example.com"})

    assert {:ok, _grant} =
             Permissions.grant(workflow, %{person_id: person.id, access_rights: ["run"]})

    controls = [
      :approve,
      :reject,
      :pause,
      :resume,
      :cancel,
      :finish,
      :stale_cancel,
      :stale_approve
    ]

    duplicates = [:approve, :reject, :resume, :stale_cancel]

    check all(
            cycles <- list_of(member_of(duplicates), min_length: 1, max_length: 3),
            commands <- list_of(member_of(controls), min_length: 2, max_length: 10),
            max_runs: 12
          ) do
      pause_cycles =
        Enum.flat_map(cycles, &[&1, :pause, :stale_cancel, :pause, :resume, :stale_cancel])

      for mode <- [:persisted, :ephemeral], prefix <- [[], [:approve | pause_cycles]] do
        model = start_lifecycle_model(workflow, event, mode, person.id)
        assert_lifecycle_model(model)

        model =
          Enum.reduce(
            prefix ++ commands ++ [:finish, :cancel, :approve, :resume, :stale_cancel],
            model,
            fn command, model ->
              next = apply_lifecycle_command(model, command)
              assert_lifecycle_model(next)
              next
            end
          )

        assert model.status in [:completed, :cancelled, :failed]
        assert is_nil(model.work)
      end
    end
  end

  defp start_lifecycle_model(workflow, event, mode, reviewer_id) do
    caller =
      Task.async(fn -> Workflows.create_and_start_run(workflow, event, %{}, mode: mode) end)

    assert_receive {:tagged_step_started, "first", worker}, 2_000
    send(worker, :finish)
    assert {:ok, %{status: "waiting"} = run} = Task.await(caller)
    assert %{status: "pending"} = approval = Workflows.get_pending_approval(run)

    owner =
      if mode == :ephemeral do
        assert [{pid, _}] =
                 Registry.lookup(Workflows.RunRegistry, {:ephemeral, run.execution_reference})

        {pid, Process.monitor(pid)}
      end

    %{
      run: run,
      reference: run.execution_reference || run.id,
      approval: approval,
      reviewer_id: reviewer_id,
      status: :waiting,
      owner: owner,
      work: nil,
      old_attempt: Ecto.UUID.generate()
    }
  end

  defp apply_lifecycle_command(%{status: :waiting} = model, :approve) do
    start_lifecycle_work(model, :approve)
  end

  defp apply_lifecycle_command(%{status: :paused} = model, :resume) do
    start_lifecycle_work(model, :resume)
  end

  defp apply_lifecycle_command(%{status: :waiting} = model, :reject) do
    assert {:ok, %{status: "failed"}} = lifecycle_control(model, :reject)
    retire_lifecycle_owner(%{model | status: :failed})
  end

  defp apply_lifecycle_command(%{status: :running} = model, :pause) do
    assert {:ok, %{run: active}} = Execution.resolve(model.reference)
    assert {:ok, %{status: "paused"}} = lifecycle_control(model, :pause)
    assert_lifecycle_work_stopped(model.work, "paused")
    %{model | status: :paused, work: nil, old_attempt: active.execution_attempt}
  end

  defp apply_lifecycle_command(%{status: status} = model, :cancel)
       when status in [:waiting, :running, :paused] do
    assert {:ok, %{status: "cancelled"}} = lifecycle_control(model, :cancel)
    if model.work, do: assert_lifecycle_work_stopped(model.work, "cancelled")
    retire_lifecycle_owner(%{model | status: :cancelled, work: nil})
  end

  defp apply_lifecycle_command(%{status: :running} = model, :finish) do
    {task, worker, monitor} = model.work
    send(worker, :finish)
    assert {:ok, %{status: "completed"}} = Task.await(task)
    assert_receive {:DOWN, ^monitor, :process, ^worker, _reason}, 2_000
    retire_lifecycle_owner(%{model | status: :completed, work: nil})
  end

  defp apply_lifecycle_command(model, :finish), do: model

  defp apply_lifecycle_command(model, command) do
    assert {:error, _reason} = lifecycle_control(model, command)
    model
  end

  defp start_lifecycle_work(model, command) do
    task =
      Task.Supervisor.async_nolink(Zaq.TaskSupervisor, fn -> lifecycle_control(model, command) end)

    assert_receive {:tagged_step_started, "last", worker}, 2_000
    %{model | status: :running, work: {task, worker, Process.monitor(worker)}}
  end

  defp assert_lifecycle_work_stopped({task, worker, monitor}, status) do
    assert_receive {:DOWN, ^monitor, :process, ^worker, _reason}, 2_000

    case Task.yield(task, 2_000) do
      {:exit, :killed} -> :ok
      outcome -> assert {:ok, {:ok, %{status: ^status}}} = outcome
    end
  end

  defp retire_lifecycle_owner(%{owner: nil} = model), do: model

  defp retire_lifecycle_owner(%{owner: {pid, monitor}} = model) do
    assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}, 2_000
    %{model | owner: nil}
  end

  defp lifecycle_control(model, :stale_approve), do: lifecycle_control(model, :approve, true)
  defp lifecycle_control(model, :stale_cancel), do: lifecycle_control(model, :cancel, true)
  defp lifecycle_control(model, command), do: lifecycle_control(model, command, false)

  defp lifecycle_control(model, command, stale?) do
    {reference, opts} =
      case {stale?, model.reference} do
        {true, {owner, id, _incarnation}} -> {{owner, id, Ecto.UUID.generate()}, []}
        {true, id} -> {id, [expected_workflow_attempt: model.old_attempt]}
        {false, reference} -> {reference, []}
      end

    request = %{
      action: "run.#{command}",
      execution_reference: reference,
      approval_id: model.approval.id
    }

    request
    |> Event.new(:engine,
      actor: %{person: %{id: model.reviewer_id}},
      opts: [confidential: true] ++ opts
    )
    |> Api.handle_event(:workflow, nil)
    |> Map.fetch!(:response)
  end

  defp assert_lifecycle_model(model) do
    refute_received {:tagged_step_started, _, _}
    expected_status = Atom.to_string(model.status)

    case model do
      %{run: %{execution_reference: nil}} ->
        assert {:ok, %{run: %{status: ^expected_status} = run}} =
                 Execution.resolve(model.reference)

        if model.status == :running do
          {task, worker, _monitor} = model.work
          assert PersistedDriver.local_driver(run) == task.pid
          assert Process.alive?(worker)
        else
          assert is_nil(PersistedDriver.local_driver(run))
        end

      %{owner: {pid, _monitor}} ->
        assert Process.alive?(pid)
        assert [{^pid, _}] = Registry.lookup(Workflows.RunRegistry, {:ephemeral, model.reference})
        assert {:ok, %{run: %{status: ^expected_status}}} = Execution.resolve(model.reference)

        if model.status == :running do
          {_task, worker, _monitor} = model.work
          assert Process.alive?(worker)
        end

      %{owner: nil} ->
        assert {:error, :execution_expired} = Execution.resolve(model.reference)
        assert Workflows.get_run(model.run.id) == nil
    end
  end
end
