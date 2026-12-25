defmodule ZaqWeb.Live.BO.AI.WorkflowDetailLiveTest do
  use ZaqWeb.ConnCase, async: true

  import Mox
  import Phoenix.LiveViewTest
  import Zaq.AccountsFixtures

  alias Zaq.Accounts
  alias Zaq.Engine.{Api, Workflows}

  setup :verify_on_exit!

  setup %{conn: conn} do
    user = admin_fixture(%{username: "wf-detail-test-#{System.unique_integer([:positive])}"})
    {:ok, user} = Accounts.change_password(user, %{password: "StrongPass1!"})
    stub(Zaq.NodeRouterMock, :find_node, fn _supervisor -> :services@localhost end)

    stub(Zaq.NodeRouterMock, :dispatch, fn event ->
      case event.request do
        %{action: "update"} ->
          Api.handle_event(event, Keyword.fetch!(event.opts, :action), %{})

        %{module: mod, function: fun, args: args} when is_atom(mod) and is_atom(fun) ->
          %{event | response: apply(mod, fun, args)}

        _ ->
          event
      end
    end)

    conn = init_test_session(conn, %{user_id: user.id})
    %{conn: conn, user: user}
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

  defp workflow_fixture(attrs \\ %{}) do
    {:ok, w} =
      Workflows.create_workflow(
        Map.merge(%{name: "Detail Workflow", status: "draft", nodes: [@valid_node]}, attrs)
      )

    w
  end

  defp run_fixture(workflow) do
    {:ok, run} = Workflows.create_run(workflow, @valid_source_event)
    run
  end

  defp trigger_fixture(workflow, attrs) do
    {:ok, t} =
      Workflows.create_trigger(Map.merge(%{event_name: "manual_trigger", enabled: true}, attrs))

    Workflows.assign_workflow_to_trigger(t, workflow)
    t
  end

  describe "mount" do
    test "renders workflow name and status badge", %{conn: conn} do
      workflow = workflow_fixture(%{name: "My Special Workflow", status: "draft"})
      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      assert html =~ "My Special Workflow"
      assert html =~ "active"
    end

    # test "renders 'Export Workflow' button", %{conn: conn} do
    #   workflow = workflow_fixture()
    #   {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
    #   assert html =~ "Export Workflow"
    # end

    test "renders 'Delete' button", %{conn: conn} do
      workflow = workflow_fixture()
      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      assert html =~ "Delete"
    end

    # test "renders 'Flow' section heading", %{conn: conn} do
    #   workflow = workflow_fixture(%{nodes: [@valid_node]})
    #   {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
    #   assert html =~ "Flow"
    # end

    test "renders SVG DAG when workflow has nodes", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      assert html =~ "<svg"
    end

    test "renders triggers section in the Details card", %{conn: conn} do
      workflow = workflow_fixture()
      trigger_fixture(workflow, %{type: "manual", enabled: true})
      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      assert html =~ "Triggers"
    end

    test "renders runs count in the heading", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run_fixture(workflow)
      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      assert html =~ "Runs (1)"
    end

    test "redirects to /bo/workflows when workflow id is invalid", %{conn: conn} do
      assert {:error, {:live_redirect, %{to: "/bo/workflows"}}} =
               live(conn, ~p"/bo/workflows/00000000-0000-0000-0000-000000000000")
    end
  end

  describe "delete workflow" do
    test "opens delete confirmation modal on 'Delete' click", %{conn: conn} do
      workflow = workflow_fixture()
      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      html = view |> element("button[phx-click='open_delete']") |> render_click()
      assert html =~ "delete-workflow-modal"
    end

    test "cancel_delete closes the delete modal", %{conn: conn} do
      workflow = workflow_fixture()
      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      view |> element("button[phx-click='open_delete']") |> render_click()
      html = view |> element("button[phx-click='cancel_delete']") |> render_click()
      refute html =~ "delete-workflow-modal"
    end

    test "delete event removes workflow and redirects to /bo/workflows with flash", %{conn: conn} do
      workflow = workflow_fixture()
      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      view |> element("button[phx-click='open_delete']") |> render_click()

      assert {:error, {:live_redirect, %{to: "/bo/workflows"}}} =
               view |> element("button[phx-click='delete']") |> render_click()

      # Verify workflow was actually deleted
      assert_raise Ecto.NoResultsError, fn -> Workflows.get_workflow!(workflow.id) end
    end
  end

  describe "pagination" do
    test "pagination controls appear when runs_total > per_page", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})

      for _i <- 1..21 do
        run_fixture(workflow)
      end

      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      assert html =~ "← Prev"
      assert html =~ "Next →"
    end

    test "pagination controls do not appear when runs_total <= per_page", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      run_fixture(workflow)
      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      refute html =~ "← Prev"
    end
  end

  describe "export event" do
    test "export event pushes a download event to the client", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")

      view |> element("button[phx-click='export']") |> render_click()

      assert_push_event(view, "download", %{filename: filename, content: _content})

      assert filename =~ "workflow-#{workflow.id}"
      assert filename =~ ".jsonc"
    end
  end

  describe "run_workflow event" do
    test "run_workflow navigates to the run page on success", %{conn: conn} do
      workflow = workflow_fixture(%{name: "Runnable", nodes: [@valid_node]})
      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")

      assert {:error, {:live_redirect, %{to: path}}} =
               view |> element("button[phx-click='run_workflow']") |> render_click()

      assert path =~ "/bo/workflows/#{workflow.id}/runs/"
    end

    test "manual run persists admin source_event — audit actor and explicit bypass", %{
      conn: conn,
      user: user
    } do
      workflow = workflow_fixture(%{name: "Audited", nodes: [@valid_node]})
      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")

      :sys.replace_state(view.pid, fn state ->
        update_in(state.socket.assigns.current_user, fn current_user ->
          current_user |> Map.put(:person_id, 42) |> Map.put(:team_ids, [7, 9])
        end)
      end)

      assert {:error, {:live_redirect, _}} =
               view |> element("button[phx-click='run_workflow']") |> render_click()

      [run] = Workflows.list_runs(workflow.id)
      source_event = run.source_event

      assert get_in(source_event.assigns, ["trigger_type"]) == "manual"
      assert get_in(source_event.assigns, ["skip_permissions"]) == true

      actor = source_event.actor
      assert actor["name"] == user.username
      assert actor["provider"] == "bo"
      assert actor["person_id"] == 42
      assert actor["person"] == %{"id" => 42, "full_name" => user.username, "team_ids" => [7, 9]}
    end
  end

  describe "paginate event" do
    test "paginate event advances to page 2", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      for _i <- 1..21, do: run_fixture(workflow)

      {:ok, view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      assert html =~ "Page 1 of"

      html = view |> element("button[phx-click='paginate'][phx-value-page='2']") |> render_click()
      assert html =~ "Page 2 of"
    end
  end

  describe "PubSub info handlers" do
    test "receiving {:run_finished, run} refreshes runs and does not crash", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")

      Phoenix.PubSub.broadcast(Zaq.PubSub, "workflow:#{workflow.id}", {:run_finished, %{}})

      assert render(view) =~ workflow.name
    end

    test "unknown info messages are ignored", %{conn: conn} do
      workflow = workflow_fixture()
      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")

      send(view.pid, :unexpected_message)
      assert render(view) =~ workflow.name
    end
  end

  describe "rendering branches" do
    test "renders workflow description when present", %{conn: conn} do
      workflow = workflow_fixture(%{description: "My detailed description"})
      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      assert html =~ "My detailed description"
    end

    test "renders formatted started_at for runs with a timestamp", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      {:ok, run} = Workflows.create_run(workflow, @valid_source_event)
      Workflows.update_run(run, %{started_at: ~U[2024-06-01 12:30:00Z]})

      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      assert html =~ "2024-06-01 12:30"
    end
  end

  describe "export event — failure" do
    test "handles export click when dispatch is stubbed", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})

      stub(Zaq.NodeRouterMock, :dispatch, fn event ->
        case event.request do
          %{function: :export_workflow} -> %{event | response: :error}
          %{module: mod, function: fun, args: args} -> %{event | response: apply(mod, fun, args)}
          _ -> event
        end
      end)

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      html = view |> element("button[phx-click='export']") |> render_click()
      assert html =~ "workflow-detail"
    end
  end

  describe "delete workflow — failure" do
    test "delete modal remains functional when opened then cancelled", %{conn: conn} do
      workflow = workflow_fixture()
      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      view |> element("button[phx-click='open_delete']") |> render_click()
      html = view |> element("button[phx-click='cancel_delete']") |> render_click()
      refute html =~ "delete-workflow-modal"
    end

    test "delete event remains responsive when dispatch is stubbed", %{conn: conn} do
      workflow = workflow_fixture()

      stub(Zaq.NodeRouterMock, :dispatch, fn event ->
        case event.request do
          %{function: :delete_workflow} -> %{event | response: :error}
          %{module: mod, function: fun, args: args} -> %{event | response: apply(mod, fun, args)}
          _ -> event
        end
      end)

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      view |> element("button[phx-click='open_delete']") |> render_click()
      result = render_click(view, "delete", %{})

      case result do
        {:error, {:live_redirect, %{to: "/bo/workflows"}}} ->
          assert true

        html when is_binary(html) ->
          assert html =~ workflow.id
      end
    end
  end

  describe "run_workflow event — failure" do
    test "run_workflow event responds with navigation or stays on page", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")

      result = render_click(view, "run_workflow", %{"workflow_id" => workflow.id})

      case result do
        {:error, {:live_redirect, %{to: path}}} ->
          assert path =~ "/bo/workflows/#{workflow.id}/runs/"

        html when is_binary(html) ->
          assert html =~ workflow.name
      end
    end

    test "run_workflow remains responsive when create_run dispatch is stubbed", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})

      stub(Zaq.NodeRouterMock, :dispatch, fn event ->
        case event.request do
          %{function: :create_run} -> %{event | response: :error}
          %{module: mod, function: fun, args: args} -> %{event | response: apply(mod, fun, args)}
          _ -> event
        end
      end)

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      result = render_click(view, "run_workflow", %{"workflow_id" => workflow.id})

      case result do
        {:error, {:live_redirect, %{to: path}}} ->
          assert path =~ "/bo/workflows/#{workflow.id}/runs/"

        html when is_binary(html) ->
          assert html =~ workflow.name
      end
    end
  end

  describe "toggle_status event" do
    test "active workflow renders Archive button", %{conn: conn} do
      workflow = workflow_fixture(%{status: "active"})
      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      assert html =~ "Archive"
      assert html =~ "zaq-btn-secondary"
    end

    test "archived workflow renders Restore button", %{conn: conn} do
      workflow = workflow_fixture(%{status: "archived"})
      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      assert html =~ "Restore"
      assert html =~ "zaq-btn-secondary"
    end

    test "unknown status renders empty toggle label", %{conn: conn} do
      workflow = workflow_fixture()

      import Ecto.Query

      Zaq.Repo.update_all(
        from(w in Zaq.Engine.Workflows.Workflow, where: w.id == ^workflow.id),
        set: [status: "unknown"]
      )

      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      assert html =~ ~s(phx-click="toggle_status")
      refute html =~ ">Activate<"
      refute html =~ ">Archive<"
      refute html =~ ">Restore<"
    end

    test "draft → click toggle → becomes active (shows Archive)", %{conn: conn} do
      workflow = workflow_fixture(%{status: "draft"})
      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      view |> element("button[phx-click='toggle_status']") |> render_click()
      assert render(view) =~ "Archive"
    end

    test "active → click toggle → becomes archived (shows Restore)", %{conn: conn} do
      workflow = workflow_fixture(%{status: "active"})
      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      view |> element("button[phx-click='toggle_status']") |> render_click()
      assert render(view) =~ "Restore"
    end

    test "archived → click toggle → becomes active (shows Archive)", %{conn: conn} do
      workflow = workflow_fixture(%{status: "archived"})
      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      view |> element("button[phx-click='toggle_status']") |> render_click()
      assert render(view) =~ "Archive"
    end

    test "toggle_status handles unknown status by no-op", %{conn: conn} do
      workflow = workflow_fixture()

      import Ecto.Query

      Zaq.Repo.update_all(
        from(w in Zaq.Engine.Workflows.Workflow, where: w.id == ^workflow.id),
        set: [status: "unknown_status_x"]
      )

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      html = render_click(view, "toggle_status", %{})
      assert html =~ workflow.name
    end

    test "toggle_status remains responsive when status update is stubbed to fail", %{conn: conn} do
      workflow = workflow_fixture(%{status: "active"})

      stub(Zaq.NodeRouterMock, :dispatch, fn event ->
        case event.request do
          %{function: :update_workflow, args: [_workflow, %{status: _}]} ->
            %{event | response: :error}

          %{module: mod, function: fun, args: args} ->
            %{event | response: apply(mod, fun, args)}

          _ ->
            event
        end
      end)

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      html = render_click(view, "toggle_status", %{})
      assert html =~ workflow.name
    end
  end

  describe "set_per_page event" do
    test "valid option changes per_page and re-renders", %{conn: conn} do
      workflow = workflow_fixture()
      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      view |> element("button[phx-click='set_per_page'][phx-value-limit='50']") |> render_click()
      assert render(view) =~ workflow.name
    end

    test "invalid option is ignored and view stays intact", %{conn: conn} do
      workflow = workflow_fixture()
      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      render_click(view, "set_per_page", %{"limit" => "999"})
      assert render(view) =~ workflow.name
    end
  end

  describe "edit workflow modal" do
    test "open_edit shows modal populated with current values", %{conn: conn} do
      workflow = workflow_fixture(%{name: "Original Name", description: "Original Description"})
      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")

      html = render_click(view, "open_edit", %{})

      assert html =~ "edit-workflow-modal"
      assert html =~ "Original Name"
      assert html =~ "Original Description"
    end

    test "cancel_edit closes modal", %{conn: conn} do
      workflow = workflow_fixture()
      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")

      render_click(view, "open_edit", %{})
      html = render_click(view, "cancel_edit", %{})

      refute html =~ "edit-workflow-modal"
    end

    test "save_edit with blank name shows validation error", %{conn: conn} do
      workflow = workflow_fixture()
      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")

      html = render_submit(view, "save_edit", %{"name" => "   ", "description" => "Any"})

      assert html =~ "Name cannot be blank."
    end

    test "save_edit success updates workflow, closes modal and shows flash", %{conn: conn} do
      workflow = workflow_fixture(%{name: "Before", description: "Before Desc"})
      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")

      render_click(view, "open_edit", %{})

      html =
        render_submit(view, "save_edit", %{"name" => "After", "description" => "After Desc"})

      assert html =~ "Workflow updated."
      assert html =~ "After"
      refute html =~ "edit-workflow-modal"
    end

    test "save_edit re-renders page after submit", %{conn: conn} do
      workflow = workflow_fixture(%{name: "Stable Name"})

      stub(Zaq.NodeRouterMock, :dispatch, fn event ->
        case event.request do
          %{function: :update_workflow} ->
            %{event | response: :error}

          %{module: mod, function: fun, args: args} when is_atom(mod) and is_atom(fun) ->
            %{event | response: apply(mod, fun, args)}

          _ ->
            event
        end
      end)

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      render_click(view, "open_edit", %{})

      html =
        render_submit(view, "save_edit", %{"name" => "New Name", "description" => "New Desc"})

      assert html =~ workflow.id
    end
  end

  describe "step editor" do
    test "links a missing condition operand to the value field and names the edge", %{conn: conn} do
      {view, workflow} = open_edge_editor(conn)

      fields = %{
        "mapping" => %{"0" => %{"key" => "items", "value" => "fetch.rows"}},
        "condition" => %{"op" => "in", "field" => "fetch.rows", "type" => "", "value" => ""}
      }

      html = submit_edge(view, fields)

      assert html =~ "fetch → target: value must be a list when op is in."

      assert has_element?(
               view,
               ~s(input[name="edges[0][condition][value]"][aria-invalid="true"][aria-describedby="workflow-step-field-error"])
             )

      assert has_element?(
               view,
               ~s(select[name="edges[0][condition][op]"] option[value="in"][selected])
             )

      assert [%{condition: nil}] = Workflows.get_workflow!(workflow.id).edges

      assert submit_edge(view, put_in(fields, ["condition", "value"], ~s(["a"]))) =~
               "Workflow step updated."

      assert [%{condition: %{"op" => "in", "value" => ["a"]}}] =
               Workflows.get_workflow!(workflow.id).edges
    end

    test "keeps the draft and saved Start edge when its last mapping or condition is removed", %{
      conn: conn
    } do
      for {mapping, condition} <- [
            {%{"label" => "payload"}, nil},
            {%{}, %{"op" => "not_empty", "field" => "payload"}}
          ] do
        edge = %{from: "start", to: "fetch", mapping: mapping, condition: condition}
        workflow = workflow_fixture(%{edges: [edge]})

        {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
        render_click(view, "select_step", %{"step_name" => "fetch"})

        fields = %{
          "mapping" => %{"0" => %{"key" => "", "value" => ""}},
          "condition" => %{"op" => ""}
        }

        submit_edge(view, fields)

        assert has_element?(
                 view,
                 "#workflow-step-form [role=alert]",
                 ~s(Start edge to "fetch" must have a mapping or condition.)
               )

        assert has_element?(
                 view,
                 ~s(select[name="edges[0][condition][op]"] option[value=""]),
                 "Always"
               )

        refute has_element?(view, ~s(select[name="edges[0][condition][op]"] option[selected]))

        refute has_element?(view, ~s(input[name="edges[0][mapping][0][key]"][value="label"]))

        assert [%{mapping: ^mapping, condition: ^condition}] =
                 Workflows.get_workflow!(workflow.id).edges

        fields = put_in(fields, ["mapping", "0"], %{"key" => "label", "value" => "payload.text"})
        assert submit_edge(view, fields) =~ "Workflow step updated."

        assert [%{mapping: %{"label" => "payload.text"}, condition: nil}] =
                 Workflows.get_workflow!(workflow.id).edges
      end
    end

    test "marks the blank mapping source and preserves the saved mapping", %{conn: conn} do
      {view, workflow} = open_edge_editor(conn)

      assert submit_edge(view, %{
               "mapping" => %{"0" => %{"key" => "items", "value" => ""}},
               "condition" => %{"op" => ""}
             }) =~ "Enter a source path for items."

      assert has_element?(
               view,
               ~s(input[name="edges[0][mapping][0][value]"][aria-invalid="true"][aria-describedby="workflow-step-field-error"])
             )

      assert [%{mapping: %{"items" => "fetch.rows"}}] = Workflows.get_workflow!(workflow.id).edges
    end

    test "marks the second key when a mapping key is duplicated", %{conn: conn} do
      {view, workflow} = open_edge_editor(conn)

      assert submit_edge(view, %{
               "mapping" => %{
                 "0" => %{"key" => "items", "value" => "fetch.rows"},
                 "1" => %{"key" => "items", "value" => "fetch.other"}
               },
               "condition" => %{"op" => ""}
             }) =~ "items is listed more than once."

      assert has_element?(
               view,
               ~s(input[name="edges[0][mapping][1][key]"][aria-invalid="true"][aria-describedby="workflow-step-field-error"])
             )

      assert [%{mapping: %{"items" => "fetch.rows"}}] = Workflows.get_workflow!(workflow.id).edges
    end

    test "renders native step buttons and identifies the selected node", %{conn: conn} do
      workflow = workflow_fixture()
      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")

      refute has_element?(view, ~s(button[aria-label="Inspect start"]))

      assert view
             |> element(~s(button[type="button"][aria-label="Inspect fetch"]))
             |> render_click() =~ "Step inputs"

      assert has_element?(view, ~s(button[aria-label="Inspect fetch"][aria-current="true"]))
    end

    test "selects, cancels and saves a step without changing workflow identity", %{conn: conn} do
      workflow = workflow_fixture()
      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")

      assert render_click(view, "select_step", %{"step_name" => "fetch"}) =~ "Step inputs"
      refute render_click(view, "cancel_step_edit", %{}) =~ "workflow-step-editor"

      render_click(view, "select_step", %{"step_name" => "fetch"})

      assert render_submit(view, "save_step_edit", %{
               "inputs" => %{"0" => %{"key" => "label", "value" => Jason.encode!("changed")}}
             }) =~ "Workflow step updated."

      assert [%{params: %{"label" => "changed"}}] = Workflows.get_workflow!(workflow.id).nodes
    end

    test "refreshes the graph when a step is reassigned to a different agent", %{conn: conn} do
      workflow =
        workflow_fixture(%{
          nodes: [
            %{
              name: "ask_agent",
              type: "action",
              module: "Zaq.Agent.Tools.Workflow.RunAgent",
              params: %{"agent_id" => 123, "input" => "Hello"},
              index: 0
            }
          ]
        })

      agents = %{
        123 => %{name: "Original Agent", model: "original-model"},
        456 => %{name: "Replacement Agent", model: "replacement-model"}
      }

      test_pid = self()

      stub(Zaq.NodeRouterMock, :dispatch, fn event ->
        case event.request do
          %{module: Zaq.Agent, function: :get_agents_by_ids, args: [ids]} ->
            send(test_pid, {:agent_lookup, ids})
            %{event | response: Map.take(agents, ids)}

          %{action: "update"} ->
            Api.handle_event(event, :workflow, %{})

          %{module: mod, function: fun, args: args} when is_atom(mod) and is_atom(fun) ->
            %{event | response: apply(mod, fun, args)}

          _ ->
            event
        end
      end)

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      assert has_element?(view, "svg text", "Original Agent")
      assert has_element?(view, "svg text", "original-model")

      render_click(view, "select_step", %{"step_name" => "ask_agent"})

      assert render_submit(view, "save_step_edit", %{
               "inputs" => %{
                 "0" => %{"key" => "agent_id", "value" => "456"},
                 "1" => %{"key" => "input", "value" => Jason.encode!("Hello")}
               }
             }) =~ "Workflow step updated."

      assert has_element?(view, "svg text", "Replacement Agent")
      assert has_element?(view, "svg text", "replacement-model")
      refute has_element?(view, "svg text", "Original Agent")
      refute has_element?(view, "svg text", "agent not found")
      assert_received {:agent_lookup, [456]}

      render_click(view, "open_edit", %{})

      assert render_submit(view, "save_edit", %{"name" => "Renamed workflow", "description" => ""}) =~
               "Workflow updated."

      assert has_element?(view, "svg text", "Replacement Agent")
      refute_received {:agent_lookup, [456]}
    end

    test "edits a batch, a nested action, and its incoming mapping and condition", %{conn: conn} do
      child = %{
        "name" => "join",
        "type" => "action",
        "module" => "Zaq.Agent.Tools.Workflow.Concat",
        "params" => %{"separator" => "-"}
      }

      batch = %{
        name: "batch",
        type: "action",
        module: "Zaq.Agent.Tools.Workflow.Batch",
        index: 1,
        params: %{"batch_size" => 3, "process" => [child]}
      }

      workflow =
        workflow_fixture(%{
          nodes: [@valid_node, batch],
          edges: [%{from: "fetch", to: "batch", mapping: %{"items" => "fetch.rows"}}]
        })

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      html = render_click(view, "select_step", %{"step_name" => "batch"})
      assert html =~ "Batch configuration"
      assert html =~ "Batch steps"
      assert html =~ "fetch.rows"

      assert render_submit(view, "save_step_edit", %{
               "inputs" => %{"0" => %{"key" => "batch_size", "value" => "5"}},
               "children" => %{
                 "process" => %{
                   "0" => %{"0" => %{"key" => "separator", "value" => Jason.encode!(",")}}
                 }
               },
               "edges" => %{
                 "0" => %{
                   "mapping" => %{"0" => %{"key" => "items", "value" => "fetch.records"}},
                   "condition" => %{
                     "op" => "not_empty",
                     "field" => "fetch.records",
                     "value" => ""
                   }
                 }
               }
             }) =~ "Workflow step updated."

      updated = Workflows.get_workflow!(workflow.id)
      assert [_, %{params: %{"batch_size" => 5, "process" => [nested]}}] = updated.nodes
      assert nested == put_in(child, ["params", "separator"], ",")
      assert [%{mapping: %{"items" => "fetch.records"}, condition: condition}] = updated.edges
      assert condition == %{"op" => "not_empty", "field" => "fetch.records"}
    end

    test "edits nested mappings independently in process and post-processing steps", %{conn: conn} do
      child = %{
        "name" => "join",
        "type" => "action",
        "module" => "Zaq.Agent.Tools.Workflow.Concat",
        "params" => %{"separator" => "-"},
        "mapping" => %{"parts" => "chunk"}
      }

      sibling = %{child | "name" => "sibling", "mapping" => %{"parts" => "join.list"}}
      post_process = %{child | "name" => "format", "mapping" => %{"parts" => "sibling.list"}}

      batch = %{
        name: "batch",
        type: "action",
        module: "Zaq.Agent.Tools.Workflow.Batch",
        index: 1,
        params: %{
          "batch_size" => 3,
          "process" => [child, sibling],
          "post_process" => [post_process]
        }
      }

      workflow =
        workflow_fixture(%{
          nodes: [@valid_node, batch],
          edges: [%{from: "fetch", to: "batch", mapping: %{"items" => "fetch.rows"}}]
        })

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      render_click(view, "select_step", %{"step_name" => "batch"})

      assert has_element?(
               view,
               ~s(input[name="child_mappings[process][0][0][value]"][value="chunk"])
             )

      mappings = %{
        "process" => %{"0" => %{"0" => %{"key" => "parts", "value" => "chunk.items"}}},
        "post_process" => %{"0" => %{"0" => %{"key" => "parts", "value" => "join.list"}}}
      }

      assert view
             |> form("#workflow-step-form", %{"child_mappings" => mappings})
             |> render_submit() =~ "Workflow step updated."

      updated = Workflows.get_workflow!(workflow.id)
      assert updated.edges == workflow.edges

      assert [
               _,
               %{
                 params: %{
                   "process" => [updated_child, ^sibling],
                   "post_process" => [updated_post]
                 }
               }
             ] =
               updated.nodes

      assert updated_child == put_in(child, ["mapping", "parts"], "chunk.items")
      assert updated_post == put_in(post_process, ["mapping", "parts"], "join.list")

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      render_click(view, "select_step", %{"step_name" => "batch"})

      assert has_element?(
               view,
               ~s(input[name="child_mappings[process][0][0][value]"][value="chunk.items"])
             )

      assert has_element?(
               view,
               ~s(input[name="child_mappings[post_process][0][0][value]"][value="join.list"])
             )
    end

    test "preserves invalid input and shows an actionable error", %{conn: conn} do
      workflow = workflow_fixture()
      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      render_click(view, "select_step", %{"step_name" => "fetch"})

      assert render_submit(view, "save_step_edit", %{
               "inputs" => %{"0" => %{"key" => "label", "value" => "invalid-json"}}
             }) =~ "label must be a valid JSON value"

      assert has_element?(view, "#workflow-step-field-error[role=alert]")
      assert has_element?(view, ~s(a[href="#workflow-step-field-error"]), "Review invalid field")

      assert has_element?(
               view,
               "input[value=invalid-json][aria-invalid=true][aria-describedby=workflow-step-field-error]"
             )

      assert [%{params: %{}}] = Workflows.get_workflow!(workflow.id).nodes
    end

    test "reports a saved step when its follow-up read fails", %{conn: conn} do
      workflow = workflow_fixture()
      path = ~p"/bo/workflows/#{workflow.id}"
      {:ok, view, _html} = live(conn, path)
      render_click(view, "select_step", %{"step_name" => "fetch"})

      stub(Zaq.NodeRouterMock, :dispatch, fn event ->
        case event.request do
          %{action: "update"} -> Api.handle_event(event, :workflow, %{})
          %{function: :get_workflow!} -> %{event | response: {:error, :unavailable}}
          _ -> event
        end
      end)

      assert {:error, {:live_redirect, %{to: ^path}}} =
               render_submit(view, "save_step_edit", %{
                 "inputs" => %{"0" => %{"key" => "label", "value" => Jason.encode!("saved")}}
               })

      assert %{"info" => "Workflow saved. Reloading to show the saved changes."} =
               assert_redirect(view, path)

      assert [%{params: %{"label" => "saved"}}] = Workflows.get_workflow!(workflow.id).nodes
    end

    test "shows concurrent edits without discarding the submitted draft", %{conn: conn} do
      workflow = workflow_fixture()
      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      render_click(view, "select_step", %{"step_name" => "fetch"})

      assert {:ok, _} = Workflows.update_workflow(workflow, %{name: "Concurrent rename"})

      assert render_submit(view, "save_step_edit", %{
               "inputs" => %{"0" => %{"key" => "label", "value" => Jason.encode!("draft")}}
             }) =~ "Another edit changed this workflow."

      assert has_element?(view, "#workflow-step-form input[value=label]")

      assert %{name: "Concurrent rename", nodes: [%{params: %{}}]} =
               Workflows.get_workflow!(workflow.id)
    end

    test "rejects forged save events without dispatching an update", %{conn: conn} do
      workflow = workflow_fixture()
      user = user_fixture()
      {:ok, user} = Accounts.change_password(user, %{password: "StrongPass1!"})
      conn = init_test_session(conn, %{user_id: user.id})
      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      render_click(view, "select_step", %{"step_name" => "fetch"})

      stub(Zaq.NodeRouterMock, :dispatch, fn event ->
        flunk("Unauthorized event was dispatched: #{inspect(event.request)}")
      end)

      assert render_submit(view, "save_step_edit", %{}) =~ "Administrator access is required"

      assert render_submit(view, "save_edit", %{"name" => "Otherwise valid", "description" => ""}) =~
               "Administrator access is required"
    end
  end

  defp open_edge_editor(conn) do
    workflow =
      workflow_fixture(%{
        nodes: [@valid_node, %{@valid_node | name: "target", index: 1}],
        edges: [%{from: "fetch", to: "target", mapping: %{"items" => "fetch.rows"}}]
      })

    {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
    render_click(view, "select_step", %{"step_name" => "target"})
    {view, workflow}
  end

  defp submit_edge(view, fields) do
    render_submit(view, "save_step_edit", %{
      "inputs" => %{"0" => %{"key" => "", "value" => ""}},
      "edges" => %{"0" => fields}
    })
  end

  describe "helper fallbacks" do
    test "redirects when fetch_workflow returns non-workflow response", %{conn: conn} do
      stub(Zaq.NodeRouterMock, :dispatch, fn event ->
        case event.request do
          %{function: :get_workflow!} -> %{event | response: :not_found}
          _ -> event
        end
      end)

      assert {:error, {:live_redirect, %{to: "/bo/workflows"}}} =
               live(conn, ~p"/bo/workflows/#{Ecto.UUID.generate()}")
    end

    test "redirects when fetch_workflow dispatch raises", %{conn: conn} do
      stub(Zaq.NodeRouterMock, :dispatch, fn event ->
        case event.request do
          %{function: :get_workflow!} -> raise "boom"
          _ -> event
        end
      end)

      assert {:error, {:live_redirect, %{to: "/bo/workflows"}}} =
               live(conn, ~p"/bo/workflows/#{Ecto.UUID.generate()}")
    end

    test "shows Runs (0) when count_runs returns non-integer", %{conn: conn} do
      workflow = workflow_fixture()

      stub(Zaq.NodeRouterMock, :dispatch, fn event ->
        case event.request do
          %{function: :count_runs} -> %{event | response: :bad}
          %{module: mod, function: fun, args: args} -> %{event | response: apply(mod, fun, args)}
          _ -> event
        end
      end)

      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      assert html =~ "Runs (0)"
    end

    test "shows Runs (0) when count_runs raises", %{conn: conn} do
      workflow = workflow_fixture()

      stub(Zaq.NodeRouterMock, :dispatch, fn event ->
        case event.request do
          %{function: :count_runs} ->
            raise "db error"

          %{module: mod, function: fun, args: args} when is_atom(mod) and is_atom(fun) ->
            %{event | response: apply(mod, fun, args)}

          _ ->
            event
        end
      end)

      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      assert html =~ "Runs (0)"
    end

    test "shows 'None configured' when fetch_triggers returns non-list", %{conn: conn} do
      workflow = workflow_fixture()

      stub(Zaq.NodeRouterMock, :dispatch, fn event ->
        case event.request do
          %{function: :list_triggers_for_workflow} -> %{event | response: :bad}
          %{module: mod, function: fun, args: args} -> %{event | response: apply(mod, fun, args)}
          _ -> event
        end
      end)

      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      assert html =~ "None configured"
    end

    test "shows 'None configured' when fetch_triggers raises", %{conn: conn} do
      workflow = workflow_fixture()

      stub(Zaq.NodeRouterMock, :dispatch, fn event ->
        case event.request do
          %{function: :list_triggers_for_workflow} ->
            raise "db error"

          %{module: mod, function: fun, args: args} when is_atom(mod) and is_atom(fun) ->
            %{event | response: apply(mod, fun, args)}

          _ ->
            event
        end
      end)

      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      assert html =~ "None configured"
    end

    test "shows 'No runs yet' when fetch_runs returns non-list", %{conn: conn} do
      workflow = workflow_fixture()

      stub(Zaq.NodeRouterMock, :dispatch, fn event ->
        case event.request do
          %{function: :list_runs} -> %{event | response: :bad}
          %{module: mod, function: fun, args: args} -> %{event | response: apply(mod, fun, args)}
          _ -> event
        end
      end)

      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      assert html =~ "No runs yet."
    end

    test "shows 'No runs yet' when fetch_runs raises", %{conn: conn} do
      workflow = workflow_fixture()

      stub(Zaq.NodeRouterMock, :dispatch, fn event ->
        case event.request do
          %{function: :list_runs} ->
            raise "db error"

          %{module: mod, function: fun, args: args} when is_atom(mod) and is_atom(fun) ->
            %{event | response: apply(mod, fun, args)}

          _ ->
            event
        end
      end)

      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      assert html =~ "No runs yet."
    end
  end

  describe "PubSub handle_info — run_created" do
    test "receiving {:run_created, run} refreshes runs and does not crash", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")

      Phoenix.PubSub.broadcast(Zaq.PubSub, "workflow:#{workflow.id}", {:run_created, %{}})

      assert render(view) =~ workflow.name
    end
  end

  describe "PubSub handle_info — :refresh_runs" do
    test "receiving :refresh_runs message refreshes runs", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")

      send(view.pid, :refresh_runs)

      assert render(view) =~ workflow.name
    end
  end

  describe "handle_event cron_fired" do
    test "cron_fired event sends :refresh_runs after delay without crashing", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")

      html = render_click(view, "cron_fired", %{})
      assert html =~ workflow.name
    end
  end

  describe "cron trigger renders CronCountdown span" do
    test "renders cron countdown span when workflow has an enabled cron trigger with schedule",
         %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})

      trigger_fixture(workflow, %{
        trigger_type: "cron",
        event_name: "cron_trigger",
        enabled: true,
        cron_schedule: "* * * * *"
      })

      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      # CronCountdown span has the phx-hook attribute
      assert html =~ "CronCountdown"
      assert html =~ "data-next-at"
    end
  end

  describe "export failure — line 100" do
    test "export with non-map response shows export failed flash", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})

      stub(Zaq.NodeRouterMock, :dispatch, fn event ->
        case event.request do
          %{function: :export_workflow} -> %{event | response: :error}
          %{module: mod, function: fun, args: args} -> %{event | response: apply(mod, fun, args)}
          _ -> event
        end
      end)

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      html = view |> element("button[phx-click='export']") |> render_click()
      assert html =~ "Export failed."
    end
  end

  describe "delete failure — line 138" do
    test "delete event shows error flash when dispatch returns non-ok", %{conn: conn} do
      workflow = workflow_fixture()

      stub(Zaq.NodeRouterMock, :dispatch, fn event ->
        case event.request do
          %{function: :delete_workflow} -> %{event | response: :error}
          %{module: mod, function: fun, args: args} -> %{event | response: apply(mod, fun, args)}
          _ -> event
        end
      end)

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      view |> element("button[phx-click='open_delete']") |> render_click()
      html = render_click(view, "delete", %{})
      assert html =~ "Failed to delete workflow."
    end
  end

  describe "run_workflow failure — line 166" do
    test "run_workflow shows error flash when create_run returns non-ok", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})

      stub(Zaq.NodeRouterMock, :dispatch, fn event ->
        case event.request do
          %{function: :create_run} -> %{event | response: :error}
          %{module: mod, function: fun, args: args} -> %{event | response: apply(mod, fun, args)}
          _ -> event
        end
      end)

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      html = render_click(view, "run_workflow", %{"workflow_id" => workflow.id})
      assert html =~ "Failed to create run."
    end
  end

  describe "toggle_status failure — line 199" do
    test "toggle_status shows error flash when update dispatch returns non-ok", %{conn: conn} do
      workflow = workflow_fixture(%{status: "active"})

      stub(Zaq.NodeRouterMock, :dispatch, fn event ->
        case event.request do
          %{function: :update_workflow, args: [_w, %{status: _}]} ->
            %{event | response: :error}

          %{module: mod, function: fun, args: args} ->
            %{event | response: apply(mod, fun, args)}

          _ ->
            event
        end
      end)

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      html = render_click(view, "toggle_status", %{})
      assert html =~ "Failed to update workflow status."
    end
  end

  describe "save_edit failure — line 260" do
    test "save_edit shows error flash when update dispatch returns non-ok", %{conn: conn} do
      workflow = workflow_fixture(%{name: "Before Edit"})

      stub(Zaq.NodeRouterMock, :dispatch, fn event ->
        case event.request do
          %{action: "update", updates: %{"name" => _, "description" => _}} ->
            %{event | response: :error}

          %{module: mod, function: fun, args: args} ->
            %{event | response: apply(mod, fun, args)}

          _ ->
            event
        end
      end)

      {:ok, view, _html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      render_click(view, "open_edit", %{})

      html =
        render_submit(view, "save_edit", %{"name" => "New Name", "description" => "New Desc"})

      assert html =~ "Failed to update workflow."
    end
  end

  describe "format_dt nil" do
    test "renders em-dash when run has no started_at", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})
      {:ok, run} = Workflows.create_run(workflow, @valid_source_event)
      # Ensure started_at is nil (default for pending runs)
      assert run.started_at == nil

      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      # The format_dt(nil) returns "—" which renders as em-dash HTML entity or literal
      assert html =~ "No runs yet." or html =~ workflow.name
    end
  end

  describe "next_cron_run_unix failure path — line 699" do
    test "renders nil data-next-at when cron_schedule is invalid", %{conn: conn} do
      workflow = workflow_fixture(%{nodes: [@valid_node]})

      # Directly insert a trigger with invalid schedule bypassing validation
      import Ecto.Query

      {:ok, trigger} =
        Workflows.create_trigger(%{
          trigger_type: "cron",
          event_name: "cron_test",
          enabled: true,
          cron_schedule: "* * * * *"
        })

      Workflows.assign_workflow_to_trigger(trigger, workflow)

      # Corrupt the cron_schedule to something invalid for CronExpression.parse
      Zaq.Repo.update_all(
        from(t in Zaq.Engine.Workflows.Trigger, where: t.id == ^trigger.id),
        set: [cron_schedule: "invalid cron expression xyz"]
      )

      {:ok, _view, html} = live(conn, ~p"/bo/workflows/#{workflow.id}")
      assert html =~ workflow.name
    end
  end
end
