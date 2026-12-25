defmodule ZaqWeb.Live.BO.AI.WorkflowRunLiveTest do
  use ZaqWeb.ConnCase, async: true

  import Mox
  import Phoenix.LiveViewTest
  import Zaq.AccountsFixtures

  alias Zaq.Accounts
  alias Zaq.Engine.Api
  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.Step.Run, as: StepRun
  alias Zaq.Repo

  setup :verify_on_exit!

  setup %{conn: conn} do
    owner = self()
    user = user_fixture(%{username: "wf-run-test-#{System.unique_integer([:positive])}"})
    {:ok, user} = Accounts.change_password(user, %{password: "StrongPass1!"})
    stub(Zaq.NodeRouterMock, :find_node, fn _supervisor -> :services@localhost end)

    stub(Zaq.NodeRouterMock, :dispatch, fn event ->
      case event.request do
        %{module: mod, function: fun, args: args} when is_atom(mod) and is_atom(fun) ->
          %{event | response: apply(mod, fun, args)}

        %{action: action} when is_binary(action) ->
          Api.handle_event(event, :workflow, nil)

        {:broadcast, _topic, {:run_updated, %{id: id, status: "running"}}}
        when self() != owner ->
          send(owner, {:workflow_task_started, id, self()})
          event

        _ ->
          event
      end
    end)

    conn = init_test_session(conn, %{user_id: user.id})
    %{conn: conn, user: user}
  end

  # Observe the real engine's running broadcast, then wait for its task to exit
  # before releasing SQL ownership. No production notification or fake run needed.
  defp await_workflow_task(run_id) do
    assert_receive {:workflow_task_started, ^run_id, task}, 5_000
    monitor = Process.monitor(task)
    assert_receive {:DOWN, ^monitor, :process, ^task, reason}, 5_000
    assert reason in [:normal, :noproc]
  end

  @valid_node %{
    name: "fetch",
    type: "action",
    module: "Zaq.Engine.Workflows.Test.InboxWithResults",
    params: %{},
    index: 0
  }
  @valid_source_event %{
    "request" => nil,
    "assigns" => %{"trigger_type" => "manual"},
    "trace_id" => Ecto.UUID.generate()
  }

  defp workflow_fixture(attrs) do
    {:ok, w} =
      Workflows.create_workflow(
        Map.merge(%{name: "Run Workflow", status: "draft", nodes: [@valid_node]}, attrs)
      )

    w
  end

  defp run_fixture(workflow, attrs \\ %{}) do
    {:ok, run} = Workflows.create_run(workflow, @valid_source_event)
    # Start as "running" so the LiveView does not fire start_run in a background
    # Task that would fail to acquire the test sandbox connection.
    {:ok, run} = Workflows.update_run(run, Map.merge(%{status: "running"}, attrs))
    run
  end

  defp step_run_fixture(run, attrs) do
    StepRun
    |> struct()
    |> StepRun.changeset(
      Map.merge(
        %{
          workflow_run_id: run.id,
          step_name: "fetch",
          step_index: 0,
          status: "completed",
          logs: [],
          started_at: DateTime.utc_now(),
          finished_at: DateTime.utc_now()
        },
        attrs
      )
    )
    |> Repo.insert!()
  end

  describe "mount" do
    test "requires a BO session before showing stored document processing inputs" do
      workflow = workflow_fixture(%{})
      run = run_fixture(workflow, %{status: "completed"})

      step_run_fixture(run, %{
        input: %{"record" => %{"content" => "Private workflow document"}},
        results: %{"content" => "Private converted Markdown"}
      })

      conn = get(build_conn(), ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      assert redirected_to(conn) == ~p"/bo/login"
      refute conn.resp_body =~ "Private workflow document"
      refute conn.resp_body =~ "Private converted Markdown"
    end

    test "renders run status badge and short run ID in page", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow)

      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      short_id = String.slice(run.id, 0, 8)
      assert html =~ short_id
      assert html =~ run.status
    end

    test "renders breadcrumb with workflow name", %{conn: conn} do
      workflow = workflow_fixture(%{name: "Breadcrumb Workflow", nodes: [@valid_node]})
      run = run_fixture(workflow)

      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      assert html =~ "Breadcrumb Workflow"
      assert html =~ "Workflows"
    end

    test "renders 'Execution Path' section heading", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow)

      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      assert html =~ "Execution Path"
    end

    test "renders SVG dag in Execution Path when workflow has nodes", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow)

      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      assert html =~ "<svg"
    end

    test "renders step cards for each step_run", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow)
      step_run_fixture(run, %{step_name: "fetch", step_index: 0, status: "completed"})

      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      assert html =~ "fetch"
    end

    test "shows step name and status badge per step", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow)
      step_run_fixture(run, %{step_name: "fetch", step_index: 0, status: "completed"})

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      # Cards are hidden until a node is selected.
      render_click(view, "select_step", %{"step_name" => "fetch"})
      html = render(view)

      assert html =~ "fetch"
      assert html =~ "completed"
    end

    test "shows log entries for a step with logs", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow)

      step_run_fixture(run, %{
        step_name: "fetch",
        step_index: 0,
        status: "completed",
        logs: [%{"event" => "step_ok", "duration_ms" => 42, "reason" => "Processing item"}]
      })

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      render_click(view, "select_step", %{"step_name" => "fetch"})
      html = render(view)

      assert html =~ "step_ok"
      assert html =~ "Processing item"
    end

    test "shows error panel for a failed step", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow)

      step_run_fixture(run, %{
        step_name: "fetch",
        step_index: 0,
        status: "failed",
        errors: %{"reason" => "timeout"}
      })

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      render_click(view, "select_step", %{"step_name" => "fetch"})
      html = render(view)

      assert html =~ "Error"
      assert html =~ "timeout"
    end

    test "shows inspected error payload when a failed step has no message or reason", %{
      conn: conn
    } do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow, %{status: "failed"})

      step_run_fixture(run, %{
        step_name: "fetch",
        step_index: 0,
        status: "failed",
        errors: %{"details" => %{"code" => "odd_shape"}}
      })

      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      assert html =~ "odd_shape"
    end

    test "renders failed-run summary with failed step messages", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow, %{status: "failed"})

      step_run_fixture(run, %{
        step_name: "fetch",
        step_index: 0,
        status: "failed",
        errors: %{"message" => "provider unavailable"}
      })

      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      assert html =~ "1 step failed"
      assert html =~ "fetch"
      assert html =~ "provider unavailable"
    end

    test "renders build failure summary when no step ran", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})

      run =
        run_fixture(workflow, %{
          status: "failed",
          log_summary: %{"error" => "unknown module Zaq.Missing"}
        })

      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      assert html =~ "Run failed before any step executed"
      assert html =~ "unknown module Zaq.Missing"
    end

    test "renders unmet edge condition on an incomplete run", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow, %{status: "incomplete"})

      step_run_fixture(run, %{
        step_name: "check_last_message__to__notify__edge",
        step_index: 1,
        status: "skipped",
        results: %{
          "field" => "message_count",
          "op" => "gt",
          "actual" => "0",
          "expected" => "0"
        }
      })

      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      assert html =~ "Run Incomplete"
      assert html =~ "Condition not met"
      assert html =~ "check_last_message → notify"
      assert html =~ "Expected message_count to be greater than 0, but it was 0."
    end

    test "surfaces the unreached condition gate and its actual value", %{conn: conn} do
      # Mirrors a lead-email recency gate on total.last_message_date the run
      # never reached. The banner must name where it stopped, the gate, the actual
      # value it hinges on (resolved from build_history's output), and what never ran.
      workflow =
        workflow_fixture(%{
          nodes: [
            %{
              name: "build_history",
              type: "action",
              module: "Zaq.Engine.Workflows.Test.Noop",
              params: %{},
              index: 0
            },
            %{
              name: "check_last_message_date",
              type: "action",
              module: "Zaq.Agent.Tools.Workflow.Condition",
              params: %{
                "input" => "build_history.metadata",
                "on_fail" => "continue",
                "conditions" => [
                  %{
                    "key" => "total.last_message_date",
                    "type" => "datetime",
                    "op" => "gte",
                    "value" => %{"from" => "now", "minutes" => -5}
                  }
                ]
              },
              index: 1
            },
            %{
              name: "notify",
              type: "action",
              module: "Zaq.Engine.Workflows.Test.Noop",
              params: %{},
              index: 2
            }
          ],
          edges: [
            %{from: "build_history", to: "check_last_message_date", mapping: %{"row" => "x"}},
            %{
              from: "check_last_message_date",
              to: "notify",
              condition: %{"field" => "passed", "op" => "eq", "value" => false}
            }
          ]
        })

      run = run_fixture(workflow, %{status: "incomplete"})

      step_run_fixture(run, %{
        step_name: "build_history",
        step_index: 0,
        status: "completed",
        results: %{"metadata" => %{"total" => %{"last_message_date" => nil}}}
      })

      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      assert html =~ "Run Incomplete"
      assert html =~ "Execution stopped after"
      assert html =~ "build_history"
      assert html =~ "check_last_message_date"
      assert html =~ "condition gate"
      assert html =~ "total.last_message_date must be on or after now"
      assert html =~ "current value: null"
      assert html =~ "Steps never reached"
    end

    test "renders start input card when the virtual start node is selected", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow)

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")
      html = render_click(view, "select_step", %{"step_name" => "start"})

      assert is_binary(html)
      assert html =~ "start"
    end

    test "renders condition gate descriptions for plain, date, empty and fallback operators", %{
      conn: conn
    } do
      workflow =
        workflow_fixture(%{
          nodes: [
            %{
              name: "source",
              type: "action",
              module: "Zaq.Engine.Workflows.Test.Noop",
              params: %{},
              index: 0
            },
            %{
              name: "gate",
              type: "action",
              module: "Zaq.Agent.Tools.Workflow.Condition",
              params: %{
                "input" => "source.payload",
                "conditions" => [
                  %{"key" => "score", "op" => "eq", "value" => 7},
                  %{"key" => "score", "op" => "neq", "value" => 8},
                  %{"key" => "score", "op" => "gte", "value" => 4},
                  %{"key" => "score", "op" => "lt", "value" => 10},
                  %{"key" => "score", "op" => "lte", "value" => 10},
                  %{"key" => "score.missing", "op" => "eq", "value" => 1},
                  %{"key" => "state", "op" => "in", "value" => ["new", "open"]},
                  %{"key" => "empty_field", "op" => "empty"},
                  %{"key" => "name", "op" => "not_empty"},
                  %{"key" => "due", "type" => "date", "op" => "gt", "value" => "2026-01-01"},
                  %{"key" => "due", "type" => "date", "op" => "lt", "value" => "2026-12-31"},
                  %{"key" => "due", "type" => "date", "op" => "lte", "value" => "2026-12-31"},
                  %{"key" => "due", "type" => "date", "op" => "eq", "value" => "2026-07-12"},
                  %{"key" => "due", "type" => "date", "op" => "neq", "value" => "2026-07-13"},
                  %{
                    "key" => "window",
                    "type" => "datetime",
                    "op" => "gte",
                    "value" => %{"from" => "now"}
                  }
                ]
              },
              index: 1
            }
          ],
          edges: [%{from: "source", to: "gate"}]
        })

      run = run_fixture(workflow, %{status: "incomplete"})

      # Historical snapshots may contain rule operators no longer accepted at save time.
      snapshots =
        update_in(run.steps_snapshot, ["nodes", Access.at(1), "params", "conditions"], fn rules ->
          rules ++
            [
              %{"key" => "custom", "op" => "matches", "value" => "x"},
              %{"key" => "due", "type" => "date", "op" => "matches", "value" => "2026"}
            ]
        end)

      run = run |> Ecto.Changeset.change(steps_snapshot: snapshots) |> Repo.update!()

      step_run_fixture(run, %{
        step_name: "source",
        step_index: 0,
        status: "completed",
        results: %{
          "payload" => %{
            "score" => 5,
            "state" => "closed",
            "custom" => %{"nested" => true},
            "empty_field" => nil,
            "name" => "",
            "due" => "2026-06-01"
          }
        }
      })

      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      assert html =~ "score must equal 7"
      assert html =~ "score must not equal 8"
      assert html =~ "score must be at least 4"
      assert html =~ "score must be less than 10"
      assert html =~ "score must be at most 10"
      assert html =~ "score.missing must equal 1"
      assert html =~ "state must be one of"
      assert html =~ "custom must satisfy matches"
      assert html =~ "empty_field must be empty"
      assert html =~ "name must not be empty"
      assert html =~ "due must be after"
      assert html =~ "due must be before"
      assert html =~ "due must be on or before"
      assert html =~ "due must be"
      assert html =~ "due must not be"
      assert html =~ "due must satisfy matches"
      assert html =~ "window must be on or after now"
      assert html =~ "current value: 5"
      assert html =~ "current value: %{"
    end

    test "falls back when agent metadata lookup returns a non-map response", %{conn: conn} do
      workflow =
        workflow_fixture(%{
          nodes: [
            %{
              name: "ask_agent",
              type: "action",
              module: "Zaq.Agent.Tools.Workflow.RunAgent",
              params: %{"agent_id" => 123, "input" => "hi"},
              index: 0
            }
          ]
        })

      run = run_fixture(workflow)

      stub(Zaq.NodeRouterMock, :dispatch, fn event ->
        case event.request do
          %{module: Zaq.Agent, function: :get_agents_by_ids} ->
            %{event | response: :not_found}

          %{module: mod, function: fun, args: args} when is_atom(mod) and is_atom(fun) ->
            %{event | response: apply(mod, fun, args)}

          %{action: action} when is_binary(action) ->
            Api.handle_event(event, :workflow, nil)

          _ ->
            event
        end
      end)

      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      assert html =~ "ask_agent"
    end

    test "falls back when agent metadata lookup raises", %{conn: conn} do
      workflow =
        workflow_fixture(%{
          nodes: [
            %{
              name: "ask_agent",
              type: "action",
              module: "Zaq.Agent.Tools.Workflow.RunAgent",
              params: %{"agent_id" => 456, "input" => "hi"},
              index: 0
            }
          ]
        })

      run = run_fixture(workflow)

      stub(Zaq.NodeRouterMock, :dispatch, fn event ->
        case event.request do
          %{module: Zaq.Agent, function: :get_agents_by_ids} ->
            raise "agent lookup failed"

          %{module: mod, function: fun, args: args} when is_atom(mod) and is_atom(fun) ->
            %{event | response: apply(mod, fun, args)}

          %{action: action} when is_binary(action) ->
            Api.handle_event(event, :workflow, nil)

          _ ->
            event
        end
      end)

      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      assert html =~ "ask_agent"
    end

    test "renders unmet conditions from atom-key results and fallback edge labels", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow, %{status: "incomplete"})

      step_run_fixture(run, %{
        step_name: "plain_edge_name",
        step_index: 1,
        status: "skipped",
        results: %{field: "status", op: "neq", actual: ~s("closed"), expected: ~s("open")}
      })

      for {op, sentence} <- [
            {"eq", "Expected count to equal 3, but it was 2."},
            {"lt", "Expected count to be less than 3, but it was 4."},
            {"gte", "Expected count to be at least 3, but it was 2."},
            {"lte", "Expected count to be at most 3, but it was 4."},
            {"not_empty", "Expected name to be present, but it was nil."},
            {"empty", "Expected name to be empty, but it was \"Jad\"."},
            {"in", "Expected status to be one of [\"open\"], but it was \"closed\"."},
            {"matches", "Expected status to satisfy matches \"open\", but it was \"closed\"."}
          ] do
        step_run_fixture(run, %{
          step_name: "source__to__#{op}__edge",
          step_index: 2,
          status: "skipped",
          results: %{
            "field" =>
              cond do
                op in ["not_empty", "empty"] -> "name"
                op in ["in", "matches"] -> "status"
                true -> "count"
              end,
            "op" => op,
            "actual" =>
              case op do
                "lt" -> "4"
                "lte" -> "4"
                "not_empty" -> "nil"
                "empty" -> ~s("Jad")
                "in" -> ~s("closed")
                "matches" -> ~s("closed")
                _ -> "2"
              end,
            "expected" =>
              case op do
                "in" -> ~s(["open"])
                "matches" -> ~s("open")
                _ -> "3"
              end
          }
        })

        assert sentence
      end

      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      assert html =~ "plain_edge_name"

      assert html =~
               "Expected status to not equal &quot;open&quot;, but it was &quot;closed&quot;."

      assert html =~ "Expected count to equal 3, but it was 2."
      assert html =~ "Expected count to be less than 3, but it was 4."
      assert html =~ "Expected count to be at least 3, but it was 2."
      assert html =~ "Expected count to be at most 3, but it was 4."
      assert html =~ "Expected name to be present, but it was nil."
      assert html =~ "Expected name to be empty, but it was &quot;Jad&quot;."

      assert html =~
               "Expected status to be one of [&quot;open&quot;], but it was &quot;closed&quot;."

      assert html =~
               "Expected status to satisfy matches &quot;open&quot;, but it was &quot;closed&quot;."
    end

    test "renders a condition gate with non-reference input as null current value", %{conn: conn} do
      workflow =
        workflow_fixture(%{
          nodes: [
            %{
              name: "gate",
              type: "action",
              module: "Zaq.Agent.Tools.Workflow.Condition",
              params: %{
                "input" => %{"not" => "a dotted ref"},
                "conditions" => [%{"key" => "value", "op" => "gt", "value" => nil}]
              },
              index: 0
            }
          ]
        })

      run = run_fixture(workflow, %{status: "incomplete"})

      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      assert html =~ "value must be greater than empty"
      assert html =~ "current value: null"
    end

    test "redirects to workflow detail if run_id is invalid", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      fake_run_id = Ecto.UUID.generate()

      assert {:error, {:live_redirect, %{to: path}}} =
               live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{fake_run_id}")

      assert path == "/bo/workflows/#{workflow.id}"
    end
  end

  describe "agent trace panel on a step card" do
    test "child snapshots preserve manual selection while newly running steps still focus", %{
      conn: conn
    } do
      nodes = [
        @valid_node,
        %{@valid_node | name: "active", index: 1},
        %{@valid_node | name: "next", index: 2}
      ]

      workflow =
        workflow_fixture(%{
          nodes: nodes,
          edges: [
            %{from: "fetch", to: "active"},
            %{from: "active", to: "next"}
          ]
        })

      run = run_fixture(workflow)
      prior = step_run_fixture(run, %{results: %{"output" => "previous output"}})

      active =
        step_run_fixture(run, %{
          step_name: "active",
          step_index: 1,
          status: "running",
          finished_at: nil
        })

      {:ok, view, _} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")
      render_click(view, "select_step", %{"step_name" => "fetch"})
      assert has_element?(view, "#step-output-#{prior.id}")

      for kind <- ["tool_started", "tool_completed"] do
        trace = %{
          "id" => kind,
          "kind" => kind,
          "tool_call_id" => "child",
          "data" => %{"origin" => "zaq_action", "outcome" => "succeeded"}
        }

        send(view.pid, {:step_updated, %{active | trace_events: [trace]}})
        assert has_element?(view, "#step-output-#{prior.id}")
      end

      next =
        step_run_fixture(run, %{
          step_name: "next",
          step_index: 2,
          status: "running",
          input: %{"target" => "next"},
          finished_at: nil
        })

      send(view.pid, {:step_updated, next})
      assert has_element?(view, "#step-input-#{next.id}")
      refute has_element?(view, "#step-output-#{prior.id}")
    end

    test "paused child evidence stays unknown after reload and does not contaminate the resumed row",
         %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow)
      step = step_run_fixture(run, %{status: "running", finished_at: nil})

      trace = %{
        "id" => "start",
        "kind" => "tool_started",
        "tool_call_id" => "paused-child",
        "tool_name" => "paused_lookup",
        "data" => %{
          "origin" => "zaq_action",
          "invocation_path" => ["workflow_step:#{step.id}", Ecto.UUID.generate()],
          "parent_id" => "workflow_step:#{step.id}"
        }
      }

      step |> StepRun.changeset(%{trace_events: [trace]}) |> Repo.update!()
      assert {:ok, paused_run} = Workflows.pause_run(run)

      {:ok, view, _} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")
      render_click(view, "select_step", %{"step_name" => "fetch"})
      assert element(view, "[data-testid=trace-row-paused-child]") |> render() =~ "Unknown"

      {:ok, _} = Workflows.update_run(paused_run, %{status: "running"})
      {:ok, resumed} = Workflows.create_step_run(run, %{step_name: "fetch", step_index: 0})

      resumed_trace = %{
        trace
        | "id" => "resumed-start",
          "tool_call_id" => "resumed-child",
          "data" =>
            Map.merge(trace["data"], %{
              "parent_id" => "workflow_step:#{resumed.id}",
              "invocation_path" => ["workflow_step:#{resumed.id}", Ecto.UUID.generate()]
            })
      }

      resumed |> StepRun.changeset(%{trace_events: [resumed_trace]}) |> Repo.update!()
      {:ok, refreshed, _} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")
      assert element(refreshed, "[data-testid=trace-row-paused-child]") |> render() =~ "Unknown"
      assert element(refreshed, "[data-testid=trace-row-resumed-child]") |> render() =~ "Running"
    end

    for status <- ["failed", "failed_fatal"] do
      test "#{status} step retains expandable agent evidence on reload", %{conn: conn} do
        workflow = workflow_fixture(%{nodes: [@valid_node]})
        run = run_fixture(workflow, %{status: "failed"})

        step =
          step_run_fixture(run, %{
            status: unquote(status),
            errors: %{"reason" => "agent_failed::provider_rate_limited"},
            results: %{
              "agent" => %{"name" => "Workflow diagnostic agent"},
              "model" => "fixture-model",
              "trace" => [
                %{
                  "id" => "native.failed.root",
                  "type" => "tool_call",
                  "invocation_path" => ["native.failed.root"],
                  "outcome" => "succeeded"
                },
                %{
                  "id" => "known-child",
                  "type" => "tool_call",
                  "origin" => "zaq_action",
                  "parent_id" => "native.failed.root",
                  "invocation_path" => ["native.failed.root", Ecto.UUID.generate()],
                  "outcome" => "succeeded",
                  "response" => %{"observed" => 42}
                }
              ]
            }
          })

        {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")
        render_click(view, "select_step", %{"step_name" => "fetch"})
        assert has_element?(view, "[data-testid=agent-trace-panel-#{step.id}]")
        assert render(view) =~ "fixture-model"
        assert render(view) =~ "Succeeded"
        refute has_element?(view, "#step-output-#{step.id}")

        assert render_click(view, "toggle_step_trace_details", %{
                 "step_run_id" => step.id,
                 "trace_id" => "known-child"
               }) =~ "trace-details-known-child"

        {:ok, reloaded, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")
        render_click(reloaded, "select_step", %{"step_name" => "fetch"})
        assert has_element?(reloaded, "[data-testid=agent-trace-panel-#{step.id}]")
      end
    end

    test "step children expand and survive reload and delayed active snapshots without changing the broadcast contract",
         %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow)
      step = step_run_fixture(run, %{step_name: "fetch", status: "completed"})
      root = "workflow_step:#{step.id}"

      start = %{
        "id" => "start",
        "kind" => "tool_started",
        "tool_call_id" => "child",
        "tool_name" => "nested_lookup",
        "data" => %{
          "origin" => "zaq_action",
          "invocation_path" => [root, "a"],
          "parent_id" => root,
          "arguments" => %{"query" => "example"}
        }
      }

      done = %{
        start
        | "id" => "done",
          "kind" => "tool_completed",
          "data" =>
            Map.merge(start["data"], %{
              "outcome" => "succeeded",
              "result" => ["ok", %{"value" => 42}, []]
            })
      }

      step = step |> StepRun.changeset(%{trace_events: [start, done]}) |> Repo.update!()
      {:ok, view, _} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")
      render_click(view, "select_step", %{"step_name" => "fetch"})
      assert has_element?(view, "[data-testid=workflow-action-traces-#{step.id}]")

      assert render_click(view, "toggle_step_trace_details", %{
               "step_run_id" => step.id,
               "trace_id" => "child"
             }) =~ "trace-details-child"

      Phoenix.PubSub.broadcast(
        Zaq.PubSub,
        "workflow_run:#{run.id}",
        {:step_updated, %{step | status: "running", trace_events: [start]}}
      )

      html = render(view)
      assert html =~ "Succeeded"
      assert html =~ "trace-details-child"
      assert html =~ "completed"
      {:ok, refreshed, _} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")
      render_click(refreshed, "select_step", %{"step_name" => "fetch"})
      assert render(refreshed) =~ "Succeeded"
    end

    test "renders agent/model/trace detail for a step whose results carry them", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow)

      step_run_fixture(run, %{
        step_name: "fetch",
        step_index: 0,
        status: "completed",
        results: %{
          "output" => "hi",
          "trace" => [%{"id" => "t1", "type" => "content"}],
          "agent" => %{"name" => "Bot"},
          "model" => "gpt-4"
        }
      })

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")
      render_click(view, "select_step", %{"step_name" => "fetch"})
      html = render(view)

      assert html =~ "data-testid=\"agent-trace-panel-"
      assert html =~ "Bot"
      assert html =~ "gpt-4"
      assert html =~ "Traces (1)"
    end

    test "omits the panel for a step whose results carry no agent/trace data", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow)

      step_run_fixture(run, %{
        step_name: "fetch",
        step_index: 0,
        status: "completed",
        results: %{"output" => "done"}
      })

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")
      render_click(view, "select_step", %{"step_name" => "fetch"})
      html = render(view)

      refute html =~ "data-testid=\"agent-trace-panel-"
    end

    test "expands a trace row's JSON on click, scoped to its own step", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow)

      step_run =
        step_run_fixture(run, %{
          step_name: "fetch",
          step_index: 0,
          status: "completed",
          results: %{"output" => "hi", "trace" => [%{"id" => "t1", "type" => "content"}]}
        })

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")
      render_click(view, "select_step", %{"step_name" => "fetch"})

      html =
        render_click(view, "toggle_step_trace_details", %{
          "step_run_id" => step_run.id,
          "trace_id" => "t1"
        })

      assert html =~ "data-testid=\"trace-details-t1\""
      assert html =~ "Copy trace JSON"
    end

    test "copy_message pushes a clipboard event with the given text", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow)

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      render_click(view, "copy_message", %{"text" => "hello"})

      assert_push_event(view, "clipboard", %{text: "hello"})
    end
  end

  @ok_module "Zaq.Engine.Workflows.Test.OkAction"
  @hitl_module "Zaq.Engine.Workflows.Steps.HumanInTheLoop"

  defp hitl_workflow_fixture do
    {:ok, wf} =
      Workflows.create_workflow(%{
        name: "hitl-live-#{System.unique_integer()}",
        status: "active",
        nodes: [
          %{name: "step_a", type: "action", module: @ok_module, params: %{}, index: 0},
          %{name: "hitl", type: "action", module: @hitl_module, params: %{}, index: 1}
        ],
        edges: [%{from: "step_a", to: "hitl"}]
      })

    wf
  end

  defp hitl_workflow_with_message_fixture do
    {:ok, wf} =
      Workflows.create_workflow(%{
        name: "hitl-msg-#{System.unique_integer()}",
        status: "active",
        nodes: [
          %{name: "step_a", type: "action", module: @ok_module, params: %{}, index: 0},
          %{
            name: "hitl",
            type: "action",
            module: @hitl_module,
            params: %{"message" => "Please review before proceeding."},
            index: 1
          }
        ],
        edges: [%{from: "step_a", to: "hitl"}]
      })

    wf
  end

  defp waiting_run_fixture(workflow) do
    {:ok, run} = Workflows.create_run(workflow, @valid_source_event)
    {:ok, waiting_run} = Workflows.start_run(run)
    assert waiting_run.status == "waiting"
    waiting_run
  end

  describe "HITL approve/reject" do
    test "review buttons stay disabled when there is no pending approval", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow, %{status: "waiting"})

      {:ok, view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      assert html =~ "phx-click=\"approve_step\""
      assert html =~ "phx-click=\"reject_step\""
      assert has_element?(view, "button[phx-click='approve_step'][disabled]")
      assert has_element?(view, "button[phx-click='reject_step'][disabled]")
    end

    test "approve button does not render when run is running", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow)

      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      refute html =~ "phx-click=\"approve_step\""
    end

    test "clicking approve_step dispatches approval and updates run status", %{conn: conn} do
      workflow = hitl_workflow_fixture()
      waiting_run = waiting_run_fixture(workflow)

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{waiting_run.id}")

      view |> element("button[phx-click='approve_step']") |> render_click()

      html = render(view)
      assert html =~ "completed"
    end

    test "clicking reject_step dispatches rejection and updates run status", %{conn: conn} do
      workflow = hitl_workflow_fixture()
      waiting_run = waiting_run_fixture(workflow)

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{waiting_run.id}")

      view |> element("button[phx-click='reject_step']") |> render_click()

      html = render(view)
      assert html =~ "failed"
    end

    test "a delayed review click keeps its original approval ID", %{conn: conn} do
      workflow =
        workflow_fixture(%{
          status: "active",
          nodes: [
            %{name: "first", type: "action", module: @hitl_module, params: %{}, index: 0},
            %{name: "second", type: "action", module: @hitl_module, params: %{}, index: 1}
          ],
          edges: [%{from: "first", to: "second"}]
        })

      run = waiting_run_fixture(workflow)
      first = Workflows.get_pending_approval(run.id)
      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      assert has_element?(
               view,
               "button[phx-click='approve_step'][phx-value-approval_id='#{first.id}']"
             )

      view |> element("button[phx-click='approve_step']") |> render_click()

      second = Workflows.get_pending_approval(run.id)
      assert second.step_name == "second"
      send(view.pid, {:run_updated, Workflows.get_run!(run.id)})

      assert has_element?(
               view,
               "button[phx-click='reject_step'][phx-value-approval_id='#{second.id}']"
             )

      assert render_click(view, "reject_step", %{"approval_id" => first.id}) =~
               "Failed to reject run."

      assert Workflows.get_pending_approval(run.id).id == second.id
    end
  end

  describe "live PubSub updates" do
    test "broadcasting {:batch_progress, step_name, progress} updates view without crashing", %{
      conn: conn
    } do
      workflow =
        workflow_fixture(%{
          nodes: [
            %{
              name: "batch_step",
              type: "action",
              module: "Zaq.Agent.Tools.Workflow.Batch",
              params: %{
                "batch_size" => 2,
                "process" => [
                  %{
                    "name" => "categorize",
                    "type" => "action",
                    "module" => "Zaq.Engine.Workflows.Test.CategorizeBySize",
                    "params" => %{}
                  }
                ]
              },
              index: 0
            }
          ]
        })

      run = run_fixture(workflow)
      step_run_fixture(run, %{step_name: "batch_step", step_index: 0, status: "running"})
      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      Phoenix.PubSub.broadcast(
        Zaq.PubSub,
        "workflow_run:#{run.id}",
        {:batch_progress, "batch_step",
         %{current_chunk: 2, total_chunks: 4, successful_chunks: 1, failed_chunks: 1}}
      )

      html = render(view)
      assert html =~ run.status
    end

    test "broadcasting {:iterate_progress, step_name, progress} updates view without crashing", %{
      conn: conn
    } do
      # The node module is incidental — this test only needs a viewable run to
      # prove the LiveView tolerates a legacy `{:iterate_progress, …}` broadcast
      # without crashing. (Iterate was deleted in Task 8; the `map` model no longer
      # emits iterate_progress at all.)
      workflow = workflow_fixture(%{nodes: [@valid_node]})

      run = run_fixture(workflow)
      step_run_fixture(run, %{step_name: "iterate_step", step_index: 0, status: "running"})
      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      Phoenix.PubSub.broadcast(
        Zaq.PubSub,
        "workflow_run:#{run.id}",
        {:iterate_progress, "iterate_step", %{current_item: 3, total_items: 7, current_step: 0}}
      )

      html = render(view)
      assert html =~ run.status
    end

    test "broadcasting {:run_updated, run} updates run status on page", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow)

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      updated_run = %{run | status: "completed"}
      Phoenix.PubSub.broadcast(Zaq.PubSub, "workflow_run:#{run.id}", {:run_updated, updated_run})

      html = render(view)
      assert html =~ "completed"
    end

    test "broadcasting {:step_updated, step_run} adds the step to the page", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow)

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      step_run = step_run_fixture(run, %{step_name: "fetch", step_index: 0, status: "running"})

      Phoenix.PubSub.broadcast(Zaq.PubSub, "workflow_run:#{run.id}", {:step_updated, step_run})

      html = render(view)
      assert html =~ "fetch"
    end

    test "broadcasting {:step_updated, step_run} updates an existing step on the page", %{
      conn: conn
    } do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow)
      step_run = step_run_fixture(run, %{step_name: "fetch", step_index: 0, status: "running"})

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      updated_step = %{step_run | status: "completed"}

      Phoenix.PubSub.broadcast(
        Zaq.PubSub,
        "workflow_run:#{run.id}",
        {:step_updated, updated_step}
      )

      html = render(view)
      assert html =~ "completed"
    end

    test "broadcasting {:run_updated} with non-waiting status clears approval", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow, %{status: "waiting"})

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      completed_run = %{run | status: "completed"}

      Phoenix.PubSub.broadcast(
        Zaq.PubSub,
        "workflow_run:#{run.id}",
        {:run_updated, completed_run}
      )

      html = render(view)
      assert html =~ "completed"
    end

    test "broadcasting {:run_updated} with waiting status refreshes approval details", %{
      conn: conn
    } do
      workflow = hitl_workflow_with_message_fixture()
      waiting_run = waiting_run_fixture(workflow)
      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{waiting_run.id}")

      Phoenix.PubSub.broadcast(
        Zaq.PubSub,
        "workflow_run:#{waiting_run.id}",
        {:run_updated, %{waiting_run | status: "waiting"}}
      )

      assert render(view) =~ "Please review before proceeding."
    end

    test "tick message updates the now assign without crashing", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow)

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      send(view.pid, :tick)
      assert render(view) =~ run.status
    end

    test "unknown info messages are ignored", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow)

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      send(view.pid, :unexpected_message)
      assert render(view) =~ run.status
    end

    test "handle_info {:start_run, run} fires without crashing", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow)

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      send(view.pid, {:start_run, run})
      assert render(view) =~ run.status
    end
  end

  describe "map aggregate rendering (Part 3, Step 9)" do
    @map_node %{
      name: "m",
      type: "map",
      params: %{
        "over" => "items",
        "body" => [
          %{
            "name" => "ok",
            "type" => "action",
            "module" => "Zaq.Engine.Workflows.Test.OkAction",
            "params" => %{}
          }
        ]
      },
      index: 0
    }

    # `map` is an internal lowering target, not an authorable type, so it cannot go
    # through `create_workflow`'s changeset. The run view renders it from the run's
    # `steps_snapshot` (where `Batch` lowering puts it), so we insert the carrier
    # workflow as a struct to reach that snapshot.
    defp map_workflow_fixture do
      Repo.insert!(%Workflows.Workflow{
        name: "Map Run Workflow",
        status: "active",
        nodes: [struct(Workflows.Step.Node, @map_node)],
        edges: []
      })
    end

    defp map_run_with_rows(conn, workflow) do
      run = run_fixture(workflow)

      # Aggregate row (MapCollect output): 2 ok, 1 failed.
      step_run_fixture(run, %{
        step_name: "m",
        step_index: 0,
        status: "completed",
        results: %{
          "results" => [%{"index" => 0}, %{"index" => 2}],
          "errors" => [%{"index" => 1, "reason" => "boom"}],
          "count" => 3
        }
      })

      # The per-fork failure row for item 1.
      step_run_fixture(run, %{
        step_name: "m/ok[1]",
        step_index: 0,
        status: "failed_fatal",
        errors: %{"reason" => "boom"}
      })

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")
      render_click(view, "select_step", %{"step_name" => "m"})
    end

    test "renders the aggregate node with ok/failed counts", %{conn: conn} do
      workflow = map_workflow_fixture()
      html = map_run_with_rows(conn, workflow)

      assert html =~ "2 ok"
      assert html =~ "1 failed"
    end

    test "renders a visible failed fork row with its reason", %{conn: conn} do
      workflow = map_workflow_fixture()
      html = map_run_with_rows(conn, workflow)

      assert html =~ "Per-batch runs"
      assert html =~ "m/ok[1]"
      assert html =~ "boom"
    end

    test "the aggregate card lists the per-item body pipeline", %{conn: conn} do
      workflow = map_workflow_fixture()
      html = map_run_with_rows(conn, workflow)

      # the body step name is shown as a per-item pipeline chip
      assert html =~ "Per item"
      assert html =~ "ok"
    end

    test "the DAG renders the map node with a MAP badge", %{conn: conn} do
      workflow = map_workflow_fixture()
      run = run_fixture(workflow)
      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      # map nodes get the iteration treatment in the run-graph (MAP badge)
      assert html =~ "MAP"
    end

    # Regression: an interrupted batch node has no aggregate row, so the view
    # synthesizes one — its status must mirror the terminal run, not hardcode "running".
    test "synthetic batch step is not 'running' once the run is terminal", %{conn: conn} do
      workflow = map_workflow_fixture()
      run = run_fixture(workflow, %{status: "interrupted", finished_at: DateTime.utc_now()})

      # Only a fork sub-step row exists — its in-flight fork was failed on interrupt.
      # No aggregate "m" row, so the node card must be synthesized.
      step_run_fixture(run, %{
        step_name: "m/ok[0]",
        step_index: 0,
        status: "failed",
        errors: %{"reason" => "process_terminated"}
      })

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")
      html = render_click(view, "select_step", %{"step_name" => "m"})

      # The synthesized node badge reflects the interrupted run (failed), and no
      # "running" badge (blue pill) is shown anywhere on the terminated run.
      assert html =~ "failed"
      refute html =~ "bg-blue-100"
    end

    test "synthetic batch step mirrors paused and running run statuses", %{conn: conn} do
      workflow = map_workflow_fixture()

      for status <- ["paused", "running"] do
        run = run_fixture(workflow, %{status: status})

        step_run_fixture(run, %{
          step_name: "m/ok[0]",
          step_index: 0,
          status: status,
          started_at: nil
        })

        {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")
        html = render_click(view, "select_step", %{"step_name" => "m"})

        assert html =~ status
      end
    end
  end

  describe "cancel_run event" do
    test "cancel_run succeeds for a running run and updates status", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow)

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      html = view |> element("button[phx-click='cancel_run']") |> render_click()
      assert html =~ "cancelled"
    end

    test "cancel_run shows error flash when run is already finished", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      # A completed run — cancel_run returns {:error, :already_finished} for terminal statuses
      run = run_fixture(workflow, %{status: "completed"})

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")
      # Fire event directly — Cancel button is not rendered for completed runs
      html = render_click(view, "cancel_run", %{})
      assert html =~ "Run has already finished."
    end

    test "cancel_run remains responsive when dispatch returns unexpected value", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow)

      stub(Zaq.NodeRouterMock, :dispatch, fn event ->
        case event.request do
          %{action: "run.cancel"} -> %{event | response: :error}
          %{module: mod, function: fun, args: args} -> %{event | response: apply(mod, fun, args)}
          %{action: action} when is_binary(action) -> Api.handle_event(event, :workflow, nil)
          _ -> event
        end
      end)

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")
      html = render_click(view, "cancel_run", %{})
      assert is_binary(html)
    end
  end

  describe "pause_run event" do
    test "pause_run succeeds for a running run and updates status", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow)
      step_run_fixture(run, %{step_name: "fetch", step_index: 0, status: "running"})
      step_run_fixture(run, %{step_name: "done", step_index: 1, status: "completed"})

      stub(Zaq.NodeRouterMock, :dispatch, fn event ->
        case event.request do
          %{action: "run.pause"} -> %{event | response: {:ok, %{run | status: "paused"}}}
          %{module: mod, function: fun, args: args} -> %{event | response: apply(mod, fun, args)}
          _ -> event
        end
      end)

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")
      html = view |> element("button[phx-click='pause_run']") |> render_click()
      assert html =~ "paused"
    end

    test "pause_run shows error flash when run is not running", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      # A paused run — pause_run returns {:error, :not_running} for non-"running" statuses
      run = run_fixture(workflow, %{status: "paused"})

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")
      # Fire event directly — Pause button is only rendered when status == "running"
      html = render_click(view, "pause_run", %{})
      assert html =~ "Run is not currently running."
    end

    test "pause_run remains responsive when dispatch returns unexpected value", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow)

      stub(Zaq.NodeRouterMock, :dispatch, fn event ->
        case event.request do
          %{action: "run.pause"} -> %{event | response: :error}
          %{module: mod, function: fun, args: args} -> %{event | response: apply(mod, fun, args)}
          %{action: action} when is_binary(action) -> Api.handle_event(event, :workflow, nil)
          _ -> event
        end
      end)

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")
      html = render_click(view, "pause_run", %{})
      assert is_binary(html)
    end
  end

  describe "retry_run event" do
    test "retry_run navigates to the new run when retry succeeds", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow, %{status: "failed"})

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      assert {:error, {:live_redirect, %{to: path}}} = render_click(view, "retry_run", %{})
      assert path =~ "/bo/workflows/#{workflow.id}/runs/"
      refute path == "/bo/workflows/#{workflow.id}/runs/#{run.id}"
    end

    test "retry_run shows an error when the run is not retryable", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow, %{status: "completed"})

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      html = render_click(view, "retry_run", %{})
      assert html =~ "Run cannot be retried."
    end
  end

  describe "Run Interrupted banner" do
    test "shows the real termination reason captured by RunWatcher, not a hardcoded 'server restarted' sentence",
         %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow, %{status: "interrupted"})

      step_run_fixture(run, %{
        status: "failed",
        errors: %{
          "reason" => "process_terminated",
          "message" =>
            "The process running this workflow was terminated unexpectedly: " <>
              "the process was killed (e.g. an out-of-memory kill or a forced termination)."
        }
      })

      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      assert html =~ "Run Interrupted"
      assert html =~ "the process was killed (e.g. an out-of-memory kill or a forced termination)"
      refute html =~ "when the server restarted"
    end

    test "falls back to the honest node_shutdown message for a genuine boot-time recovery",
         %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow, %{status: "interrupted"})

      step_run_fixture(run, %{
        status: "failed",
        errors: %{"reason" => "node_shutdown", "message" => "Server restarted during execution"}
      })

      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      assert html =~ "Run Interrupted"
      assert html =~ "Server restarted during execution"
    end

    test "falls back to a generic sentence when no step recorded an interruption reason",
         %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow, %{status: "interrupted"})

      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      assert html =~ "Run Interrupted"
      assert html =~ "This run was interrupted."
    end

    test "formats non-message interruption errors with inspect", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow, %{status: "interrupted"})

      step_run_fixture(run, %{
        status: "failed",
        errors: %{"reason" => "process_terminated", "detail" => %{"signal" => "KILL"}}
      })

      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")

      assert html =~ "process_terminated"
      refute html =~ "Server restarted during execution"
    end
  end

  describe "resume_run event" do
    test "resume_run fires a background task without crashing the view", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow, %{status: "paused"})

      {:ok, view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")
      assert html =~ "Resume"

      view |> element("button[phx-click='resume_run']") |> render_click()

      try do
        assert render(view) =~ "paused"
      after
        await_workflow_task(run.id)
      end
    end

    test "resume_run shows a dispatch failure", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow, %{status: "paused"})

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")
      assert {:ok, _cancelled} = Workflows.cancel_run(run)

      assert view |> element("button[phx-click='resume_run']") |> render_click() =~
               "Failed to resume run."
    end
  end

  describe "approve/reject failure cases" do
    test "approve_step shows error flash when dispatch fails", %{conn: conn} do
      workflow = hitl_workflow_fixture()
      run = waiting_run_fixture(workflow)

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")
      assert {:ok, _cancelled} = Workflows.cancel_run(run)
      html = view |> element("button[phx-click='approve_step']") |> render_click()
      assert html =~ "Failed to approve run."
    end

    test "reject_step shows error flash when dispatch fails", %{conn: conn} do
      workflow = hitl_workflow_fixture()
      run = waiting_run_fixture(workflow)

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")
      assert {:ok, _cancelled} = Workflows.cancel_run(run)
      html = view |> element("button[phx-click='reject_step']") |> render_click()
      assert html =~ "Failed to reject run."
    end
  end

  describe "approval card with message" do
    test "renders approval message when run is waiting and approval has a message", %{conn: conn} do
      workflow = hitl_workflow_with_message_fixture()
      waiting_run = waiting_run_fixture(workflow)
      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{waiting_run.id}")
      assert html =~ "Please review before proceeding."
    end

    test "selected step renders input and output json panels", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run = run_fixture(workflow)

      step_run_fixture(run, %{
        step_name: "fetch",
        step_index: 0,
        status: "completed",
        input: %{"query" => "abc"},
        results: %{"count" => 1}
      })

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}/runs/#{run.id}")
      render_click(view, "select_step", %{"step_name" => "fetch"})
      html = render(view)

      assert html =~ "step-input-chevron-"
      assert html =~ "jt-step-input-"
      assert html =~ "step-chevron-"
      assert html =~ "jt-step-"
    end
  end
end
