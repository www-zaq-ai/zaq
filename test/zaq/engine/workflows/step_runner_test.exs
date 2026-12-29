defmodule Zaq.Engine.Workflows.StepRunnerTest do
  use Zaq.DataCase, async: true

  alias Jido.Action.Catalog.Entry
  alias Zaq.Agent.Tools.ActionContract
  alias Zaq.Agent.Tools.General.EncodeBase64
  alias Zaq.Agent.Tools.Workflow.Condition
  alias Zaq.Agent.Tools.Workflow.ToUtcDateTime
  alias Zaq.Contracts.Record
  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.Conditions.ConditionNotMet
  alias Zaq.Engine.Workflows.DateOperand
  alias Zaq.Engine.Workflows.StepRunner
  alias Zaq.Engine.Workflows.Steps.HumanInTheLoop
  alias Zaq.TestSupport.NestedActionProbe

  import ExUnit.CaptureLog

  alias Zaq.Engine.Workflows.Test.{
    ContextCaptureAction,
    ContextProbe,
    DraftReplyStub,
    ErrorAction,
    OkAction,
    OkWithLogsAction,
    TimedAction
  }

  setup do
    stub(Zaq.NodeRouterMock, :dispatch, fn %Zaq.Event{} = event -> event end)
    :ok
  end

  @valid_workflow_attrs %{
    name: "StepRunner Test Workflow",
    status: "draft",
    steps: %{"nodes" => [], "edges" => []}
  }

  @valid_source_event %{
    "request" => nil,
    "assigns" => %{"trigger_type" => "manual"},
    "trace_id" => Ecto.UUID.generate()
  }

  defp create_run do
    create_run_with_source_event(@valid_source_event)
  end

  defp create_run_with_source_event(source_event) do
    {:ok, wf} = Workflows.create_workflow(@valid_workflow_attrs)
    {:ok, run} = Workflows.create_run(wf, source_event)
    run
  end

  defp wp(run, mod, step_name, step_index) do
    %{wrapped_module: mod, run_id: run.id, step_name: step_name, step_index: step_index}
  end

  describe "validated Action execution" do
    test "an inherited catalog entry cannot replace the selected native action" do
      params = Map.put(wp(create_run(), EncodeBase64, "encode", 0), "data", "f")
      entry = Entry.from_module!(OkAction, id: "another-action")

      assert {:ok, %{encoded: "Zg=="}} = StepRunner.run(params, %{action_entry: entry})
    end

    test "applies defaults to JSONB inputs on a top-level step and a map fork" do
      run = create_run()

      params = Map.put(wp(run, EncodeBase64, "encode", 0), "data", "f")
      assert {:ok, %{encoded: "Zg=="}} = StepRunner.run(params, %{})

      fork_params =
        wp(run, EncodeBase64, "encode_fork", 1)
        |> Map.merge(%{"data" => "f", "padding" => false, __map_index__: 0, timeout_ms: 2_000})

      assert {:ok, %{encoded: "Zg"}} = StepRunner.run(fork_params, %{})
    end

    test "records missing and invalid required inputs as step failures" do
      run = create_run()
      missing = wp(run, EncodeBase64, "missing_data", 0)
      invalid = Map.put(wp(run, EncodeBase64, "invalid_data", 1), :data, 42)

      assert {:error, %Jido.Action.Error.InvalidInputError{}} = StepRunner.run(missing, %{})
      assert {:error, %Jido.Action.Error.InvalidInputError{}} = StepRunner.run(invalid, %{})

      assert [missing_step, invalid_step] = Workflows.list_step_runs(run.id)
      assert missing_step.status == "failed"
      assert missing_step.errors["reason"] =~ "required"
      assert invalid_step.status == "failed"
      assert invalid_step.errors["reason"] =~ "expected string"
    end

    test "records output validation errors even if the Action returns logs" do
      defmodule InvalidOutputAction do
        use Jido.Action,
          name: "workflow_invalid_output",
          schema: [],
          output_schema: [value: [type: :string, required: true]]

        def run(_, _), do: {:ok, %{value: 42}, logs: [%{event: "action_log"}]}
      end

      run = create_run()
      params = wp(run, InvalidOutputAction, "invalid_output", 0)

      assert {:error, %Jido.Action.Error.InvalidInputError{}} = StepRunner.run(params, %{})
      assert [step] = Workflows.list_step_runs(run.id)
      assert step.status == "failed"
      assert [%{"event" => "step_failed"}] = step.logs
    end

    test "the approval signal survives Jido execution without a retry" do
      run = create_run()

      assert {:error,
              %Workflows.Conditions.WaitingForApproval{
                run_id: run_id,
                step_name: "review",
                approval_token: nil
              }} =
               Jido.Exec.run(HumanInTheLoop, %{}, %{run_id: run.id, step_name: "review"},
                 timeout: 0,
                 max_retries: 2,
                 backoff: 0
               )

      assert run_id == run.id
      assert %{step_name: "review", status: "pending"} = Workflows.get_pending_approval(run.id)
    end

    test "Condition accepts the root fact and nested rules read from JSONB" do
      run = create_run()

      params =
        Map.merge(wp(run, Condition, "check_status", 0), %{
          "status" => "open",
          "conditions" => [%{"key" => "status", "value" => "open"}]
        })

      assert {:ok, %{passed: true, input: %{"status" => "open"}}} = StepRunner.run(params, %{})
    end

    test "Condition persists a resolution failure instead of emitting a routing result" do
      run = create_run()

      params =
        Map.merge(wp(run, Condition, "check_status", 0), %{
          "input" => "start.count",
          "on_fail" => "continue",
          "__cascade__" => %{"start" => %{"count" => 2}}
        })

      assert {:error, _} = StepRunner.run(params, %{})

      assert [%{status: "failed", errors: %{"reason" => reason}}] =
               Workflows.list_step_runs(run.id)

      assert reason =~ "Condition input must resolve to a map or string"
    end

    test "ToUtcDateTime accepts a delay read from JSONB" do
      run = create_run()

      params =
        Map.put(wp(run, ToUtcDateTime, "schedule_time", 0), "delay", %{
          "amount" => 15,
          "unit" => "minutes"
        })

      assert {:ok, %{datetime: "2026-07-15T12:15:00Z"}} =
               StepRunner.run(params, %{now: ~U[2026-07-15 12:00:00Z]})
    end
  end

  defmodule BlockingChild do
    use Jido.Action,
      name: "workflow_blocking_child",
      description: "Blocks until interrupted",
      schema: []

    def run(_, _), do: receive(do: (:release -> {:ok, %{}}))
  end

  defmodule BlockingParent do
    use Jido.Action, name: "workflow_blocking_parent", schema: []

    def run(_, context),
      do: ActionContract.execute(BlockingChild, %{}, context, timeout: 0, max_retries: 0)
  end

  test "nested Actions record against the persisted step root and terminal replay emits nothing" do
    run = create_run()
    params = run |> wp(NestedActionProbe, "nested", 0) |> Map.put(:depth, 2)
    assert {:ok, %{value: 42}} = StepRunner.run(params, %{test_pid: self()})
    [step] = Workflows.list_step_runs(run.id)
    assert step.status == "completed"
    assert length(step.trace_events) == 4
    assert Enum.count(step.trace_events, &(&1["kind"] == "tool_started")) == 2
    assert Enum.count(step.trace_events, &(&1["data"]["outcome"] == "succeeded")) == 2

    assert Enum.all?(
             step.trace_events,
             &(hd(&1["data"]["invocation_path"]) == "workflow_step:#{step.id}")
           )

    assert length(step.logs) == 1
    refute Jason.encode!(step.results) =~ "on_tool_event"
    for _ <- 1..3, do: assert_receive({:nested_probe, _, _, true})
    assert {:ok, _} = StepRunner.run(params, %{test_pid: self()})
    refute_received {:nested_probe, _, _, _}
    assert [reloaded] = Workflows.list_step_runs(run.id)
    assert reloaded.id == step.id
    assert reloaded.trace_events == step.trace_events
  end

  test "workflow timeout task inherits the synchronous recording callback" do
    run = create_run()

    params =
      run
      |> wp(NestedActionProbe, "nested_task", 0)
      |> Map.merge(%{depth: 1, timeout_ms: 2_000})

    assert {:ok, %{value: 42}} = StepRunner.run(params, %{})
    [step] = Workflows.list_step_runs(run.id)
    assert length(step.trace_events) == 2
    assert List.last(step.trace_events)["data"]["outcome"] == "succeeded"
  end

  test "step timeout retains synchronously recorded child start without fabricating completion" do
    run = create_run()
    params = run |> wp(BlockingParent, "interrupted_child", 0) |> Map.put(:timeout_ms, 100)
    assert {:error, :timeout} = StepRunner.run(params, %{})
    [step] = Workflows.list_step_runs(run.id)
    assert step.status == "failed"
    assert [%{"kind" => "tool_started"}] = step.trace_events
  end

  test "a prepared instruction respects both its declared deadline and the step deadline" do
    run = create_run()

    entry =
      Entry.from_module!(TimedAction,
        id: "timed-action",
        input_schema: %{
          "type" => "object",
          "properties" => %{"delay_ms" => %{"type" => "integer"}}
        }
      )

    for {step, entry_timeout, timeout_key, step_timeout} <- [
          {"entry_budget", 50, :timeout_ms, 2_000},
          {"step_budget", 2_000, :timeout_ms, 50},
          {"persisted_step_budget", 2_000, "timeout_ms", 50}
        ] do
      params =
        run
        |> wp(TimedAction, step, 0)
        |> Map.merge(%{"delay_ms" => 500, timeout_key => step_timeout})

      assert {:error, :timeout} =
               StepRunner.run(params, %{action_entry: %{entry | timeout: entry_timeout}})

      assert %{status: "failed"} = Workflows.get_step_run_by_name(run.id, step)
    end
  end

  test "map forks have independent persisted roots and do not serialize callback context" do
    run = create_run()

    for index <- 0..1 do
      params =
        run |> wp(NestedActionProbe, "fork", 0) |> Map.merge(%{depth: 1, __map_index__: index})

      assert {:ok, _} = StepRunner.run(params, %{})
    end

    steps = Workflows.list_step_runs(run.id)
    assert length(steps) == 2

    roots =
      Enum.map(steps, fn step ->
        assert length(step.trace_events) == 2
        refute Jason.encode!(step.results) =~ "on_tool_event"
        hd(hd(step.trace_events)["data"]["invocation_path"])
      end)

    assert length(Enum.uniq(roots)) == 2
  end

  describe "run/2 — happy path" do
    test "calls wrapped module and writes completed ActionResult" do
      run = create_run()

      assert {:ok, _} = StepRunner.run(wp(run, OkAction, "fetch", 0), %{})

      [ar] = Workflows.list_step_runs(run.id)
      assert ar.step_name == "fetch"
      assert ar.step_index == 0
      assert ar.status == "completed"
      assert ar.results["value"] == "done"
      assert ar.finished_at != nil

      assert [%{"event" => "step_completed", "duration_ms" => dur}] = ar.logs
      assert dur >= 0
    end

    test "result includes action output and updated cascade" do
      run = create_run()

      assert {:ok, result} = StepRunner.run(wp(run, OkAction, "step", 1), %{})
      assert result[:value] == "done"
      assert result[:__cascade__] == %{"step" => %{value: "done"}}
    end

    test "extra fields in params reach the wrapped module without error" do
      run = create_run()
      params = wp(run, OkAction, "step", 0) |> Map.put(:extra, "value")

      assert {:ok, _} = StepRunner.run(params, %{})
    end

    test "calls wrapped module returning 3-tuple with logs and writes completed StepRun" do
      run = create_run()

      assert {:ok, result} =
               StepRunner.run(wp(run, OkWithLogsAction, "fetch_logs", 0), %{})

      assert result[:value] == "with_logs"

      [ar] = Workflows.list_step_runs(run.id)
      assert ar.status == "completed"
      assert ar.results["value"] == "with_logs"
      assert ar.finished_at != nil

      # step_completed entry prepended before action-emitted logs
      assert [%{"event" => "step_completed"} | action_logs] = ar.logs
      assert length(action_logs) == 1
      assert hd(action_logs)["message"] == "step log"
    end
  end

  test "persists the public projection of attachment Records" do
    run = create_run()

    record = %Record{
      id: "document",
      kind: :file,
      materialization_handle: "signed-handle",
      provenance_ref: "signed-provenance",
      raw: %{provider: "private"},
      permissions: [%Record{id: "permission", kind: :permission, raw: %{acl: "private"}}]
    }

    params = run |> wp(OkAction, "read", 0) |> Map.put(:attachments, [record])

    assert {:ok, _} = StepRunner.run(params, %{})

    assert [%{input: %{"attachments" => [attachment]}}] = Workflows.list_step_runs(run.id)
    assert attachment == record |> Jason.encode!() |> Jason.decode!()
  end

  describe "run/2 — JSON-safe serialization of temporal params" do
    # A prior step (e.g. `History`) hands a `%DateTime{}` down the cascade
    # (metadata.total.last_message_date). StepRunner json-safes step params for the
    # JSONB `input` column. The generic struct path (`Map.from_struct`) explodes a
    # DateTime into %{"calendar" => ..., "year" => ..., ...}, which `DateOperand`
    # cannot coerce — so a `type: "datetime"` Condition (check_last_message_date)
    # silently fails to compare. It must serialize to an ISO8601 string instead,
    # exactly as the sibling `StreamEvents.json_safe/1` already does.
    test "serializes a DateTime param as an ISO8601 string a date condition can consume" do
      run = create_run()
      dt = ~U[2026-07-08 12:57:29Z]

      ndt = ~N[2026-07-08 12:57:29]
      date = ~D[2026-07-08]
      time = ~T[12:57:29]

      params =
        run
        |> wp(OkAction, "check_last_message_date", 0)
        |> Map.merge(%{
          metadata: %{"total" => %{"last_message_date" => dt}},
          scheduled_for: ndt,
          due_on: date,
          starts_at: time,
          tuple_payload: {:ok, :queued}
        })

      assert {:ok, _} = StepRunner.run(params, %{})

      [ar] = Workflows.list_step_runs(run.id)
      serialized = ar.input["metadata"]["total"]["last_message_date"]

      # Must be a plain ISO8601 string — not the exploded struct field-map.
      assert serialized == "2026-07-08T12:57:29Z"

      # And that serialized form must round-trip through the date comparator used by
      # the `check_last_message_date` gate.
      assert {:ok, ^dt} = DateOperand.coerce_actual(serialized, "datetime")
      assert ar.input["scheduled_for"] == "2026-07-08T12:57:29"
      assert ar.input["due_on"] == "2026-07-08"
      assert ar.input["starts_at"] == "12:57:29"
      assert ar.input["tuple_payload"] == ["ok", "queued"]
    end
  end

  describe "run/2 — error path" do
    test "calls wrapped module and writes failed ActionResult" do
      run = create_run()

      assert {:error, :test_failure} = StepRunner.run(wp(run, ErrorAction, "draft", 1), %{})

      [ar] = Workflows.list_step_runs(run.id)
      assert ar.status == "failed"
      assert ar.errors["reason"] =~ "test_failure"
      assert ar.finished_at != nil

      assert [%{"event" => "step_failed", "reason" => reason, "duration_ms" => dur}] = ar.logs
      assert dur >= 0
      assert reason =~ "test_failure"
    end

    test "error from wrapped module passes through unchanged" do
      run = create_run()

      assert {:error, :test_failure} = StepRunner.run(wp(run, ErrorAction, "step", 0), %{})
    end
  end

  describe "run/2 — wrapper fields are stripped from ActionResult results" do
    test "wrapper keys do not appear in completed results" do
      run = create_run()
      StepRunner.run(wp(run, OkAction, "fetch", 0), %{})

      [ar] = Workflows.list_step_runs(run.id)
      refute Map.has_key?(ar.results || %{}, "wrapped_module")
      refute Map.has_key?(ar.results || %{}, "run_id")
    end
  end

  describe "run/2 — crash safety" do
    test "StepRun row is marked failed and exception is re-raised when wrapped module raises" do
      defmodule RaisingAction do
        @moduledoc false
        use Jido.Action, name: "raising_test_action_aw", schema: []
        def run(_params, _context), do: raise("boom")
      end

      run = create_run()

      assert_raise RuntimeError, "boom", fn ->
        StepRunner.run(wp(run, RaisingAction, "step", 0), %{})
      end

      [ar] = Workflows.list_step_runs(run.id)
      assert ar.status == "failed"
      assert ar.errors["reason"] =~ "boom"
      assert ar.finished_at != nil
    end
  end

  describe "run/2 — resume idempotency (skip already-completed step)" do
    test "returns stored results without calling the wrapped module" do
      run = create_run()

      {:ok, sr} =
        Workflows.create_step_run(run, %{step_name: "fetch", step_index: 0, status: "running"})

      {:ok, _} = Workflows.complete_step_run(sr, %{cached: true})

      call_count = :counters.new(1, [])

      defmodule CountingAction do
        @moduledoc false
        use Jido.Action, name: "counting_action_aw", schema: []

        def run(_params, _context) do
          :counters.add(:persistent_term.get(:aw_counter), 1, 1)
          {:ok, %{called: true}}
        end
      end

      :persistent_term.put(:aw_counter, call_count)

      result = StepRunner.run(wp(run, CountingAction, "fetch", 0), %{})
      assert {:ok, %{"cached" => true}} = result
      assert :counters.get(call_count, 1) == 0, "wrapped module must not be called on resume"
    end

    test "does not insert a new StepRun row when step is already completed" do
      run = create_run()

      {:ok, sr} =
        Workflows.create_step_run(run, %{step_name: "fetch", step_index: 0, status: "running"})

      {:ok, _} = Workflows.complete_step_run(sr, %{value: "original"})

      StepRunner.run(wp(run, OkAction, "fetch", 0), %{})

      rows = Workflows.list_step_runs(run.id)
      assert length(rows) == 1, "must not create a duplicate StepRun on resume"
    end

    test "returns empty map when completed step has nil results" do
      run = create_run()

      {:ok, sr} =
        Workflows.create_step_run(run, %{step_name: "fetch", step_index: 0, status: "running"})

      Workflows.complete_step_run(sr, nil)

      assert {:ok, %{}} = StepRunner.run(wp(run, OkAction, "fetch", 0), %{})
    end

    test "runs normally when no completed StepRun exists" do
      run = create_run()
      assert {:ok, %{value: "done"}} = StepRunner.run(wp(run, OkAction, "fetch", 0), %{})

      [ar] = Workflows.list_step_runs(run.id)
      assert ar.status == "completed"
    end
  end

  describe "run/2 — cascade accumulation" do
    test "first step: no prior cascade → result contains cascade with this step only" do
      run = create_run()

      assert {:ok, result} = StepRunner.run(wp(run, OkAction, "step_a", 0), %{})
      assert result[:__cascade__] == %{"step_a" => %{value: "done"}}
    end

    test "second step: receives prior cascade → result extends it" do
      run = create_run()
      prior_cascade = %{"step_a" => %{value: "from_a"}}
      params = wp(run, OkAction, "step_b", 1) |> Map.put(:__cascade__, prior_cascade)

      assert {:ok, result} = StepRunner.run(params, %{})

      assert result[:__cascade__] == %{
               "step_a" => %{value: "from_a"},
               "step_b" => %{value: "done"}
             }
    end

    test "string-keyed __cascade__ (JSONB resume path) is read and extended" do
      run = create_run()
      prior_cascade = %{"step_a" => %{"value" => "from_a"}}
      params = wp(run, OkAction, "step_b", 1) |> Map.put("__cascade__", prior_cascade)

      assert {:ok, result} = StepRunner.run(params, %{})
      assert result[:__cascade__]["step_a"] == %{"value" => "from_a"}
      assert result[:__cascade__]["step_b"] == %{value: "done"}
    end

    test "failed step does not update the cascade" do
      run = create_run()
      prior_cascade = %{"step_a" => %{value: "from_a"}}
      params = wp(run, ErrorAction, "step_b", 1) |> Map.put(:__cascade__, prior_cascade)

      assert {:error, :test_failure} = StepRunner.run(params, %{})

      [ar] = Workflows.list_step_runs(run.id)
      assert ar.status == "failed"
      refute Map.has_key?(ar.errors || %{}, "__cascade__")
    end

    test "cascade is stored in StepRun results so resume recovers it" do
      run = create_run()
      prior_cascade = %{"step_a" => %{value: "from_a"}}
      params = wp(run, OkAction, "step_b", 1) |> Map.put(:__cascade__, prior_cascade)

      StepRunner.run(params, %{})

      [ar] = Workflows.list_step_runs(run.id)
      assert ar.results["__cascade__"]["step_a"] == %{"value" => "from_a"}
      assert ar.results["__cascade__"]["step_b"] == %{"value" => "done"}
    end

    test "scalar action result is returned without cascade or map index injection" do
      defmodule ScalarAction do
        @moduledoc false
        use Jido.Action, name: "scalar_action_aw", schema: []

        def run(_params, _context), do: {:ok, "scalar-result"}

        def on_before_validate_output(result), do: {:ok, %{value: result}}
        def on_after_validate_output(%{value: result}), do: {:ok, result}
      end

      run = create_run()

      params =
        run
        |> wp(ScalarAction, "scalar_step", 1)
        |> Map.put(:__cascade__, %{"previous" => %{value: "done"}})
        |> Map.put(:__map_index__, 7)

      assert {:ok, "scalar-result"} = StepRunner.run(params, %{})
    end

    test "wrapped module never sees __cascade__ in its params" do
      defmodule CascadeProbe do
        @moduledoc false
        use Jido.Action,
          name: "cascade_probe",
          schema: [input: [type: :any]],
          output_schema: [saw_cascade: [type: :boolean, required: true]]

        @behaviour Zaq.Engine.Workflows.Action
        @impl Zaq.Engine.Workflows.Action
        def on_success(result, _), do: {:ok, result}
        @impl Zaq.Engine.Workflows.Action
        def on_failure(_, _), do: :ok

        @impl true
        def run(params, _context) do
          saw = Map.has_key?(params, :__cascade__) or Map.has_key?(params, "__cascade__")
          {:ok, %{saw_cascade: saw}}
        end
      end

      run = create_run()
      params = wp(run, CascadeProbe, "probe", 0) |> Map.put(:__cascade__, %{"x" => %{v: 1}})

      assert {:ok, result} = StepRunner.run(params, %{})
      assert result[:saw_cascade] == false
    end
  end

  describe "run/2 — ConditionNotMet rescue" do
    test "StepRun is marked skipped, ConditionNotMet is re-raised" do
      defmodule ConditionRaisingAction do
        @moduledoc false
        use Jido.Action, name: "condition_raising_test_action_aw", schema: []

        def run(_params, _context) do
          raise Zaq.Engine.Workflows.Conditions.ConditionNotMet,
            condition_name: "test_cond",
            field: "status",
            op: "eq",
            actual: "open",
            expected: "closed"
        end
      end

      run = create_run()

      assert_raise ConditionNotMet, fn ->
        StepRunner.run(wp(run, ConditionRaisingAction, "cond_step", 0), %{})
      end

      [ar] = Workflows.list_step_runs(run.id)
      assert ar.status == "skipped"
      assert ar.results["field"] == "status"
      assert ar.results["op"] == "eq"
      assert ar.finished_at != nil
    end
  end

  describe "run/2 — waiting_for_human handling" do
    test "marks StepRun as 'waiting' and returns {:error, :waiting_for_human}" do
      run = create_run()

      assert {:error, :waiting_for_human} =
               StepRunner.run(wp(run, HumanInTheLoop, "hitl_step", 0), %{})

      [ar] = Workflows.list_step_runs(run.id)
      assert ar.status == "waiting"
      assert ar.step_name == "hitl_step"
    end

    test "does not mark StepRun as failed when step returns waiting_for_human" do
      run = create_run()
      StepRunner.run(wp(run, HumanInTheLoop, "review", 0), %{})

      [ar] = Workflows.list_step_runs(run.id)
      refute ar.status == "failed"
      assert ar.status == "waiting"
    end
  end

  describe "run/2 — retry idempotency (skip already-terminal step)" do
    test "returns error tuple without re-executing when step is already failed" do
      run = create_run()

      {:ok, sr} =
        Workflows.create_step_run(run, %{step_name: "draft", step_index: 1, status: "running"})

      {:ok, _} = Workflows.fail_step_run(sr, %{reason: "first attempt"})

      assert {:error, _} = StepRunner.run(wp(run, OkAction, "draft", 1), %{})

      rows = Workflows.list_step_runs(run.id)
      assert length(rows) == 1, "must not create a duplicate StepRun on retry"
    end

    test "does not call the wrapped module when step is already failed" do
      run = create_run()

      {:ok, sr} =
        Workflows.create_step_run(run, %{step_name: "draft", step_index: 1, status: "running"})

      {:ok, _} = Workflows.fail_step_run(sr, %{reason: "already done"})

      call_count = :counters.new(1, [])

      defmodule NeverCalledAction do
        @moduledoc false
        use Jido.Action, name: "never_called_action_aw", schema: []

        def run(_params, _context) do
          :counters.add(:persistent_term.get(:never_called_aw_counter), 1, 1)
          {:ok, %{called: true}}
        end
      end

      :persistent_term.put(:never_called_aw_counter, call_count)

      StepRunner.run(wp(run, NeverCalledAction, "draft", 1), %{})
      assert :counters.get(call_count, 1) == 0, "wrapped module must not be called on retry"
    end

    test "returns {:error, :condition_not_met} without re-executing when step is already skipped" do
      run = create_run()

      {:ok, sr} =
        Workflows.create_step_run(run, %{step_name: "edge", step_index: 0, status: "running"})

      {:ok, _} =
        Workflows.skip_step_run(sr, %{field: "count", op: "gt", actual: 0, expected: 5})

      assert {:error, :condition_not_met} = StepRunner.run(wp(run, OkAction, "edge", 0), %{})

      rows = Workflows.list_step_runs(run.id)
      assert length(rows) == 1, "must not create a duplicate StepRun"
    end

    test "returns {:error, :waiting_for_human} without re-executing when step is already waiting" do
      run = create_run()

      {:ok, sr} =
        Workflows.create_step_run(run, %{step_name: "hitl", step_index: 1, status: "running"})

      {:ok, _} = Workflows.wait_step_run(sr)

      assert {:error, :waiting_for_human} = StepRunner.run(wp(run, OkAction, "hitl", 1), %{})

      rows = Workflows.list_step_runs(run.id)
      assert length(rows) == 1, "must not create a duplicate StepRun"
    end
  end

  describe "run/2 — per-action timeout" do
    @hardcoded_email %{
      "message_id" => "test-001",
      "from" => %{"name" => "Alice", "address" => "alice@example.com"},
      "subject" => "Question about your service",
      "body_text" => "Hello, I have a question about your pricing."
    }

    defp timed_params(run, delay_ms, timeout_ms) do
      wp(run, DraftReplyStub, "draft", 0)
      |> Map.put(:emails, [@hardcoded_email])
      |> Map.put(:delay_ms, delay_ms)
      |> Map.put(:timeout_ms, timeout_ms)
    end

    test "fast path: step completes when action finishes before timeout" do
      run = create_run()
      params = timed_params(run, 0, 200)

      assert {:ok, result} = StepRunner.run(params, %{})
      assert is_list(result[:drafts])

      [ar] = Workflows.list_step_runs(run.id)
      assert ar.status == "completed"
    end

    test "slow path: returns {:error, :timeout} when action exceeds timeout" do
      run = create_run()
      params = timed_params(run, 250, 200)

      assert {:error, :timeout} = StepRunner.run(params, %{})
    end

    test "slow path: StepRun is marked failed with reason 'timeout'" do
      run = create_run()
      params = timed_params(run, 250, 200)

      StepRunner.run(params, %{})

      [ar] = Workflows.list_step_runs(run.id)
      assert ar.status == "failed"
      assert ar.errors["reason"] == "timeout"
      assert ar.finished_at != nil

      assert [%{"event" => "step_failed", "reason" => "timeout"}] = ar.logs
    end

    test "slow path: Logger.error is emitted on timeout" do
      run = create_run()
      params = timed_params(run, 250, 200)

      log =
        capture_log(fn ->
          StepRunner.run(params, %{})
        end)

      assert log =~ "[workflow] step timed out"
    end

    test "no timeout_ms in params: action runs directly without Task wrapping" do
      run = create_run()

      params =
        wp(run, DraftReplyStub, "draft", 0)
        |> Map.put(:emails, [@hardcoded_email])
        |> Map.put(:delay_ms, 0)

      assert {:ok, _} = StepRunner.run(params, %{})

      [ar] = Workflows.list_step_runs(run.id)
      assert ar.status == "completed"
    end
  end

  describe "run/2 — snapshotted context window" do
    setup do
      start_supervised!(ContextProbe)
      :ok
    end

    test "configured capacity overrides caller capacity without merging arbitrary settings" do
      settings = %{
        "context_window" => %{"max_context_tokens" => 32_000, "untrusted" => true},
        "actor" => %{"person_id" => 999},
        "skip_permissions" => true
      }

      {:ok, workflow} =
        Workflows.create_workflow(Map.put(@valid_workflow_attrs, :settings, settings))

      {:ok, run} = Workflows.create_run(workflow, @valid_source_event)

      assert {:ok, _} =
               StepRunner.run(wp(run, ContextCaptureAction, "search", 0), %{
                 context_window: %{max_context_tokens: 1_000, reserved: 100},
                 extra: "preserved"
               })

      context = ContextProbe.get_context()
      assert context.context_window == %{max_context_tokens: 32_000, reserved: 100}
      assert context.extra == "preserved"
      assert context.actor == nil
      assert context.skip_permissions == false
    end

    test "a non-map caller window uses the snapshot capacity and records a completed step" do
      {:ok, workflow} =
        Workflows.create_workflow(
          Map.put(@valid_workflow_attrs, :settings, %{
            "context_window" => %{"max_context_tokens" => 32_000}
          })
        )

      {:ok, run} = Workflows.create_run(workflow, @valid_source_event)

      assert {:ok, _} =
               StepRunner.run(wp(run, ContextCaptureAction, "search", 0), %{context_window: []})

      assert ContextProbe.get_context().context_window == %{max_context_tokens: 32_000}
      assert [step] = Workflows.list_step_runs(run.id)
      assert step.step_name == "search"
      assert step.status == "completed"
    end

    test "omission preserves an existing caller budget and does not invent one" do
      run = create_run()
      window = %{max_context_tokens: 8_000}

      assert {:ok, _} =
               StepRunner.run(wp(run, ContextCaptureAction, "with_budget", 0), %{
                 context_window: window
               })

      assert ContextProbe.get_context().context_window == window
      assert {:ok, _} = StepRunner.run(wp(run, ContextCaptureAction, "without_budget", 1), %{})
      refute Map.has_key?(ContextProbe.get_context(), :context_window)
    end

    test "resuming a reloaded run uses its snapshot after the workflow is edited" do
      nodes =
        for {name, index} <- [{"initial", 0}, {"next", 1}] do
          %{
            name: name,
            type: "action",
            module: inspect(ContextCaptureAction),
            params: %{},
            index: index
          }
        end

      {:ok, workflow} =
        Workflows.create_workflow(%{
          name: "Snapshot on resume",
          status: "active",
          nodes: nodes,
          edges: [%{from: "initial", to: "next"}],
          settings: %{"context_window" => %{"max_context_tokens" => 32_000}}
        })

      {:ok, run} = Workflows.create_run(workflow, @valid_source_event)
      assert {:ok, _} = StepRunner.run(wp(run, ContextCaptureAction, "initial", 0), %{})
      assert ContextProbe.get_context().context_window.max_context_tokens == 32_000

      {:ok, _} =
        Workflows.update_workflow(workflow, %{
          settings: %{"context_window" => %{"max_context_tokens" => 64_000}}
        })

      {:ok, _} = Workflows.update_run(run, %{status: "paused"})
      reloaded = Workflows.get_run!(run.id)
      assert {:ok, %{status: "completed"}} = Workflows.resume_run(reloaded)
      assert ContextProbe.get_context().step_name == "next"
      assert ContextProbe.get_context().context_window.max_context_tokens == 32_000
    end
  end

  describe "run/2 — context injection" do
    setup do
      start_supervised!(ContextProbe)
      :ok
    end

    test "injects run_id and step_name into context before calling mod.run/2" do
      run = create_run()
      StepRunner.run(wp(run, ContextCaptureAction, "ctx_step", 2), %{})

      ctx = ContextProbe.get_context()
      assert ctx.run_id == run.id
      assert ctx.step_name == "ctx_step"
    end

    test "merges with existing context keys" do
      run = create_run()
      StepRunner.run(wp(run, ContextCaptureAction, "ctx_step", 0), %{extra: "val"})

      ctx = ContextProbe.get_context()
      assert ctx.run_id == run.id
      assert ctx.extra == "val"
    end

    test "injects the source_event request into context as source_request" do
      source_event = %{
        "request" => %{"person" => %{"id" => 42}},
        "assigns" => %{"trigger_type" => "event"},
        "trace_id" => Ecto.UUID.generate()
      }

      run = create_run_with_source_event(source_event)
      StepRunner.run(wp(run, ContextCaptureAction, "ctx_step", 0), %{})

      ctx = ContextProbe.get_context()
      assert ctx.source_request["person"]["id"] == 42
      assert is_nil(ctx.actor)
    end

    test "skip_permissions is true only with the explicit persisted flag" do
      source_event = %{
        "request" => nil,
        "assigns" => %{"trigger_type" => "manual", "skip_permissions" => true},
        "trace_id" => Ecto.UUID.generate()
      }

      run = create_run_with_source_event(source_event)
      StepRunner.run(wp(run, ContextCaptureAction, "ctx_step", 0), %{})

      ctx = ContextProbe.get_context()
      assert ctx.skip_permissions == true
    end

    test "skip_permissions defaults to false for an unflagged, actorless run" do
      run = create_run()
      StepRunner.run(wp(run, ContextCaptureAction, "ctx_step", 0), %{})

      ctx = ContextProbe.get_context()
      assert ctx.skip_permissions == false
      assert is_nil(ctx.actor)
    end
  end

  describe "run/2 — fetch_history end-to-end authorization" do
    alias Zaq.Accounts.People
    alias Zaq.Agent.Tools.Accounts.History
    alias Zaq.Engine.Conversations

    defp person_with_conversation do
      {:ok, person} =
        People.create_person(%{
          full_name: "Wrapped Person",
          email: "wrapped#{System.unique_integer([:positive])}@example.com"
        })

      {:ok, conv} =
        Conversations.create_conversation(%{
          channel_type: "bo",
          channel_user_id: "u_#{System.unique_integer([:positive])}",
          person_id: person.id
        })

      {:ok, _} = Conversations.add_message(conv, %{role: "user", content: "hello"})
      {person, conv}
    end

    test "flagged machine run may target a person via params" do
      {person, conv} = person_with_conversation()

      source_event = %{
        "request" => nil,
        "assigns" => %{"trigger_type" => "manual", "skip_permissions" => true},
        "trace_id" => Ecto.UUID.generate()
      }

      run = create_run_with_source_event(source_event)

      assert {:ok, result} =
               StepRunner.run(
                 wp(run, History, "history", 0) |> Map.put(:person_id, person.id),
                 %{}
               )

      assert [%{id: conv_id}] = result.conversations
      assert conv_id == conv.id

      [step_run] = Workflows.list_step_runs(run.id)
      assert step_run.status == "completed"
    end

    test "actor-person run recalls the actor person's own conversations" do
      {person, conv} = person_with_conversation()

      source_event = %{
        "actor" => %{"person" => %{"id" => person.id}},
        "request" => %{},
        "assigns" => %{"trigger_type" => "event"},
        "trace_id" => Ecto.UUID.generate()
      }

      run = create_run_with_source_event(source_event)

      assert {:ok, result} = StepRunner.run(wp(run, History, "history", 0), %{})
      assert [%{id: conv_id}] = result.conversations
      assert conv_id == conv.id
    end

    test "actorless unflagged run is unauthorized and the step fails" do
      {person, _conv} = person_with_conversation()
      run = create_run()

      assert {:error, _} =
               StepRunner.run(
                 wp(run, History, "history", 0) |> Map.put(:person_id, person.id),
                 %{}
               )

      [step_run] = Workflows.list_step_runs(run.id)
      assert step_run.status == "failed"
    end
  end
end
