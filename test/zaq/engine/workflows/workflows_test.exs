defmodule Zaq.Engine.Workflows.WorkflowsCoreTest do
  use Zaq.DataCase, async: true
  use ExUnitProperties

  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.Step.Run, as: StepRun
  alias Zaq.Engine.Workflows.{StepApproval, Trigger, Workflow, WorkflowRun}
  alias Zaq.TestSupport.WorkflowReview
  @ok_module "Zaq.Engine.Workflows.Test.OkAction"

  setup do
    stub(Zaq.NodeRouterMock, :dispatch, fn %Zaq.Event{} = event -> event end)
    :ok
  end

  @valid_node %{
    name: "fetch",
    type: "action",
    module: "Zaq.Engine.Workflows.Test.InboxWithResults",
    params: %{},
    index: 0
  }

  @valid_workflow_attrs %{
    name: "Test Workflow",
    status: "draft"
  }

  @valid_active_attrs %{
    name: "Test Workflow",
    status: "active",
    nodes: [@valid_node],
    edges: []
  }

  @valid_source_event %{
    "request" => nil,
    "assigns" => %{"trigger_type" => "manual"},
    "trace_id" => Ecto.UUID.generate()
  }

  defp create_workflow(attrs \\ %{}) do
    {:ok, workflow} = Workflows.create_workflow(Map.merge(@valid_workflow_attrs, attrs))
    workflow
  end

  defp create_run(workflow, source_event \\ @valid_source_event) do
    {:ok, run} = Workflows.create_run(workflow, source_event)
    run
  end

  describe "workflow context-window settings" do
    property "positive integer capacities survive JSON import, export and run snapshots" do
      check all(capacity <- integer(1..1_000_000), max_runs: 15) do
        settings = %{"context_window" => %{"max_context_tokens" => capacity}}

        attrs = %{
          "name" => "Context window",
          "settings" => settings,
          "nodes" => [
            %{
              "name" => "A",
              "type" => "action",
              "module" => @ok_module,
              "params" => %{},
              "index" => 0
            }
          ],
          "edges" => []
        }

        assert {:ok, workflow} = Workflows.import_workflow(attrs)
        exported = Workflows.export_workflow(workflow)
        assert exported["settings"] == settings
        assert create_run(workflow).settings_snapshot == settings

        decoded = exported |> Jason.encode!() |> Jason.decode!()
        assert {:ok, reimported} = Workflows.import_workflow(decoded)
        assert reimported.settings == settings

        run = create_run(reimported)
        reloaded_run = Workflows.get_run!(run.id)
        assert reloaded_run.settings_snapshot == settings
      end
    end

    test "rejects invalid or malformed configured capacities" do
      invalid_windows = [
        nil,
        false,
        [],
        "32000",
        %{},
        %{"max_context_tokens" => nil},
        %{"max_context_tokens" => 0},
        %{"max_context_tokens" => -1},
        %{"max_context_tokens" => 1.5},
        %{"max_context_tokens" => "32000"},
        %{"max_context_tokens" => true}
      ]

      for window <- invalid_windows do
        attrs = Map.put(@valid_workflow_attrs, :settings, %{"context_window" => window})
        assert {:error, changeset} = Workflows.create_workflow(attrs)
        assert changeset.errors[:settings], "accepted invalid context window: #{inspect(window)}"
      end
    end

    test "accepts omission and atom-keyed settings" do
      assert {:ok, _} = Workflows.create_workflow(@valid_workflow_attrs)

      assert {:ok, _} =
               Workflows.create_workflow(
                 Map.put(@valid_workflow_attrs, :settings, %{
                   context_window: %{max_context_tokens: 32_000}
                 })
               )
    end
  end

  # --- Workflow CRUD ---

  describe "create_workflow/2" do
    test "creates a workflow with valid attrs" do
      assert {:ok, %Workflow{} = w} = Workflows.create_workflow(@valid_workflow_attrs)
      assert w.name == "Test Workflow"
      assert w.status == "draft"
    end

    test "returns error on missing name" do
      assert {:error, changeset} = Workflows.create_workflow(%{status: "draft"})
      assert changeset.errors[:name]
    end

    test "returns error on invalid status" do
      assert {:error, changeset} =
               Workflows.create_workflow(Map.put(@valid_workflow_attrs, :status, "unknown"))

      assert changeset.errors[:status]
    end

    test "dispatches workflow.created event on success" do
      test_pid = self()

      stub(Zaq.NodeRouterMock, :dispatch, fn event ->
        send(test_pid, {:dispatched, event})
        event
      end)

      assert {:ok, wf} = Workflows.create_workflow(@valid_workflow_attrs)

      assert_received {:dispatched, event}
      assert event.request[:action] == "workflow.created"
      assert event.request[:workflow_id] == wf.id
      assert event.name == :workflow
    end

    test "does not dispatch on invalid changeset" do
      test_pid = self()

      stub(Zaq.NodeRouterMock, :dispatch, fn event ->
        send(test_pid, {:dispatched, event})
        event
      end)

      assert {:error, _} = Workflows.create_workflow(%{status: "draft"})

      refute_received {:dispatched, _}
    end
  end

  describe "create_workflow/2 — composition validation (D5)" do
    test "rejects a workflow referencing a non-existent workflow" do
      missing = Ecto.UUID.generate()

      assert {:error, changeset} =
               Workflows.create_workflow(%{
                 name: "Bad Ref #{System.unique_integer()}",
                 status: "active",
                 nodes: [
                   %{
                     name: "call",
                     type: "workflow",
                     params: %{"workflow_ref" => missing},
                     index: 0
                   }
                 ],
                 edges: []
               })

      assert changeset.errors[:nodes]
    end
  end

  describe "create_workflow/2 — save-time module contract (Task 13)" do
    for translator <- ["Iterate", "Batch"],
        {kind, entry} <- [{"null", nil}, {"number", 123}, {"string", "invalid"}] do
      test "rejects #{kind} entries in #{translator} post-process without inserting a workflow" do
        before = Repo.aggregate(Workflow, :count)

        process = %{
          "name" => "capture",
          "type" => "action",
          "module" => "Zaq.Engine.Workflows.Test.CaptureValue",
          "params" => %{}
        }

        attrs =
          %{
            "name" => "Invalid post-process #{System.unique_integer([:positive])}",
            "status" => "active",
            "nodes" => [
              %{
                "name" => "loop",
                "type" => "action",
                "module" => "Zaq.Agent.Tools.Workflow." <> unquote(translator),
                "index" => 0,
                "params" => %{
                  "process" => [process],
                  "post_process" => [Map.put(process, "name", "tail"), unquote(entry)]
                }
              }
            ],
            "edges" => []
          }
          |> Jason.encode!()
          |> Jason.decode!()

        assert {:error, changeset} = Workflows.create_workflow(attrs)
        refute changeset.valid?
        [node_changeset] = changeset.changes.nodes
        assert {message, _opts} = Keyword.fetch!(node_changeset.errors, :params)
        assert message =~ "post_process node 1"
        assert Repo.aggregate(Workflow, :count) == before
      end
    end

    for translator <- ["Iterate", "Batch"] do
      test "rejects malformed #{translator} post-process mappings without inserting a workflow" do
        before = Repo.aggregate(Workflow, :count)

        process = %{
          "name" => "capture",
          "type" => "action",
          "module" => "Zaq.Engine.Workflows.Test.CaptureValue",
          "params" => %{}
        }

        first =
          process
          |> Map.put("name", "first")
          |> Map.put("mapping", %{"value" => 123})

        second =
          Map.merge(process, %{"name" => "second", "mapping" => %{"value" => "capture.captured"}})

        last = Map.put(first, "name", "last")

        for {first_node, error_index} <- [
              {first, 0},
              {Map.put(first, "mapping", %{"value" => "capture.captured"}), 2}
            ] do
          assert {:error, changeset} =
                   Workflows.create_workflow(%{
                     name: "Invalid post-process #{System.unique_integer([:positive])}",
                     status: "active",
                     nodes: [
                       %{
                         name: "loop",
                         type: "action",
                         module: "Zaq.Agent.Tools.Workflow." <> unquote(translator),
                         index: 0,
                         params: %{
                           "process" => [process],
                           "post_process" => [first_node, second, last]
                         }
                       }
                     ],
                     edges: []
                   })

          [node_changeset] = changeset.changes.nodes
          assert {message, _opts} = Keyword.fetch!(node_changeset.errors, :params)
          assert message =~ "post_process node #{error_index}"
          assert message =~ "mapping"
          assert Repo.aggregate(Workflow, :count) == before
        end
      end
    end

    test "rejects (and does not insert) a node naming a module that does not resolve" do
      before = Repo.aggregate(Workflow, :count)

      assert {:error, changeset} =
               Workflows.create_workflow(%{
                 name: "Bad Module #{System.unique_integer()}",
                 status: "active",
                 nodes: [%{name: "x", type: "action", module: "Zaq.Nope", index: 0}],
                 edges: []
               })

      assert changeset.changes.nodes |> hd() |> Map.fetch!(:errors) |> Keyword.has_key?(:module)
      assert Repo.aggregate(Workflow, :count) == before
    end

    test "rejects a node naming a module that does not satisfy the Action contract" do
      assert {:error, _changeset} =
               Workflows.create_workflow(%{
                 name: "Non-conforming #{System.unique_integer()}",
                 status: "active",
                 nodes: [
                   %{
                     name: "x",
                     type: "action",
                     module: "Zaq.Engine.Workflows.Test.NonConformingAction",
                     index: 0
                   }
                 ],
                 edges: []
               })
    end

    test "reports an invalid node and an invalid edge together (part delegation + aggregation)" do
      assert {:error, changeset} =
               Workflows.create_workflow(%{
                 name: "Both Bad #{System.unique_integer()}",
                 status: "active",
                 nodes: [%{name: "x", type: "action", module: "Zaq.Nope", index: 0}],
                 edges: [%{from: "x", to: "x", condition: %{"field" => "f", "op" => "bogus_op"}}]
               })

      assert changeset.changes.nodes |> hd() |> Map.fetch!(:errors) |> Keyword.has_key?(:module)

      assert changeset.changes.edges
             |> hd()
             |> Map.fetch!(:errors)
             |> Keyword.has_key?(:condition)
    end

    test "accepts a workflow whose nodes all resolve and conform" do
      assert {:ok, _wf} =
               Workflows.create_workflow(%{
                 name: "Good #{System.unique_integer()}",
                 status: "active",
                 nodes: [%{name: "x", type: "action", module: @ok_module, index: 0}],
                 edges: []
               })
    end
  end

  describe "update_workflow/3 — save-time module contract (Task 13)" do
    test "rejects an edit that swaps in an unresolvable module" do
      {:ok, wf} =
        Workflows.create_workflow(%{
          name: "Editable #{System.unique_integer()}",
          status: "active",
          nodes: [%{name: "x", type: "action", module: @ok_module, index: 0}],
          edges: []
        })

      assert {:error, changeset} =
               Workflows.update_workflow(wf, %{
                 nodes: [%{name: "x", type: "action", module: "Zaq.Nope", index: 0}]
               })

      assert Enum.any?(changeset.changes.nodes, &Keyword.has_key?(&1.errors, :module))
    end
  end

  describe "create_workflow/2 — composition validation (D5): acyclic reference" do
    test "accepts a workflow referencing an existing acyclic workflow" do
      {:ok, sub} =
        Workflows.create_workflow(%{
          name: "Sub #{System.unique_integer()}",
          status: "active",
          nodes: [%{name: "D", type: "action", module: @ok_module, params: %{}, index: 0}],
          edges: []
        })

      assert {:ok, _parent} =
               Workflows.create_workflow(%{
                 name: "Parent #{System.unique_integer()}",
                 status: "active",
                 nodes: [
                   %{name: "A", type: "action", module: @ok_module, params: %{}, index: 0},
                   %{
                     name: "call",
                     type: "workflow",
                     params: %{"workflow_ref" => sub.id},
                     index: 1
                   }
                 ],
                 edges: [%{from: "A", to: "call"}]
               })
    end
  end

  describe "import_workflow/1 — rejects invalid workflows before persisting" do
    # These mirror the shape produced by decoding an uploaded .json/.jsonc file:
    # string-keyed maps handed straight to import_workflow/1 (see the BO import
    # flow in ZaqWeb ...WorkflowsLive). An invalid workflow must surface an error
    # and never be persisted — the guard fires before any run can exist.

    for translator <- ["Iterate", "Batch"] do
      test "rejects non-object #{translator} post-process entries and persists nothing" do
        before = Repo.aggregate(Workflow, :count)

        process = %{
          "name" => "capture",
          "type" => "action",
          "module" => "Zaq.Engine.Workflows.Test.CaptureValue",
          "params" => %{}
        }

        attrs =
          %{
            "name" => "Invalid pipeline import #{System.unique_integer([:positive])}",
            "nodes" => [
              %{
                "name" => "loop",
                "type" => "action",
                "module" => "Zaq.Agent.Tools.Workflow." <> unquote(translator),
                "index" => 0,
                "params" => %{
                  "process" => [process],
                  "post_process" => [Map.put(process, "name", "tail"), nil]
                }
              }
            ],
            "edges" => []
          }
          |> Jason.encode!()
          |> Jason.decode!()

        assert {:error, %Ecto.Changeset{} = changeset} = Workflows.import_workflow(attrs)
        [node_changeset] = changeset.changes.nodes
        assert {message, _opts} = Keyword.fetch!(node_changeset.errors, :params)
        assert message =~ "post_process node 1: must be a node object"
        assert Repo.aggregate(Workflow, :count) == before
      end
    end

    test "rejects a cyclic workflow (A -> B -> A) and persists nothing" do
      before = Repo.aggregate(Workflow, :count)

      attrs = %{
        "name" => "Cyclic Import #{System.unique_integer()}",
        "nodes" => [
          %{
            "name" => "A",
            "type" => "action",
            "module" => @ok_module,
            "params" => %{},
            "index" => 0
          },
          %{
            "name" => "B",
            "type" => "action",
            "module" => @ok_module,
            "params" => %{},
            "index" => 1
          }
        ],
        "edges" => [
          %{"from" => "A", "to" => "B"},
          %{"from" => "B", "to" => "A"}
        ]
      }

      assert {:error, %Ecto.Changeset{} = changeset} = Workflows.import_workflow(attrs)
      assert {"invalid workflow composition", meta} = changeset.errors[:nodes]
      assert {:workflow_not_acyclic, _cycle} = meta[:reason]
      assert Repo.aggregate(Workflow, :count) == before
    end

    test "rejects a convergence node (two edges into one node) and persists nothing" do
      # The `craft_email` bug shape: two branches point at the same node. Runic
      # invokes a multi-inbound Step nondeterministically, so we reject it at import
      # with a clear, structured reason until DagBuilder learns to duplicate it.
      before = Repo.aggregate(Workflow, :count)

      attrs = %{
        "name" => "Convergent Import #{System.unique_integer()}",
        "nodes" => [
          %{
            "name" => "root",
            "type" => "action",
            "module" => @ok_module,
            "params" => %{},
            "index" => 0
          },
          %{
            "name" => "a",
            "type" => "action",
            "module" => @ok_module,
            "params" => %{},
            "index" => 1
          },
          %{
            "name" => "b",
            "type" => "action",
            "module" => @ok_module,
            "params" => %{},
            "index" => 2
          },
          %{
            "name" => "merge",
            "type" => "action",
            "module" => @ok_module,
            "params" => %{},
            "index" => 3
          }
        ],
        "edges" => [
          %{"from" => "root", "to" => "a"},
          %{"from" => "root", "to" => "b"},
          %{"from" => "a", "to" => "merge"},
          %{"from" => "b", "to" => "merge"}
        ]
      }

      assert {:error, %Ecto.Changeset{} = changeset} = Workflows.import_workflow(attrs)
      assert {"invalid workflow composition", meta} = changeset.errors[:nodes]
      assert {:convergence_not_supported, ["merge"]} = meta[:reason]
      assert Repo.aggregate(Workflow, :count) == before
    end

    test "rejects a decoded file missing the workflow name and persists nothing" do
      before = Repo.aggregate(Workflow, :count)

      attrs = %{
        "nodes" => [
          %{
            "name" => "A",
            "type" => "action",
            "module" => @ok_module,
            "params" => %{},
            "index" => 0
          }
        ],
        "edges" => []
      }

      assert {:error, %Ecto.Changeset{} = changeset} = Workflows.import_workflow(attrs)
      assert changeset.errors[:name]
      assert Repo.aggregate(Workflow, :count) == before
    end

    test "imports a valid decoded workflow and forces status to active" do
      attrs = %{
        "name" => "Imported #{System.unique_integer()}",
        "status" => "draft",
        "nodes" => [
          %{
            "name" => "A",
            "type" => "action",
            "module" => @ok_module,
            "params" => %{},
            "index" => 0
          }
        ],
        "edges" => []
      }

      assert {:ok, %Workflow{} = workflow} = Workflows.import_workflow(attrs)
      assert workflow.status == "active"
    end
  end

  describe "import_workflow/1 — action availability" do
    test "rejects an import whose action module does not exist and persists nothing" do
      before = Repo.aggregate(Workflow, :count)

      attrs = %{
        "name" => "Ghost Module #{System.unique_integer()}",
        "nodes" => [
          %{
            "name" => "A",
            "type" => "action",
            "module" => "Zaq.No.Such.Action",
            "params" => %{},
            "index" => 0
          }
        ],
        "edges" => []
      }

      assert {:error, %Ecto.Changeset{} = changeset} = Workflows.import_workflow(attrs)
      assert %{nodes: [%{module: [message]}]} = errors_on(changeset)
      assert message =~ "could not be resolved"
      assert Repo.aggregate(Workflow, :count) == before
    end

    test "rejects an import whose module loads but is not a workflow action" do
      before = Repo.aggregate(Workflow, :count)

      attrs = %{
        "name" => "Not An Action #{System.unique_integer()}",
        "nodes" => [
          %{"name" => "A", "type" => "action", "module" => "Enum", "params" => %{}, "index" => 0}
        ],
        "edges" => []
      }

      assert {:error, %Ecto.Changeset{} = changeset} = Workflows.import_workflow(attrs)
      assert %{nodes: [%{module: [message]}]} = errors_on(changeset)
      assert message =~ "Action contract"
      assert Repo.aggregate(Workflow, :count) == before
    end
  end

  describe "import_workflow/1 — nodes must be connected" do
    defp connectivity_node(name, index) do
      %{
        "name" => name,
        "type" => "action",
        "module" => @ok_module,
        "params" => %{},
        "index" => index
      }
    end

    test "rejects an edge pointing at a nonexistent node and persists nothing" do
      before = Repo.aggregate(Workflow, :count)

      attrs = %{
        "name" => "Dangling Edge #{System.unique_integer()}",
        "nodes" => [connectivity_node("A", 0), connectivity_node("B", 1)],
        "edges" => [
          %{"from" => "A", "to" => "B"},
          %{"from" => "B", "to" => "ghost"}
        ]
      }

      assert {:error, %Ecto.Changeset{} = changeset} = Workflows.import_workflow(attrs)
      assert {"invalid workflow composition", meta} = changeset.errors[:nodes]
      assert {:unknown_edge_endpoints, ["ghost"]} = meta[:reason]
      assert Repo.aggregate(Workflow, :count) == before
    end

    test "rejects a node not connected to the rest of the graph and persists nothing" do
      before = Repo.aggregate(Workflow, :count)

      attrs = %{
        "name" => "Orphan Node #{System.unique_integer()}",
        "nodes" => [
          connectivity_node("A", 0),
          connectivity_node("B", 1),
          connectivity_node("orphan", 2)
        ],
        "edges" => [%{"from" => "A", "to" => "B"}]
      }

      assert {:error, %Ecto.Changeset{} = changeset} = Workflows.import_workflow(attrs)
      assert {"invalid workflow composition", meta} = changeset.errors[:nodes]
      assert {:disconnected_nodes, ["orphan"]} = meta[:reason]
      assert Repo.aggregate(Workflow, :count) == before
    end
  end

  describe "import_workflow/1 — node names must be unique" do
    test "rejects duplicate node names and persists nothing" do
      before = Repo.aggregate(Workflow, :count)

      attrs = %{
        "name" => "Duplicate Names #{System.unique_integer()}",
        "nodes" => [
          connectivity_node("A", 0),
          connectivity_node("A", 1),
          connectivity_node("B", 2)
        ],
        "edges" => [%{"from" => "A", "to" => "B"}]
      }

      assert {:error, %Ecto.Changeset{} = changeset} = Workflows.import_workflow(attrs)
      assert {"invalid workflow composition", meta} = changeset.errors[:nodes]
      assert {:duplicate_node_names, ["A"]} = meta[:reason]
      assert Repo.aggregate(Workflow, :count) == before
    end
  end

  describe "import_workflow/1 — optional trigger" do
    defp import_node do
      %{"name" => "A", "type" => "action", "module" => @ok_module, "params" => %{}, "index" => 0}
    end

    test "creates and links a trigger when the file includes one" do
      attrs = %{
        "name" => "Imported With Trigger #{System.unique_integer()}",
        "nodes" => [import_node()],
        "edges" => [],
        "trigger" => %{"event_name" => "lead_identified", "trigger_type" => "event"}
      }

      assert {:ok, %Workflow{} = workflow} = Workflows.import_workflow(attrs)

      assert [%Trigger{} = trigger] = Workflows.list_triggers_for_workflow(workflow.id)
      # event_name is normalised with the "engine:" prefix on save.
      assert trigger.event_name == "engine:lead_identified"
      assert trigger.trigger_type == "event"
    end

    test "imports without a trigger when the file omits one (trigger is optional)" do
      attrs = %{
        "name" => "Imported No Trigger #{System.unique_integer()}",
        "nodes" => [import_node()],
        "edges" => []
      }

      assert {:ok, %Workflow{} = workflow} = Workflows.import_workflow(attrs)
      assert Workflows.list_triggers_for_workflow(workflow.id) == []
    end

    test "rolls back the whole import when the trigger is invalid (no workflow, no trigger)" do
      workflows_before = Repo.aggregate(Workflow, :count)
      triggers_before = Repo.aggregate(Trigger, :count)

      attrs = %{
        "name" => "Bad Trigger Import #{System.unique_integer()}",
        "nodes" => [import_node()],
        "edges" => [],
        # cron trigger without the required cron_schedule → invalid
        "trigger" => %{"event_name" => "x", "trigger_type" => "cron"}
      }

      assert {:error, %Ecto.Changeset{}} = Workflows.import_workflow(attrs)
      assert Repo.aggregate(Workflow, :count) == workflows_before
      assert Repo.aggregate(Trigger, :count) == triggers_before
    end

    test "rejects a non-object trigger value" do
      attrs = %{
        "name" => "Malformed Trigger #{System.unique_integer()}",
        "nodes" => [import_node()],
        "edges" => [],
        "trigger" => "engine:oops"
      }

      assert {:error, %Ecto.Changeset{} = changeset} = Workflows.import_workflow(attrs)
      assert changeset.errors[:event_name]
    end

    test "round-trips: export includes the trigger and re-import re-links it" do
      {:ok, workflow} =
        Workflows.create_workflow(%{
          name: "Exportable #{System.unique_integer()}",
          status: "active",
          nodes: [%{name: "A", type: "action", module: @ok_module, params: %{}, index: 0}],
          edges: []
        })

      {:ok, trigger} =
        Workflows.create_trigger(%{event_name: "order_placed", trigger_type: "event"})

      {:ok, _} = Workflows.assign_workflow_to_trigger(trigger, workflow)

      exported = Workflows.export_workflow(workflow)
      assert exported["trigger"]["event_name"] == "engine:order_placed"

      assert {:ok, reimported} = Workflows.import_workflow(exported)
      assert [%Trigger{} = t] = Workflows.list_triggers_for_workflow(reimported.id)
      assert t.event_name == "engine:order_placed"
    end

    test "exports and imports every trigger execution and audit configuration" do
      for mode <- [:persisted, :ephemeral], audit <- [nil, :database, :none] do
        assert {:ok, workflow} =
                 Workflows.import_workflow(%{
                   "name" => "Export execution settings #{System.unique_integer()}",
                   "nodes" => [import_node()],
                   "edges" => []
                 })

        assert {:ok, trigger} =
                 Workflows.create_trigger(%{
                   event_name: "export_execution_settings",
                   execution_mode: mode,
                   audit_destination: audit
                 })

        assert {:ok, _link} = Workflows.assign_workflow_to_trigger(trigger, workflow)

        exported = workflow |> Workflows.export_workflow() |> Jason.encode!() |> Jason.decode!()
        assert exported["trigger"]["execution_mode"] == Atom.to_string(mode)

        assert Map.fetch!(exported["trigger"], "audit_destination") ==
                 (audit && Atom.to_string(audit))

        assert {:ok, imported_workflow} = Workflows.import_workflow(exported)

        assert [%Trigger{execution_mode: ^mode, audit_destination: ^audit}] =
                 Workflows.list_triggers_for_workflow(imported_workflow.id)
      end
    end
  end

  describe "update_workflow/3 — composition validation (D5)" do
    test "rejects an edit that introduces a reference cycle (B -> A -> B)" do
      {:ok, a} =
        Workflows.create_workflow(%{
          name: "A #{System.unique_integer()}",
          status: "active",
          nodes: [%{name: "x", type: "action", module: @ok_module, params: %{}, index: 0}],
          edges: []
        })

      # B references A (acyclic so far)
      {:ok, b} =
        Workflows.create_workflow(%{
          name: "B #{System.unique_integer()}",
          status: "active",
          nodes: [%{name: "callA", type: "workflow", params: %{"workflow_ref" => a.id}, index: 0}],
          edges: []
        })

      # now make A reference B → A -> B -> A
      assert {:error, changeset} =
               Workflows.update_workflow(a, %{
                 nodes: [
                   %{name: "callB", type: "workflow", params: %{"workflow_ref" => b.id}, index: 0}
                 ],
                 edges: []
               })

      assert changeset.errors[:nodes]
    end
  end

  describe "list_workflows/1" do
    test "returns all workflows ordered by name" do
      create_workflow(%{name: "Zeta"})
      create_workflow(%{name: "Alpha"})

      names = Workflows.list_workflows() |> Enum.map(& &1.name)
      assert names == Enum.sort(names)
    end
  end

  describe "get_workflow!/1" do
    test "returns workflow by id" do
      workflow = create_workflow()
      assert Workflows.get_workflow!(workflow.id).id == workflow.id
    end

    test "raises when not found" do
      assert_raise Ecto.NoResultsError, fn ->
        Workflows.get_workflow!(Ecto.UUID.generate())
      end
    end
  end

  describe "update_workflow/3" do
    test "updates fields" do
      workflow = create_workflow()
      assert {:ok, updated} = Workflows.update_workflow(workflow, %{name: "Renamed"})
      assert updated.name == "Renamed"
    end

    test "returns error on invalid status" do
      workflow = create_workflow()
      assert {:error, changeset} = Workflows.update_workflow(workflow, %{status: "invalid"})
      assert changeset.errors[:status]
    end
  end

  describe "archive_workflow/2" do
    test "sets status to archived" do
      {:ok, workflow} = Workflows.create_workflow(@valid_active_attrs)
      assert {:ok, archived} = Workflows.archive_workflow(workflow)
      assert archived.status == "archived"
    end
  end

  # --- Run lifecycle ---

  describe "create_run/4" do
    test "creates a run with steps and settings snapshotted from the workflow" do
      {:ok, workflow} = Workflows.create_workflow(@valid_active_attrs)
      assert {:ok, %WorkflowRun{} = run} = Workflows.create_run(workflow, @valid_source_event)

      assert run.workflow_id == workflow.id
      assert run.steps_snapshot["nodes"] != nil
      assert run.steps_snapshot["edges"] != nil
      assert run.settings_snapshot == workflow.settings
      assert run.status == "pending"
      assert run.source_event.trace_id == @valid_source_event["trace_id"]
    end

    test "dispatches run_created via async Channels broadcast for a pending run" do
      {:ok, workflow} = Workflows.create_workflow(@valid_active_attrs)
      test_pid = self()

      Mox.stub(Zaq.NodeRouterMock, :dispatch, fn event ->
        send(test_pid, {:dispatched, event})
        event
      end)

      assert {:ok, %WorkflowRun{} = run} = Workflows.create_run(workflow, @valid_source_event)

      assert_received {:dispatched, event}
      assert event.next_hop.destination == :channels
      assert event.next_hop.type == :async
      assert event.opts == [action: :broadcast]
      assert event.request == {:broadcast, "workflow:#{workflow.id}", {:run_created, run}}

      # Bare create never signals a start — only start_run/2 does.
      refute_received {:dispatched, %{request: {:broadcast, _, {:run_started, _}}}}
    end

    test "does not execute steps" do
      {:ok, workflow} =
        Workflows.create_workflow(%{
          name: "Pending Run #{System.unique_integer()}",
          status: "active",
          nodes: [%{name: "step", type: "action", module: @ok_module, params: %{}, index: 0}],
          edges: []
        })

      assert {:ok, %WorkflowRun{} = run} = Workflows.create_run(workflow, @valid_source_event)

      assert run.status == "pending"
      assert Workflows.list_step_runs(run.id) == []
    end

    test "snapshot isolation: editing workflow after run start does not mutate the snapshot" do
      {:ok, workflow} = Workflows.create_workflow(@valid_active_attrs)
      run = create_run(workflow)

      original_snapshot = run.steps_snapshot

      {:ok, _} = Workflows.update_workflow(workflow, %{nodes: [], edges: [], status: "draft"})

      reloaded_run = Workflows.get_run!(run.id)
      assert reloaded_run.steps_snapshot == original_snapshot
    end

    test "prepares the run DAG in-memory on the prepared_dag virtual field" do
      {:ok, workflow} =
        Workflows.create_workflow(%{
          name: "Prepared DAG #{System.unique_integer()}",
          status: "active",
          nodes: [%{name: "step", type: "action", module: @ok_module, params: %{}, index: 0}],
          edges: []
        })

      assert {:ok, %WorkflowRun{} = run} = Workflows.create_run(workflow, @valid_source_event)
      assert %Runic.Workflow{} = run.prepared_dag
    end

    test "leaves prepared_dag nil when the snapshot cannot be built (code drift)" do
      # Save-time validation (Task 13) makes it impossible to *persist* a workflow
      # whose node names an unresolvable module — so the only way a run's snapshot
      # becomes unbuildable is code drift: a module that existed at save time is
      # later removed. Simulate that with a real (FK-satisfying) workflow whose
      # in-memory node is then pointed at a now-missing module; `create_run/2`
      # serializes the passed struct directly and does not re-validate.
      {:ok, workflow} =
        Workflows.create_workflow(%{
          name: "Drifted #{System.unique_integer()}",
          status: "active",
          nodes: [%{name: "bad", type: "action", module: @ok_module, params: %{}, index: 0}],
          edges: []
        })

      drifted = %{workflow | nodes: [%{hd(workflow.nodes) | module: "Does.Not.Exist"}]}

      assert {:ok, %WorkflowRun{} = run} = Workflows.create_run(drifted, @valid_source_event)
      assert run.status == "pending"
      assert run.prepared_dag == nil
    end
  end

  describe "create_run/4 — workflow-in-workflow composition" do
    # sub-workflow #1: D -> E -> F (single root D, single leaf F)
    defp create_sub_workflow do
      {:ok, sub} =
        Workflows.create_workflow(%{
          name: "Sub #{System.unique_integer()}",
          status: "active",
          nodes: [
            %{name: "D", type: "action", module: @ok_module, params: %{}, index: 0},
            %{name: "E", type: "action", module: @ok_module, params: %{}, index: 1},
            %{name: "F", type: "action", module: @ok_module, params: %{}, index: 2}
          ],
          edges: [%{from: "D", to: "E"}, %{from: "E", to: "F"}]
        })

      sub
    end

    # parent #2: A -> B -> (ref sub) -> C
    defp create_parent_workflow(sub_id) do
      {:ok, parent} =
        Workflows.create_workflow(%{
          name: "Parent #{System.unique_integer()}",
          status: "active",
          nodes: [
            %{name: "A", type: "action", module: @ok_module, params: %{}, index: 0},
            %{name: "B", type: "action", module: @ok_module, params: %{}, index: 1},
            %{name: "call1", type: "workflow", params: %{"workflow_ref" => sub_id}, index: 2},
            %{name: "C", type: "action", module: @ok_module, params: %{}, index: 3}
          ],
          edges: [
            %{from: "A", to: "B"},
            %{from: "B", to: "call1"},
            %{from: "call1", to: "C"}
          ]
        })

      parent
    end

    test "flattens the referenced workflow inline into the run snapshot" do
      sub = create_sub_workflow()
      parent = create_parent_workflow(sub.id)

      assert {:ok, run} = Workflows.create_run(parent, @valid_source_event)

      names = Enum.map(run.steps_snapshot["nodes"], & &1["name"])
      assert names == ["A", "B", "call1/D", "call1/E", "call1/F", "C"]
      refute "call1" in names

      assert %{"from" => "B", "to" => "call1/D"} in run.steps_snapshot["edges"]
      assert %{"from" => "call1/F", "to" => "C"} in run.steps_snapshot["edges"]

      # the flattened composition assembles into a runnable DAG
      assert %Runic.Workflow{} = run.prepared_dag
    end

    test "frozen once started: editing #1 does not change an existing run of #2" do
      sub = create_sub_workflow()
      parent = create_parent_workflow(sub.id)

      run = create_run(parent)
      original_snapshot = run.steps_snapshot

      # change #1 after #2's run was created
      {:ok, _} =
        Workflows.update_workflow(sub, %{
          nodes: [%{name: "D", type: "action", module: @ok_module, params: %{}, index: 0}],
          edges: []
        })

      assert Workflows.get_run!(run.id).steps_snapshot == original_snapshot
    end

    test "fresh per run: a new run of #2 picks up an edit to #1" do
      sub = create_sub_workflow()
      parent = create_parent_workflow(sub.id)

      _first = create_run(parent)

      # #1 now D -> E only (drop F)
      {:ok, _} =
        Workflows.update_workflow(sub, %{
          nodes: [
            %{name: "D", type: "action", module: @ok_module, params: %{}, index: 0},
            %{name: "E", type: "action", module: @ok_module, params: %{}, index: 1}
          ],
          edges: [%{from: "D", to: "E"}]
        })

      assert {:ok, second} = Workflows.create_run(parent, @valid_source_event)
      names = Enum.map(second.steps_snapshot["nodes"], & &1["name"])
      assert names == ["A", "B", "call1/D", "call1/E", "C"]
    end

    test "end-to-end: executing the composed run writes one StepRun per flattened node" do
      sub = create_sub_workflow()
      parent = create_parent_workflow(sub.id)

      assert {:ok, %WorkflowRun{} = finished} =
               Workflows.create_and_start_run(parent, @valid_source_event)

      assert finished.status == "completed"

      step_runs = Workflows.list_step_runs(finished.id)

      assert Enum.map(step_runs, & &1.step_name) ==
               ["A", "B", "call1/D", "call1/E", "call1/F", "C"]

      assert Enum.all?(step_runs, &(&1.status == "completed"))
      # no leftover reference node — the splice consumed it
      refute "call1" in Enum.map(step_runs, & &1.step_name)
    end
  end

  describe "broadcast_run_update/1" do
    test "dispatches a run_updated re-broadcast to its workflow_run topic" do
      {:ok, workflow} = Workflows.create_workflow(@valid_active_attrs)
      run = create_run(workflow)
      test_pid = self()

      Mox.stub(Zaq.NodeRouterMock, :dispatch, fn event ->
        send(test_pid, {:dispatched, event})
        event
      end)

      assert :ok = Workflows.broadcast_run_update(run.id)

      assert_received {:dispatched, event}
      assert event.next_hop.destination == :channels
      assert event.next_hop.type == :async
      assert {:broadcast, topic, {:run_updated, %WorkflowRun{id: run_id}}} = event.request
      assert topic == "workflow_run:#{run.id}"
      assert run_id == run.id
    end

    test "no-ops without dispatch when the run does not exist" do
      missing_id = Ecto.UUID.generate()

      Mox.stub(Zaq.NodeRouterMock, :dispatch, fn _event ->
        flunk("broadcast_run_update/1 should not dispatch for a missing run")
      end)

      assert :ok = Workflows.broadcast_run_update(missing_id)
    end
  end

  describe "start_run/2" do
    test "executes a pending run and writes step rows" do
      {:ok, workflow} =
        Workflows.create_workflow(%{
          name: "Start Run #{System.unique_integer()}",
          status: "active",
          nodes: [%{name: "step", type: "action", module: @ok_module, params: %{}, index: 0}],
          edges: []
        })

      {:ok, run} = Workflows.create_run(workflow, @valid_source_event)

      assert {:ok, %WorkflowRun{} = finished} = Workflows.start_run(run)
      assert finished.status == "completed"

      assert [%StepRun{step_name: "step", status: "completed"}] =
               Workflows.list_step_runs(run.id)
    end

    test "rejects non-pending runs" do
      {:ok, workflow} = Workflows.create_workflow(@valid_active_attrs)
      {:ok, run} = Workflows.create_run(workflow, @valid_source_event)
      {:ok, running} = Workflows.update_run(run, %{status: "running"})

      assert {:error, {:invalid_run_status, "running"}} = Workflows.start_run(running)
    end

    test "dispatches run_started via async Channels broadcast when starting" do
      {:ok, workflow} =
        Workflows.create_workflow(%{
          name: "Start Run Broadcast #{System.unique_integer()}",
          status: "active",
          nodes: [%{name: "step", type: "action", module: @ok_module, params: %{}, index: 0}],
          edges: []
        })

      {:ok, run} = Workflows.create_run(workflow, @valid_source_event)
      test_pid = self()

      Mox.stub(Zaq.NodeRouterMock, :dispatch, fn event ->
        send(test_pid, {:dispatched, event})
        event
      end)

      assert {:ok, %WorkflowRun{}} = Workflows.start_run(run)

      assert_received {:dispatched,
                       %{request: {:broadcast, topic, {:run_started, started}}} = event}

      assert topic == "workflow:#{workflow.id}"
      assert started.id == run.id
      assert started.status == "running"
      assert is_binary(started.execution_attempt)
      assert event.next_hop.destination == :channels
      assert event.next_hop.type == :async
    end

    test "publishes persisted step and run transitions outside their write transactions" do
      workflow = create_workflow(@valid_active_attrs)
      run = create_run(workflow)
      run_id = run.id
      test_pid = self()

      Mox.stub(Zaq.NodeRouterMock, :dispatch, fn event ->
        case event.request do
          {:broadcast, "workflow_run:" <> ^run_id, {kind, record}} ->
            send(test_pid, {kind, record.status, Repo.in_transaction?()})

          _ ->
            :ok
        end

        event
      end)

      assert {:ok, %{status: "completed"}} = Workflows.start_run(run)
      assert_received {:run_updated, "running", false}
      assert_received {:step_updated, "running", false}
      assert_received {:step_updated, "completed", false}
      assert_received {:run_updated, "completed", false}
      refute_received {_kind, _status, true}
    end

    test "does not dispatch run_started for a non-pending run" do
      {:ok, workflow} = Workflows.create_workflow(@valid_active_attrs)
      {:ok, run} = Workflows.create_run(workflow, @valid_source_event)
      {:ok, running} = Workflows.update_run(run, %{status: "running"})

      Mox.stub(Zaq.NodeRouterMock, :dispatch, fn _event ->
        flunk("start_run/2 should not broadcast for a non-pending run")
      end)

      assert {:error, {:invalid_run_status, "running"}} = Workflows.start_run(running)
    end
  end

  describe "create_and_start_run/4" do
    test "creates and executes a run" do
      {:ok, workflow} =
        Workflows.create_workflow(%{
          name: "Create And Start #{System.unique_integer()}",
          status: "active",
          nodes: [%{name: "step", type: "action", module: @ok_module, params: %{}, index: 0}],
          edges: []
        })

      assert {:ok, %WorkflowRun{} = finished} =
               Workflows.create_and_start_run(workflow, @valid_source_event)

      assert finished.status == "completed"

      assert [%StepRun{step_name: "step", status: "completed"}] =
               Workflows.list_step_runs(finished.id)
    end
  end

  describe "list_runs/2" do
    test "returns runs for workflow" do
      workflow = create_workflow()
      run1 = create_run(workflow)
      run2 = create_run(workflow)

      ids = Workflows.list_runs(workflow.id) |> Enum.map(& &1.id) |> MapSet.new()
      assert MapSet.equal?(ids, MapSet.new([run1.id, run2.id]))
    end

    test "returns empty list for workflow with no runs" do
      workflow = create_workflow()
      assert Workflows.list_runs(workflow.id) == []
    end
  end

  describe "update_run/3" do
    test "updates run status and started_at" do
      workflow = create_workflow()
      run = create_run(workflow)
      now = DateTime.utc_now(:second)

      assert {:ok, updated} =
               Workflows.update_run(run, %{status: "running", started_at: now})

      assert updated.status == "running"
      assert updated.started_at == now
    end
  end

  # --- Action results ---

  describe "create_step_run/3" do
    test "inserts a :running row before step executes" do
      workflow = create_workflow()
      run = create_run(workflow)

      assert {:ok, %StepRun{} = ar} =
               Workflows.create_step_run(run, %{
                 step_name: "fetch_data",
                 step_index: 0,
                 status: "running",
                 started_at: DateTime.utc_now(:second)
               })

      assert ar.workflow_run_id == run.id
      assert ar.step_name == "fetch_data"
      assert ar.step_index == 0
      assert ar.status == "running"
    end
  end

  describe "create_step_run/3 — started_at default" do
    test "sets started_at automatically when not provided" do
      workflow = create_workflow()
      run = create_run(workflow)

      {:ok, ar} = Workflows.create_step_run(run, %{step_name: "s", step_index: 0})
      assert ar.started_at != nil
    end

    test "preserves caller-supplied started_at" do
      workflow = create_workflow()
      run = create_run(workflow)
      explicit = ~U[2025-01-01 00:00:00Z]

      {:ok, ar} =
        Workflows.create_step_run(run, %{step_name: "s", step_index: 0, started_at: explicit})

      assert ar.started_at == explicit
    end
  end

  describe "complete_step_run/3" do
    test "sets status completed, writes results and finished_at" do
      workflow = create_workflow()
      run = create_run(workflow)
      {:ok, ar} = Workflows.create_step_run(run, %{step_name: "s", step_index: 0})

      result_map = %{"output" => "ok"}
      assert {:ok, completed} = Workflows.complete_step_run(ar, result_map)

      assert completed.status == "completed"
      assert completed.results == result_map
      assert completed.finished_at != nil
      assert completed.errors == nil
    end
  end

  describe "fail_step_run/3" do
    test "sets status failed, writes errors and finished_at" do
      workflow = create_workflow()
      run = create_run(workflow)
      {:ok, ar} = Workflows.create_step_run(run, %{step_name: "s", step_index: 0})

      error_map = %{"reason" => "timeout"}
      assert {:ok, failed} = Workflows.fail_step_run(ar, error_map)

      assert failed.status == "failed"
      assert failed.errors == error_map
      assert failed.finished_at != nil
      assert failed.results == nil
    end
  end

  describe "list_step_runs/2" do
    test "returns rows ordered by step_index ascending" do
      workflow = create_workflow()
      run = create_run(workflow)

      {:ok, _} = Workflows.create_step_run(run, %{step_name: "c", step_index: 2})
      {:ok, _} = Workflows.create_step_run(run, %{step_name: "a", step_index: 0})
      {:ok, _} = Workflows.create_step_run(run, %{step_name: "b", step_index: 1})

      results = Workflows.list_step_runs(run.id)
      assert Enum.map(results, & &1.step_index) == [0, 1, 2]
    end

    test "rehydration: completed rows rebuild previous_results, last running row is cursor" do
      workflow = create_workflow()
      run = create_run(workflow)

      {:ok, ar0} = Workflows.create_step_run(run, %{step_name: "fetch", step_index: 0})
      {:ok, _} = Workflows.complete_step_run(ar0, %{"data" => "fetched"})

      {:ok, ar1} = Workflows.create_step_run(run, %{step_name: "process", step_index: 1})
      {:ok, _} = Workflows.complete_step_run(ar1, %{"result" => "done"})

      # Simulate crash mid-step 2
      {:ok, _ar2} = Workflows.create_step_run(run, %{step_name: "notify", step_index: 2})

      all = Workflows.list_step_runs(run.id)

      previous_results =
        all
        |> Enum.filter(&(&1.status == "completed"))
        |> Map.new(&{&1.step_name, &1.results})

      resume_cursor = all |> Enum.filter(&(&1.status == "running")) |> List.last()

      assert previous_results == %{
               "fetch" => %{"data" => "fetched"},
               "process" => %{"result" => "done"}
             }

      assert resume_cursor.step_name == "notify"
      assert resume_cursor.step_index == 2
    end
  end

  # --- Property tests ---

  describe "list_step_runs/1 — ordering invariant" do
    property "always returns step runs sorted by step_index ascending regardless of insertion order" do
      check all(indices <- uniq_list_of(integer(0..99), min_length: 1, max_length: 10)) do
        workflow = create_workflow()
        run = create_run(workflow)

        indices
        |> Enum.shuffle()
        |> Enum.each(fn idx ->
          {:ok, _} = Workflows.create_step_run(run, %{step_name: "step_#{idx}", step_index: idx})
        end)

        result = Workflows.list_step_runs(run.id)
        assert Enum.map(result, & &1.step_index) == Enum.sort(indices)
      end
    end
  end

  # --- Trace ---

  describe "get_run_trace/1" do
    test "returns run-level fields" do
      workflow = create_workflow(%{name: "Trace Test"})
      run = create_run(workflow)

      {:ok, _} =
        Workflows.update_run(run, %{
          status: "completed",
          started_at: ~U[2025-01-01 10:00:00Z],
          finished_at: ~U[2025-01-01 10:00:05Z]
        })

      trace = Workflows.get_run_trace(run.id)

      assert trace.run_id == run.id
      assert trace.workflow_id == workflow.id
      assert trace.workflow_name == "Trace Test"
      assert trace.status == "completed"
      assert trace.duration_ms == 5_000
    end

    test "includes ordered step runs with durations and errors" do
      workflow = create_workflow()
      run = create_run(workflow)

      {:ok, sr0} =
        Workflows.create_step_run(run, %{
          step_name: "fetch",
          step_index: 0,
          started_at: ~U[2025-01-01 10:00:00Z]
        })

      {:ok, _} = Workflows.complete_step_run(sr0, %{"data" => "ok"})
      {:ok, _} = Workflows.update_run(run, %{})

      # manually set finished_at for the step run via update
      Zaq.Repo.update!(Ecto.Changeset.change(sr0, finished_at: ~U[2025-01-01 10:00:02Z]))

      {:ok, sr1} = Workflows.create_step_run(run, %{step_name: "process", step_index: 1})
      {:ok, _} = Workflows.fail_step_run(sr1, %{"reason" => "timeout"})

      trace = Workflows.get_run_trace(run.id)

      assert length(trace.steps) == 2

      [s0, s1] = trace.steps
      assert s0.step_name == "fetch"
      assert s0.step_index == 0
      assert s0.status == "completed"
      assert s0.results == %{"data" => "ok"}
      assert s0.errors == nil

      assert s1.step_name == "process"
      assert s1.step_index == 1
      assert s1.status == "failed"
      assert s1.errors == %{"reason" => "timeout"}
      assert s1.results == nil
    end

    test "returns empty steps list when run has no step runs" do
      workflow = create_workflow()
      run = create_run(workflow)

      trace = Workflows.get_run_trace(run.id)
      assert trace.steps == []
    end

    test "duration_ms is nil when run has not started or finished" do
      workflow = create_workflow()
      run = create_run(workflow)

      trace = Workflows.get_run_trace(run.id)
      assert trace.duration_ms == nil
    end

    test "duration_ms is nil when run has started but not yet finished (line 756)" do
      # started_at is set, finished_at is nil → duration_ms(started_at, nil) → nil (line 756)
      workflow = create_workflow()
      run = create_run(workflow)

      {:ok, running} =
        Workflows.update_run(run, %{status: "running", started_at: DateTime.utc_now(:second)})

      trace = Workflows.get_run_trace(running.id)
      assert is_nil(trace.duration_ms)
      assert not is_nil(trace.started_at)
      assert is_nil(trace.finished_at)
    end
  end

  # --- Triggers ---

  # --- Schema accessors ---

  describe "Workflow.statuses/0" do
    test "returns the expected status list" do
      assert Workflow.statuses() == ~w(draft active archived)
    end
  end

  describe "WorkflowRun.statuses/0" do
    test "returns the expected status list" do
      assert WorkflowRun.statuses() ==
               ~w(pending running waiting paused completed incomplete failed cancelled interrupted)
    end
  end

  describe "StepRun.statuses/0" do
    test "returns the expected status list" do
      assert StepRun.statuses() ==
               ~w(running paused waiting completed failed failed_fatal skipped cancelled)
    end
  end

  # --- Triggers ---

  describe "create_trigger/2" do
    test "creates a trigger with event_name" do
      assert {:ok, %Trigger{} = t} =
               Workflows.create_trigger(%{
                 event_name: "manual_trigger",
                 enabled: true
               })

      assert t.event_name == "engine:manual_trigger"
      assert t.enabled == true
    end

    test "returns error without event_name" do
      assert {:error, changeset} = Workflows.create_trigger(%{})
      assert changeset.errors[:event_name]
    end
  end

  describe "list_triggers/0" do
    test "returns all triggers" do
      {:ok, _} = Workflows.create_trigger(%{event_name: "event_a"})
      {:ok, _} = Workflows.create_trigger(%{event_name: "event_b"})

      assert length(Workflows.list_triggers()) >= 2
    end
  end

  describe "update_trigger/3" do
    test "updates trigger fields" do
      {:ok, trigger} = Workflows.create_trigger(%{event_name: "some_event"})

      assert {:ok, updated} = Workflows.update_trigger(trigger, %{enabled: false})

      assert updated.enabled == false
    end

    test "returns error with blank event_name" do
      {:ok, trigger} = Workflows.create_trigger(%{event_name: "some_event"})

      assert {:error, changeset} = Workflows.update_trigger(trigger, %{event_name: ""})
      assert changeset.errors[:event_name]
    end
  end

  # --- pause_run/2 ---

  describe "pause_run/2" do
    test "transitions a running run to paused" do
      wf = create_workflow(@valid_active_attrs)
      run = create_run(wf)
      {:ok, running} = Workflows.update_run(run, %{status: "running"})

      assert {:ok, paused} = Workflows.pause_run(running)
      assert paused.status == "paused"
    end

    test "returns :not_running for a pending run" do
      wf = create_workflow(@valid_active_attrs)
      run = create_run(wf)
      assert run.status == "pending"

      assert {:error, :not_running} = Workflows.pause_run(run)
    end

    test "returns :not_running for an already completed run" do
      wf = create_workflow(@valid_active_attrs)
      run = create_run(wf)
      {:ok, completed} = Workflows.update_run(run, %{status: "completed"})

      assert {:error, :not_running} = Workflows.pause_run(completed)
    end

    test "returns :not_running for a failed run" do
      wf = create_workflow(@valid_active_attrs)
      run = create_run(wf)
      {:ok, failed} = Workflows.update_run(run, %{status: "failed"})

      assert {:error, :not_running} = Workflows.pause_run(failed)
    end

    test "marks in-flight step runs as paused" do
      wf = create_workflow(@valid_active_attrs)
      run = create_run(wf)
      {:ok, running} = Workflows.update_run(run, %{status: "running"})

      {:ok, _sr} =
        Workflows.create_step_run(run, %{step_name: "fetch", step_index: 0, status: "running"})

      assert {:ok, paused} = Workflows.pause_run(running)
      assert paused.status == "paused"

      [step_run] = Workflows.list_step_runs(run.id)
      assert step_run.status == "paused"
    end
  end

  # --- resume_run/2 ---

  describe "resume_run/2" do
    test "returns :not_paused for a pending run" do
      wf = create_workflow(@valid_active_attrs)
      run = create_run(wf)

      assert {:error, :not_paused} = Workflows.resume_run(run)
    end

    test "returns :not_paused for a running run" do
      wf = create_workflow(@valid_active_attrs)
      run = create_run(wf)
      {:ok, running} = Workflows.update_run(run, %{status: "running"})

      assert {:error, :not_paused} = Workflows.resume_run(running)
    end

    test "returns :not_paused for a completed run" do
      wf = create_workflow(@valid_active_attrs)
      run = create_run(wf)
      {:ok, completed} = Workflows.update_run(run, %{status: "completed"})

      assert {:error, :not_paused} = Workflows.resume_run(completed)
    end
  end

  # --- get_completed_step_run/2 ---

  describe "get_completed_step_run/2" do
    test "returns the completed StepRun when it exists" do
      wf = create_workflow(@valid_active_attrs)
      run = create_run(wf)

      {:ok, sr} =
        Workflows.create_step_run(run, %{step_name: "fetch", step_index: 0, status: "running"})

      {:ok, _} = Workflows.complete_step_run(sr, %{value: "done"})

      result = Workflows.get_completed_step_run(run.id, "fetch")
      assert %StepRun{} = result
      assert result.status == "completed"
      assert result.step_name == "fetch"
    end

    test "returns nil when no completed step exists for that step_name" do
      wf = create_workflow(@valid_active_attrs)
      run = create_run(wf)

      assert nil == Workflows.get_completed_step_run(run.id, "fetch")
    end

    test "returns nil when step exists but is not completed" do
      wf = create_workflow(@valid_active_attrs)
      run = create_run(wf)

      {:ok, _} =
        Workflows.create_step_run(run, %{step_name: "fetch", step_index: 0, status: "running"})

      assert nil == Workflows.get_completed_step_run(run.id, "fetch")
    end
  end

  describe "get_terminal_step_run/2" do
    test "returns a completed StepRun" do
      wf = create_workflow(@valid_active_attrs)
      run = create_run(wf)

      {:ok, sr} =
        Workflows.create_step_run(run, %{step_name: "fetch", step_index: 0, status: "running"})

      {:ok, _} = Workflows.complete_step_run(sr, %{value: "done"})

      result = Workflows.get_terminal_step_run(run.id, "fetch")
      assert %StepRun{status: "completed"} = result
    end

    test "returns a failed StepRun" do
      wf = create_workflow(@valid_active_attrs)
      run = create_run(wf)

      {:ok, sr} =
        Workflows.create_step_run(run, %{step_name: "draft", step_index: 1, status: "running"})

      {:ok, _} = Workflows.fail_step_run(sr, %{reason: "boom"})

      result = Workflows.get_terminal_step_run(run.id, "draft")
      assert %StepRun{status: "failed"} = result
    end

    test "returns a skipped StepRun" do
      wf = create_workflow(@valid_active_attrs)
      run = create_run(wf)

      {:ok, sr} =
        Workflows.create_step_run(run, %{step_name: "edge", step_index: 0, status: "running"})

      {:ok, _} = Workflows.skip_step_run(sr, %{field: "count", op: "gt", actual: 0, expected: 1})

      result = Workflows.get_terminal_step_run(run.id, "edge")
      assert %StepRun{status: "skipped"} = result
    end

    test "returns a waiting StepRun" do
      wf = create_workflow(@valid_active_attrs)
      run = create_run(wf)

      {:ok, sr} =
        Workflows.create_step_run(run, %{step_name: "hitl", step_index: 1, status: "running"})

      {:ok, _} = Workflows.wait_step_run(sr)

      result = Workflows.get_terminal_step_run(run.id, "hitl")
      assert %StepRun{status: "waiting"} = result
    end

    test "returns nil when no terminal step run exists" do
      wf = create_workflow(@valid_active_attrs)
      run = create_run(wf)

      assert nil == Workflows.get_terminal_step_run(run.id, "fetch")
    end

    test "returns nil when step is running (not yet terminal)" do
      wf = create_workflow(@valid_active_attrs)
      run = create_run(wf)

      {:ok, _} =
        Workflows.create_step_run(run, %{step_name: "fetch", step_index: 0, status: "running"})

      assert nil == Workflows.get_terminal_step_run(run.id, "fetch")
    end

    test "does not raise when multiple terminal rows exist for the same step" do
      wf = create_workflow(@valid_active_attrs)
      run = create_run(wf)

      {:ok, sr1} =
        Workflows.create_step_run(run, %{step_name: "draft", step_index: 0, status: "running"})

      {:ok, _} = Workflows.fail_step_run(sr1, %{reason: "first attempt"})

      {:ok, sr2} =
        Workflows.create_step_run(run, %{step_name: "draft", step_index: 0, status: "running"})

      {:ok, _} = Workflows.fail_step_run(sr2, %{reason: "second attempt"})

      result = Workflows.get_terminal_step_run(run.id, "draft")
      assert %StepRun{status: "failed"} = result
    end
  end

  # ---------------------------------------------------------------------------
  # Human-in-the-loop: approval CRUD and lifecycle
  # ---------------------------------------------------------------------------

  @hitl_module "Zaq.Engine.Workflows.Steps.HumanInTheLoop"
  @hitl_node %{
    name: "hitl",
    type: "action",
    module: @hitl_module,
    params: %{"message" => "Review me"},
    index: 1
  }
  @after_hitl_node %{
    name: "after",
    type: "action",
    module: "Zaq.Engine.Workflows.Test.OkAction",
    params: %{},
    index: 2
  }

  defp hitl_workflow do
    {:ok, wf} =
      Workflows.create_workflow(%{
        name: "hitl-wf-#{System.unique_integer()}",
        status: "active",
        nodes: [
          %{
            name: "step0",
            type: "action",
            module: "Zaq.Engine.Workflows.Test.OkAction",
            params: %{},
            index: 0
          },
          @hitl_node,
          @after_hitl_node
        ],
        edges: [
          %{from: "step0", to: "hitl"},
          %{from: "hitl", to: "after"}
        ]
      })

    wf
  end

  describe "create_approval/2" do
    test "creates an approval record with pending status" do
      run = create_run(create_workflow())
      {:ok, run} = Workflows.update_run(run, %{status: "waiting"})

      {:ok, approval} =
        Workflows.create_approval(%{
          workflow_run_id: run.id,
          step_name: "hitl",
          approval_token: Ecto.UUID.generate(),
          message: "Please review",
          status: "pending"
        })

      assert approval.status == "pending"
      assert approval.workflow_run_id == run.id
    end

    test "returns error on duplicate (run_id, step_name)" do
      run = create_run(create_workflow())
      {:ok, run} = Workflows.update_run(run, %{status: "waiting"})
      token1 = Ecto.UUID.generate()

      {:ok, _} =
        Workflows.create_approval(%{
          workflow_run_id: run.id,
          step_name: "hitl",
          approval_token: token1,
          status: "pending"
        })

      assert {:error, _changeset} =
               Workflows.create_approval(%{
                 workflow_run_id: run.id,
                 step_name: "hitl",
                 approval_token: Ecto.UUID.generate(),
                 status: "pending"
               })
    end
  end

  describe "get_approval_by_token/2" do
    test "returns the approval matching the token" do
      run = create_run(create_workflow())
      {:ok, run} = Workflows.update_run(run, %{status: "waiting"})
      token = Ecto.UUID.generate()

      {:ok, approval} =
        Workflows.create_approval(%{
          workflow_run_id: run.id,
          step_name: "hitl",
          approval_token: token,
          status: "pending"
        })

      assert %StepApproval{} = found = Workflows.get_approval_by_token(token)
      assert found.id == approval.id
    end

    test "returns nil when token does not exist" do
      assert nil == Workflows.get_approval_by_token(Ecto.UUID.generate())
    end
  end

  describe "approval decisions" do
    test "returns {:error, :not_waiting} when run is not in waiting state" do
      wf = hitl_workflow()
      run = create_run(wf)

      {:ok, approval} =
        Workflows.create_approval(%{
          workflow_run_id: run.id,
          step_name: "hitl",
          approval_token: Ecto.UUID.generate(),
          status: "pending"
        })

      assert {:error, :not_waiting} =
               WorkflowReview.decide(run, approval, {:approve, %{ok: true}}, nil)
    end

    test "returns {:error, :already_decided} when approval is not pending" do
      wf = hitl_workflow()
      run = create_run(wf)
      {:ok, run} = Workflows.update_run(run, %{status: "waiting"})

      {:ok, approval} =
        Workflows.create_approval(%{
          workflow_run_id: run.id,
          step_name: "hitl",
          approval_token: Ecto.UUID.generate(),
          status: "approved"
        })

      assert {:error, :already_decided} =
               WorkflowReview.decide(run, approval, {:approve, %{ok: true}}, nil)
    end

    test "full E2E: suspend → approve → run completes, downstream step executed" do
      wf = hitl_workflow()
      {:ok, run} = Workflows.create_run(wf, @valid_source_event)
      {:ok, waiting_run} = Workflows.start_run(run)
      assert waiting_run.status == "waiting"

      approval = Workflows.get_pending_approval(run.id)
      assert approval != nil
      assert approval.status == "pending"

      {:ok, completed_run} =
        WorkflowReview.decide(waiting_run, approval, {:approve, %{note: "LGTM"}}, "approver-1")

      assert completed_run.status == "completed"

      step_runs = Workflows.list_step_runs(run.id)
      by_name = Map.new(step_runs, &{&1.step_name, &1})

      assert by_name["step0"].status == "completed"
      assert by_name["hitl"].status == "completed"
      assert by_name["hitl"].results["approved"] == true
      assert by_name["hitl"].results["approved_by"] == "approver-1"
      assert by_name["after"].status == "completed"
    end

    test "approving without a waiting step rolls back and publishes nothing" do
      {:ok, wf} =
        Workflows.create_workflow(%{
          name: "ok-wf-#{System.unique_integer()}",
          status: "active",
          nodes: [
            %{
              name: "step0",
              type: "action",
              module: "Zaq.Engine.Workflows.Test.OkAction",
              params: %{},
              index: 0
            }
          ],
          edges: []
        })

      run = create_run(wf)
      {:ok, waiting_run} = Workflows.update_run(run, %{status: "waiting"})

      {:ok, approval} =
        Workflows.create_approval(%{
          workflow_run_id: run.id,
          step_name: "step_with_no_step_run",
          approval_token: Ecto.UUID.generate(),
          status: "pending"
        })

      Mox.stub(Zaq.NodeRouterMock, :dispatch, fn event ->
        flunk("rolled-back review dispatched #{inspect(event.request)}")
      end)

      assert {:error, :already_decided} =
               WorkflowReview.decide(waiting_run, approval, {:approve, %{}}, nil)

      assert Workflows.get_run!(run.id).status == "waiting"
      assert Repo.get!(StepApproval, approval.id).status == "pending"
    end

    test "rebuild_cascade_before returns empty map when no prior completed steps (line 629)" do
      # Approval step at index 0: rebuild_cascade_before queries step_index < 0 → nothing → %{}
      {:ok, wf} =
        Workflows.create_workflow(%{
          name: "ok-wf-#{System.unique_integer()}",
          status: "active",
          nodes: [
            %{
              name: "step0",
              type: "action",
              module: "Zaq.Engine.Workflows.Test.OkAction",
              params: %{},
              index: 0
            }
          ],
          edges: []
        })

      run = create_run(wf)
      {:ok, waiting_run} = Workflows.update_run(run, %{status: "waiting"})

      {:ok, _} =
        Workflows.create_step_run(run, %{
          step_name: "step0",
          step_index: 0,
          status: "waiting"
        })

      {:ok, approval} =
        Workflows.create_approval(%{
          workflow_run_id: run.id,
          step_name: "step0",
          approval_token: Ecto.UUID.generate(),
          status: "pending"
        })

      # complete_waiting_step finds step_run at index 0 → rebuild_cascade_before(run.id, 0)
      # queries index < 0 → nil → `_ -> %{}` (line 629)
      assert {:ok, completed_run} =
               WorkflowReview.decide(waiting_run, approval, {:approve, %{}}, nil)

      assert completed_run.status == "completed"
    end
  end

  describe "rejection decisions" do
    test "returns {:error, :not_waiting} when run is not waiting" do
      wf = hitl_workflow()
      run = create_run(wf)

      {:ok, approval} =
        Workflows.create_approval(%{
          workflow_run_id: run.id,
          step_name: "hitl",
          approval_token: Ecto.UUID.generate(),
          status: "pending"
        })

      assert {:error, :not_waiting} =
               WorkflowReview.decide(run, approval, {:reject, "nope"}, nil)
    end

    test "full E2E: suspend → reject → run fails, downstream step not executed" do
      wf = hitl_workflow()
      {:ok, run} = Workflows.create_run(wf, @valid_source_event)
      {:ok, waiting_run} = Workflows.start_run(run)
      assert waiting_run.status == "waiting"

      approval = Workflows.get_pending_approval(run.id)

      {:ok, failed_run} =
        WorkflowReview.decide(waiting_run, approval, {:reject, "Not approved"}, "approver-1")

      assert failed_run.status == "failed"

      step_runs = Workflows.list_step_runs(run.id)
      by_name = Map.new(step_runs, &{&1.step_name, &1})

      assert by_name["hitl"].status == "failed"
      assert by_name["hitl"].errors["rejected"] == true
      refute Map.has_key?(by_name, "after")
    end

    test "populates log_summary with the rejection reason" do
      wf = hitl_workflow()
      {:ok, run} = Workflows.create_run(wf, @valid_source_event)
      {:ok, waiting_run} = Workflows.start_run(run)
      approval = Workflows.get_pending_approval(run.id)

      {:ok, _} =
        WorkflowReview.decide(waiting_run, approval, {:reject, "tone is wrong"}, "reviewer-1")

      reloaded = Workflows.get_run!(run.id)
      assert reloaded.log_summary["rejection_reason"] == "tone is wrong"
    end

    test "log_summary identifies the rejected step in failed_steps" do
      wf = hitl_workflow()
      {:ok, run} = Workflows.create_run(wf, @valid_source_event)
      {:ok, waiting_run} = Workflows.start_run(run)
      approval = Workflows.get_pending_approval(run.id)

      {:ok, _} = WorkflowReview.decide(waiting_run, approval, {:reject, "nope"}, nil)

      reloaded = Workflows.get_run!(run.id)
      assert reloaded.log_summary["failed_steps"] == ["hitl"]
      assert reloaded.log_summary["failed_step_count"] == 1
    end

    test "log_summary timeline includes all steps executed before rejection" do
      wf = hitl_workflow()
      {:ok, run} = Workflows.create_run(wf, @valid_source_event)
      {:ok, waiting_run} = Workflows.start_run(run)
      approval = Workflows.get_pending_approval(run.id)

      {:ok, _} = WorkflowReview.decide(waiting_run, approval, {:reject, "nope"}, nil)

      reloaded = Workflows.get_run!(run.id)
      timeline = reloaded.log_summary["timeline"]
      step_names = Enum.map(timeline, & &1["step_name"])

      assert "step0" in step_names
      assert "hitl" in step_names
      refute "after" in step_names
    end

    test "log_summary step_count matches the number of steps executed before rejection" do
      wf = hitl_workflow()
      {:ok, run} = Workflows.create_run(wf, @valid_source_event)
      {:ok, waiting_run} = Workflows.start_run(run)
      approval = Workflows.get_pending_approval(run.id)

      {:ok, _} = WorkflowReview.decide(waiting_run, approval, {:reject, "nope"}, nil)

      reloaded = Workflows.get_run!(run.id)
      step_runs = Workflows.list_step_runs(run.id)
      assert reloaded.log_summary["step_count"] == length(step_runs)
    end

    test "rejecting an approval without a waiting step rolls back and publishes nothing" do
      {:ok, wf} =
        Workflows.create_workflow(%{
          name: "ok-wf-#{System.unique_integer()}",
          status: "active",
          nodes: [
            %{
              name: "step0",
              type: "action",
              module: "Zaq.Engine.Workflows.Test.OkAction",
              params: %{},
              index: 0
            }
          ],
          edges: []
        })

      run = create_run(wf)
      {:ok, waiting_run} = Workflows.update_run(run, %{status: "waiting"})

      {:ok, approval} =
        Workflows.create_approval(%{
          workflow_run_id: run.id,
          step_name: "step_with_no_step_run",
          approval_token: Ecto.UUID.generate(),
          status: "pending"
        })

      Mox.stub(Zaq.NodeRouterMock, :dispatch, fn event ->
        flunk("rolled-back review dispatched #{inspect(event.request)}")
      end)

      assert {:error, :already_decided} =
               WorkflowReview.decide(waiting_run, approval, {:reject, "denied"}, nil)

      assert Workflows.get_run!(run.id).status == "waiting"
      assert Repo.get!(StepApproval, approval.id).status == "pending"
    end
  end
end
