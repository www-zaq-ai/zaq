defmodule ZaqWeb.Components.RoutingRulesTest do
  use ZaqWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Zaq.AccountsFixtures
  import ZaqWeb.RoutingRulesHelpers

  alias Zaq.Accounts.Person
  alias Zaq.Engine.IncomingMessageRouting
  alias Zaq.Repo

  defmodule RoutingFixtureLive do
    use ZaqWeb, :live_view

    def mount(_params, session, socket),
      do: {:ok, assign(socket, Map.new(session, &session_assign/1))}

    defp session_assign({"user_id", id}), do: {:user, %{id: id}}
    defp session_assign({"person_id", id}), do: {:scope, %{person_id: id}}

    def render(assigns) do
      ~H"""
      <.live_component
        module={ZaqWeb.Components.RoutingRules}
        id="global"
        label="Global"
        scope={%{}}
        current_user={@user}
      />
      <form id="parent-form" phx-submit="save">
        <.live_component
          module={ZaqWeb.Components.RoutingRules}
          id="person"
          label="Person"
          scope={@scope}
          current_user={@user}
        />
      </form>
      """
    end
  end

  setup do
    person = Repo.insert!(%Person{full_name: "Exact routing scope"})
    %{scope: %{person_id: person.id}, person_id: person.id}
  end

  test "saves a nested draft independently, retains the global count and never writes a cancelled duplicate",
       %{conn: conn, scope: scope, person_id: person_id} do
    user = admin_fixture(%{must_change_password: false})
    {:ok, view, _html} = fixture(conn, user.id, person_id)

    assert has_element?(view, "#global", "Unconfigured")
    assert has_element?(view, "#person", "0 rules")
    editor = routing_editor(view, "person")
    assert render(view) =~ "No rules at this scope."

    render_click(editor, "new_rule")
    render_click(editor, "condition_group", %{"path" => "root"})

    change_rule(editor, ["condition", "root-0-0", "key"], %{
      "condition" => %{"root-0-0" => %{"key" => "is_dm"}}
    })

    change_rule(editor, ["condition", "root-0-0", "value"], %{
      "condition" => %{"root-0-0" => %{"value" => "false"}}
    })

    render_submit(editor, "apply_rule")
    add_always(editor)

    refute render(view) =~ "Run preview"
    assert render_click(editor, "toggle_preview") =~ "Facts you leave out are treated as unknown."

    render_change(editor, "change_preview", %{
      "_target" => ["preview_field"],
      "preview_field" => "is_dm"
    })

    html =
      render_submit(editor, "preview_rules", %{
        "facts" => %{"is_dm" => "false"},
        "chat" => "true"
      })

    feedback =
      Regex.scan(~r/(?:role="alert"[^>]*>|Result: )\s*([^<]+)/, html, capture: :all_but_first)

    assert ["Workflow-only (None)"] in feedback
    refute html =~ "Did not match"

    refute render_click(editor, "remove_preview_fact", %{"key" => "is_dm"}) =~
             ~s(id="person-preview-is_dm")

    assert render_submit(editor, "preview_rules", %{"chat" => "true"}) =~ "Did not match"
    refute render_click(editor, "toggle_preview") =~ "Run preview"

    assert IncomingMessageRouting.list_rules(scope) == []
    render_click(editor, "save_rules")
    assert [builder, fallback] = IncomingMessageRouting.list_rules(scope)
    assert builder.position == 1
    assert fallback.position == nil
    assert fallback.routing_mode == :none
    assert has_element?(view, "#global", "0 rules")
    assert has_element?(view, "#person", "2 rules")
    assert [condition] = Repo.preload(builder, :condition_workflow).condition_workflow.nodes
    assert [%{"conditions" => [%{"value" => false}]}] = condition.params["conditions"]

    render_click(editor, "save_rules")
    assert [unchanged, _] = IncomingMessageRouting.list_rules(scope)
    assert unchanged.condition_workflow_id == builder.condition_workflow_id

    render_click(editor, "duplicate_rule", %{"id" => "0"})
    render_click(editor, "close_rules")
    assert IncomingMessageRouting.list_rules(scope) == [builder, fallback]
  end

  test "text presence can be authored and previewed with boolean controls", %{
    conn: conn,
    person_id: person_id
  } do
    user = admin_fixture(%{must_change_password: false})
    {:ok, view, _html} = fixture(conn, user.id, person_id)
    editor = routing_editor(view, "person")
    render_click(editor, "new_rule")
    assert render_click(editor, "condition_add", %{"path" => "root"}) =~ "Has text"

    change_rule(editor, ["condition", "root-0", "key"], %{
      "condition" => %{"root-0" => %{"key" => "has_text"}}
    })

    change_rule(editor, ["condition", "root-0", "value"], %{
      "condition" => %{"root-0" => %{"value" => "false"}}
    })

    render_submit(editor, "apply_rule")
    render_click(editor, "toggle_preview")

    html =
      render_change(editor, "change_preview", %{
        "_target" => ["preview_field"],
        "preview_field" => "has_text"
      })

    assert html =~ ~s(name="facts[has_text]")

    assert render_submit(editor, "preview_rules", %{"facts" => %{"has_text" => "false"}}) =~
             "Matched"

    assert render_submit(editor, "preview_rules", %{"facts" => %{"has_text" => "true"}}) =~
             "Did not match"
  end

  test "a stale save keeps the draft and preserves the other writer's rule",
       %{conn: conn, scope: scope, person_id: person_id} do
    user = admin_fixture(%{must_change_password: false})
    {:ok, view, _html} = fixture(conn, user.id, person_id)
    editor = routing_editor(view, "person")
    add_always(editor)
    {:ok, rule} = IncomingMessageRouting.upsert_rule(scope, %{routing_mode: :none})
    assert render_click(editor, "save_rules") =~ "These rules changed since you opened them"
    assert render(view) =~ "Always"
    assert IncomingMessageRouting.list_rules(scope) == [rule]
  end

  test "a staff user cannot read or open administrative routing",
       %{conn: conn, person_id: person_id} do
    user = staff_fixture(%{must_change_password: false})
    {:ok, view, _html} = fixture(conn, user.id, person_id)
    assert has_element?(view, "#person", "Routing rules unavailable")
    refute has_element?(view, "#person-manage")
    refute render_click(with_target(view, "#person"), "open_rules") =~ "Routing rules · Person"
  end

  defp fixture(conn, user_id, person_id) do
    live_isolated(conn, RoutingFixtureLive,
      session: %{"user_id" => user_id, "person_id" => person_id}
    )
  end
end
