defmodule ZaqWeb.Live.BO.System.PeopleLiveTest do
  use ZaqWeb.ConnCase, async: true, group: :people_permission_grants

  import Ecto.Query
  import Phoenix.LiveViewTest
  import Zaq.AccountsFixtures
  import Zaq.CommunicationFixtures
  import Zaq.SystemConfigFixtures
  import ZaqWeb.RoutingRulesHelpers

  alias Zaq.Accounts
  alias Zaq.Accounts.People
  alias Zaq.Accounts.PeoplePermissionGrant
  alias Zaq.Accounts.PeoplePermissions
  alias Zaq.Accounts.PersonChannel
  alias Zaq.Accounts.PersonSession
  alias Zaq.Channels.RetrievalChannel
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Engine.IncomingMessageRouting
  alias Zaq.Ingestion
  alias Zaq.Ingestion.Document
  alias Zaq.Repo
  alias ZaqWeb.Live.BO.System.PeopleLive

  setup %{conn: conn} do
    Enum.each(PersonChannel.supported_platforms(), &connector_fixture/1)
    user = admin_fixture(%{username: "people_live_admin_#{System.unique_integer([:positive])}"})
    {:ok, user} = Accounts.change_password(user, %{password: "StrongPass1!"})
    conn = init_test_session(conn, %{user_id: user.id})

    %{conn: conn, user: user}
  end

  defp person_fixture(attrs \\ %{}) do
    {:ok, person} =
      Map.merge(
        %{
          "full_name" => "Person #{System.unique_integer([:positive])}",
          "email" => "p#{System.unique_integer([:positive])}@example.com"
        },
        attrs
      )
      |> People.create_person()

    if person.email do
      {:ok, _} =
        People.add_channel(
          scoped_channel_attrs(%{
            person_id: person.id,
            platform: "email",
            channel_identifier: person.email
          })
        )
    end

    People.get_person_with_channels!(person.id)
  end

  defp team_fixture(attrs \\ %{}) do
    {:ok, team} =
      People.create_team(Map.merge(%{name: "Team #{System.unique_integer([:positive])}"}, attrs))

    team
  end

  defp channel_fixture(person, attrs) do
    {:ok, channel} =
      People.add_channel(
        Map.merge(
          %{
            "person_id" => person.id,
            "platform" => "slack",
            "channel_identifier" => "@chan-#{System.unique_integer([:positive])}"
          },
          attrs
        )
        |> scoped_channel_attrs()
      )

    channel
  end

  test "selected person renders safe active sessions and revokes through confirmation", %{
    conn: conn
  } do
    person = person_fixture()
    now = DateTime.utc_now(:second)
    expires_at = DateTime.add(now, 3600)
    Zaq.TimezoneTestHelpers.stub_system_timezone("GMT+03:00")

    session =
      %PersonSession{}
      |> PersonSession.changeset(%{
        person_id: person.id,
        token_digest: :crypto.strong_rand_bytes(32),
        inserted_at: now,
        updated_at: now,
        expires_at: expires_at
      })
      |> Repo.insert!()

    {:ok, view, _} = live(conn, ~p"/bo/people")
    render_click(view, "select_person", %{"id" => to_string(person.id)})

    assert has_element?(view, "#person-active-sessions")
    assert has_element?(view, "#revoke-person-session-#{session.id}")
    assert render(view) =~ Calendar.strftime(DateTime.add(now, 3, :hour), "%Y-%m-%d %H:%M")
    assert render(view) =~ Calendar.strftime(DateTime.add(expires_at, 3, :hour), "%Y-%m-%d %H:%M")
    assert render(view) =~ "Never"
    refute render(view) =~ "Created (UTC)"
    refute render(view) =~ "Expires (UTC)"
    refute render(view) =~ "token_digest"

    render_click(view, "open_revoke_session", %{"id" => Ecto.UUID.generate()})
    assert render(view) =~ "Session is no longer available"
    render_click(view, "open_revoke_session", %{"id" => session.id})
    assert has_element?(view, "#person-session-confirmation")
    assert render(view) =~ "bg-red-50"
    assert render(view) =~ "border-red-200"
    assert render(view) =~ "bg-red-600"
    render_click(view, "cancel_session_revoke")
    refute has_element?(view, "#person-session-confirmation")
    render_click(view, "open_revoke_session", %{"id" => session.id})
    render_click(view, "confirm_session_revoke")
    refute has_element?(view, "#person-active-sessions")
  end

  test "revoke-all confirmation preserves its server target through cancel and success", %{
    conn: conn
  } do
    person = person_fixture()
    other = person_fixture()
    now = DateTime.utc_now(:second)

    sessions =
      for owner <- [person, person, other] do
        %PersonSession{}
        |> PersonSession.changeset(%{
          person_id: owner.id,
          token_digest: :crypto.strong_rand_bytes(32),
          expires_at: DateTime.add(now, 3600)
        })
        |> Repo.insert!()
      end

    {:ok, view, _} = live(conn, ~p"/bo/people?person_id=#{person.id}")
    render_click(view, "open_revoke_all_sessions")
    assert has_element?(view, "#person-session-confirmation")
    assert render(view) =~ "Revoke all active sessions for this person?"
    assert render(view) =~ "bg-red-50"
    assert render(view) =~ "border-red-200"
    assert render(view) =~ "text-red-700"
    assert render(view) =~ "bg-red-600"

    render_click(view, "cancel_session_revoke")
    refute has_element?(view, "#person-session-confirmation")

    render_click(view, "open_revoke_all_sessions")
    render_click(view, "confirm_session_revoke", %{"person_id" => other.id})
    refute has_element?(view, "#person-active-sessions")
    assert Enum.all?(Enum.take(sessions, 2), &Repo.get!(PersonSession, &1.id).revoked_at)
    assert Repo.get!(PersonSession, List.last(sessions).id).revoked_at == nil
  end

  test "session confirmation reports an action failure and closes", %{conn: conn} do
    person = person_fixture()

    %PersonSession{}
    |> PersonSession.changeset(%{
      person_id: person.id,
      token_digest: :crypto.strong_rand_bytes(32),
      expires_at: DateTime.add(DateTime.utc_now(:second), 3600)
    })
    |> Repo.insert!()

    {:ok, view, _} = live(conn, ~p"/bo/people?person_id=#{person.id}")
    render_click(view, "open_revoke_all_sessions")
    assert {:ok, _} = People.delete_person(person)
    render_click(view, "confirm_session_revoke")

    refute has_element?(view, "#person-session-confirmation")
    assert render(view) =~ "Session action failed. Reload and try again."
  end

  # ── Mount ─────────────────────────────────────────────────────────────────

  test "permissions tab writes independent desired states and reloads explicit grants", %{
    conn: conn
  } do
    Repo.delete_all(PeoplePermissionGrant)
    team = team_fixture()
    person = person_fixture()
    {:ok, view, _} = live(conn, ~p"/bo/people?person_id=#{person.id}")
    render_click(view, "switch_tab", %{"tab" => "permissions"})
    assert has_element?(view, "#people-permissions-table")
    refute has_element?(view, "#people-detail-pane")
    selector = "#permission-team-#{team.id}-share_conversations"
    view |> element(selector) |> render_click()
    assert has_element?(view, selector <> "[checked]")
    refute has_element?(view, "#permission-team-#{team.id}-access_message_history[checked]")
    params = %{"scope" => "everyone", "permission" => "access_profile", "enabled" => true}
    render_click(view, "set_permission", params)
    render_click(view, "set_permission", params)
    assert has_element?(view, "#permission-everyone-access_profile[checked]")
    render_click(view, "set_permission", %{params | "enabled" => false})
    refute has_element?(view, "#permission-everyone-access_profile[checked]")
    render_click(view, "switch_tab", %{"tab" => "teams"})
    render_click(view, "switch_tab", %{"tab" => "permissions"})
    assert has_element?(view, selector <> "[checked]")
  end

  test "permissions rejects forged input and survives a deleted matrix team", %{conn: conn} do
    Repo.delete_all(PeoplePermissionGrant)
    team = team_fixture()
    {:ok, view, _} = live(conn, ~p"/bo/people")
    render_click(view, "switch_tab", %{"tab" => "permissions"})

    for params <- [
          %{},
          %{"scope" => "everyone", "permission" => "access_profile"},
          %{"scope" => "everyone", "permission" => "access_profile", "enabled" => "false"},
          %{"scope" => "person-1", "permission" => "access_profile", "enabled" => true},
          %{"scope" => "everyone", "permission" => %{}, "enabled" => true}
        ] do
      assert render_click(view, "set_permission", params) =~ "Invalid permission change"
      assert PeoplePermissions.list_grants() == []
    end

    for enabled <- [true, false] do
      assert render_click(view, "set_permission", %{
               "scope" => "everyone",
               "permission" => "unknown",
               "enabled" => enabled
             }) =~ "Permission change failed"

      assert PeoplePermissions.list_grants() == []
      assert has_element?(view, "#people-permissions-table")
    end

    {:ok, _} = People.delete_team(team)

    assert view |> element("#permission-team-#{team.id}-access_profile") |> render_click() =~
             "Permission change failed"

    refute has_element?(view, "#permission-team-#{team.id}-access_profile")
    render_click(view, "switch_tab", %{"tab" => "never-an-atom-people"})
    assert has_element?(view, "#people-permissions-table")
    render_click(view, "switch_tab", %{})
    assert has_element?(view, "#people-permissions-table")
  end

  test "Gateway definitions are grouped, escaped and allow only revocation while offline", %{
    conn: conn
  } do
    read = %{
      key: "gateway.database.read",
      label: "Read database <schemas>",
      description: "Read external schemas",
      category: "Database",
      display_order: 10,
      available: true
    }

    register = %{
      read
      | key: "gateway.database.register",
        label: "Register database schemas",
        display_order: 20
    }

    assert {:ok, _} = PeoplePermissions.replace_external_definitions([register, read])
    assert [read_row, register_row] = PeoplePermissions.list_external_definitions()
    assert {:ok, _} = PeoplePermissions.grant_external(:everyone, read.key)

    {:ok, view, _} = live(conn, ~p"/bo/people")
    html = render_click(view, "switch_tab", %{"tab" => "permissions"})
    assert html =~ "Gateway — Database"
    assert html =~ "Read database &lt;schemas&gt;"
    assert html =~ "Register database schemas"
    assert has_element?(view, "#permission-everyone-access_profile")

    read_switch = "#permission-everyone-gateway-#{read_row.id}"
    register_switch = "#permission-everyone-gateway-#{register_row.id}"
    assert has_element?(view, read_switch <> "[checked]:not([disabled])")
    assert has_element?(view, register_switch <> "[disabled]:not([checked])")

    view |> element(read_switch) |> render_click()
    assert has_element?(view, read_switch <> "[disabled]:not([checked])")
    assert PeoplePermissions.list_external_grants() == []
  end

  test "permissions matrix works with only Everyone and person selection returns to People", %{
    conn: conn
  } do
    Repo.delete_all(PeoplePermissionGrant)
    everyone_id = People.everyone_team().id
    Repo.delete_all(from t in Zaq.Accounts.Team, where: t.id != ^everyone_id)
    person = person_fixture()
    {:ok, view, _} = live(conn, ~p"/bo/people")
    render_click(view, "switch_tab", %{"tab" => "permissions"})

    assert has_element?(view, "#people-permissions-table thead tr th:nth-child(2)", "Everyone")
    refute has_element?(view, "#people-permissions-table thead tr th:nth-child(3)")

    for permission <-
          ~w(access_profile edit_profile manage_credentials access_message_history share_conversations) do
      assert has_element?(view, "#permission-everyone-#{permission}")
    end

    view |> element("#permission-everyone-share_conversations") |> render_click()
    assert has_element?(view, "#permission-everyone-share_conversations[checked]")
    render_click(view, "switch_tab", %{"tab" => "people"})
    render_click(view, "select_person", %{"id" => to_string(person.id)})
    assert has_element?(view, "#people-detail-pane")
    assert has_element?(view, "#people-detail-pane .zaq-pill--success", "active")
    render_click(view, "switch_tab", %{"tab" => "permissions"})
    render_patch(view, ~p"/bo/people?person_id=#{person.id}")
    assert has_element?(view, "#people-detail-pane")
    refute has_element?(view, "#people-permissions-table")
  end

  for platform <- ["email", "telegram"],
      same_person <- [true, false],
      action <- ["new", "edit"] do
    test "#{action} #{platform} duplicate error retains fields, same person #{same_person}", %{
      conn: conn
    } do
      target = person_fixture(%{"email" => nil})
      owner = if unquote(same_person), do: target, else: person_fixture(%{"email" => nil})
      identifier = "duplicate-#{target.id}@example.com"

      channel_fixture(owner, %{
        "platform" => unquote(platform),
        "channel_identifier" => identifier
      })

      editable =
        channel_fixture(target, %{
          "platform" => unquote(platform),
          "channel_identifier" => "editable-#{target.id}"
        })

      {:ok, view, _} = live(conn, ~p"/bo/people")

      view
      |> element("[phx-click='select_person'][phx-value-id='#{target.id}']")
      |> render_click()

      if unquote(action) == "new" do
        view |> element("#add-channel-button") |> render_click()
        render_change(view, "validate", %{"channel" => %{"platform" => unquote(platform)}})
      else
        view
        |> element(
          "[phx-click='open_modal'][phx-value-entity='channel'][phx-value-action='edit'][phx-value-id='#{editable.id}']"
        )
        |> render_click()
      end

      duplicate =
        if unquote(platform) == "email",
          do: " " <> String.upcase(identifier) <> " ",
          else: identifier

      params = %{
        "channel" => %{
          "platform" => unquote(platform),
          "channel_identifier" => duplicate,
          "channel_config_id" => to_string(editable.channel_config_id)
        }
      }

      view |> form("#channel-modal-form", params) |> render_submit()

      assert has_element?(
               view,
               "#channel-modal-form",
               "This channel identifier is already assigned."
             )

      assert has_element?(
               view,
               "input[name='channel[channel_identifier]'][value='#{identifier}']"
             )

      # Resubmitting the retained canonical value reports the same error as the
      # original case/whitespace variant, on both add and edit.
      view
      |> form("#channel-modal-form", %{
        "channel" => %{
          "platform" => unquote(platform),
          "channel_identifier" => identifier,
          "channel_config_id" => to_string(editable.channel_config_id)
        }
      })
      |> render_submit()

      assert has_element?(
               view,
               "#channel-modal-form",
               "This channel identifier is already assigned."
             )

      assert People.get_channel(editable.id).channel_identifier == editable.channel_identifier

      corrected = "corrected-#{target.id}@example.com"

      view
      |> form("#channel-modal-form", %{
        "channel" => %{
          "platform" => unquote(platform),
          "channel_identifier" => corrected,
          "channel_config_id" => to_string(editable.channel_config_id)
        }
      })
      |> render_submit()

      refute has_element?(view, "#channel-modal-form")

      assert Enum.any?(
               People.list_person_channels(target.id),
               &(&1.channel_identifier == corrected)
             )
    end
  end

  test "mounts and renders the people tab by default", %{conn: conn} do
    {:ok, _view, html} = live(conn, ~p"/bo/people")
    assert html =~ "People"
  end

  # ── Person CRUD ───────────────────────────────────────────────────────────

  test "new person button opens modal and creates person", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view |> element("#new-person-button") |> render_click()

    assert has_element?(view, "#people-modal-overlay")
    assert has_element?(view, "h3", "New Person")

    view
    |> form("#person-modal-form", %{
      "person" => %{
        "full_name" => "Jane Smith",
        "email" => "jane.smith.#{System.unique_integer([:positive])}@example.com",
        "role" => "Senior Engineer",
        "status" => "active"
      }
    })
    |> render_submit()

    assert has_element?(view, "[phx-click='select_person']", "Jane Smith")
  end

  test "edit person modal pre-fills existing data", %{conn: conn} do
    person = person_fixture(%{"full_name" => "Edit Target"})
    {:ok, view, _html} = live(conn, ~p"/bo/people")

    # Select the person first to open the detail panel which contains the edit button
    view
    |> element("[phx-click='select_person'][phx-value-id='#{person.id}']")
    |> render_click()

    view
    |> element(
      "[phx-click='open_modal'][phx-value-action='edit'][phx-value-entity='person'][phx-value-id='#{person.id}']"
    )
    |> render_click()

    assert has_element?(view, "#people-modal-overlay")
    assert has_element?(view, "h3", "Edit Person")
    html = render(view)
    assert html =~ "Edit Target"
  end

  test "save with invalid data keeps modal open with errors", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view |> element("#new-person-button") |> render_click()

    view
    |> form("#person-modal-form", %{"person" => %{"full_name" => ""}})
    |> render_submit()

    assert has_element?(view, "#people-modal-overlay")
  end

  # ── Select / deselect ─────────────────────────────────────────────────────

  test "selecting a person opens the detail panel", %{conn: conn} do
    person = person_fixture(%{"full_name" => "Detail Person"})
    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view
    |> element("[phx-click='select_person'][phx-value-id='#{person.id}']")
    |> render_click()

    assert has_element?(view, "[phx-click='deselect_person']")
    assert render(view) =~ "Detail Person"
  end

  test "deselecting hides the detail panel", %{conn: conn} do
    person = person_fixture()
    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view
    |> element("[phx-click='select_person'][phx-value-id='#{person.id}']")
    |> render_click()

    view |> element("[phx-click='deselect_person']") |> render_click()

    refute has_element?(view, "[phx-click='deselect_person']")
  end

  # ── Delete ────────────────────────────────────────────────────────────────

  test "confirm_delete shows the confirm bar", %{conn: conn} do
    person = person_fixture()
    {:ok, view, _html} = live(conn, ~p"/bo/people")

    # The confirm_delete button is in the detail panel — select the person first
    view
    |> element("[phx-click='select_person'][phx-value-id='#{person.id}']")
    |> render_click()

    view
    |> element(
      "[phx-click='confirm_delete'][phx-value-entity='person'][phx-value-id='#{person.id}']"
    )
    |> render_click()

    assert has_element?(view, "[phx-click='delete']")
  end

  test "delete removes person from list", %{conn: conn} do
    person = person_fixture(%{"full_name" => "To Be Deleted"})
    {:ok, view, _html} = live(conn, ~p"/bo/people")

    # The confirm_delete button is in the detail panel — select the person first
    view
    |> element("[phx-click='select_person'][phx-value-id='#{person.id}']")
    |> render_click()

    view
    |> element(
      "[phx-click='confirm_delete'][phx-value-entity='person'][phx-value-id='#{person.id}']"
    )
    |> render_click()

    view |> element("[phx-click='delete']") |> render_click()

    refute has_element?(view, "[phx-click='select_person'][phx-value-id='#{person.id}']")
  end

  test "cancel_delete hides confirm bar", %{conn: conn} do
    person = person_fixture()
    {:ok, view, _html} = live(conn, ~p"/bo/people")

    # The confirm_delete button is in the detail panel — select the person first
    view
    |> element("[phx-click='select_person'][phx-value-id='#{person.id}']")
    |> render_click()

    view
    |> element(
      "[phx-click='confirm_delete'][phx-value-entity='person'][phx-value-id='#{person.id}']"
    )
    |> render_click()

    view |> element("[phx-click='cancel_delete']") |> render_click()

    refute has_element?(view, "[phx-click='delete']")
  end

  test "bulk delete button shows selected count and opens popup", %{conn: conn} do
    person = person_fixture()
    {:ok, view, _html} = live(conn, ~p"/bo/people")

    refute has_element?(view, "#bulk-delete-button")

    view
    |> element("[phx-click='toggle_person_selection'][phx-value-id='#{person.id}']")
    |> render_click()

    assert has_element?(view, "#bulk-delete-button", "Delete selected")

    view |> element("#bulk-delete-button") |> render_click()

    assert has_element?(view, "[phx-click='confirm_bulk_delete']")
  end

  test "confirm bulk delete removes selected people", %{conn: conn} do
    person = person_fixture(%{"full_name" => "Bulk Delete Person"})
    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view
    |> element("[phx-click='toggle_person_selection'][phx-value-id='#{person.id}']")
    |> render_click()

    view |> element("#bulk-delete-button") |> render_click()
    view |> element("[phx-click='confirm_bulk_delete']") |> render_click()

    refute has_element?(view, "[phx-click='select_person'][phx-value-id='#{person.id}']")
  end

  # ── Filtering ─────────────────────────────────────────────────────────────

  test "page-first selection persists, excludes matches and freezes confirmation", %{conn: conn} do
    people =
      for n <- 1..23,
          do:
            person_fixture(%{
              "full_name" => "CrossPage #{String.pad_leading(to_string(n), 2, "0")}"
            })

    other = person_fixture(%{"full_name" => "Unrelated"})
    {:ok, view, _} = live(conn, ~p"/bo/people")
    render_change(view, "filter_people", %{"filter_name" => "CrossPage"})
    refute has_element?(view, "#people-selection-all")
    view |> element("#people-selection-page") |> render_click()
    assert render(view) =~ "20 selected"
    render_click(view, "change_page", %{"page" => "2"})
    assert render(view) =~ "20 selected"
    refute has_element?(view, "#people-selection-page[checked]")
    render_click(view, "change_page", %{"page" => "1"})
    view |> element("#people-selection-all") |> render_click()
    assert render(view) =~ "23 selected"
    render_click(view, "change_page", %{"page" => "2"})
    excluded = List.last(people)
    view |> element("#person-select-#{excluded.id}") |> render_click()
    assert has_element?(view, "#people-selection-page[aria-checked='mixed']")
    refute has_element?(view, "[phx-click='deselect_person']")
    view |> element("#bulk-delete-button") |> render_click()
    assert render(view) =~ "Delete 22 selected people?"
    later = person_fixture(%{"full_name" => "CrossPage Later"})
    view |> element("[phx-click='confirm_bulk_delete']") |> render_click()
    assert render(view) =~ "Deleted 22 people."
    assert People.get_person(excluded.id)
    assert People.get_person(other.id)
    assert People.get_person(later.id)
    assert has_element?(view, "#person-row-#{excluded.id}")
    refute has_element?(view, "#bulk-delete-button")
    render_click(view, "confirm_bulk_delete")
    assert People.get_person(later.id)
  end

  test "explicit selection rejects off-page events and survives identical filters and paging", %{
    conn: conn
  } do
    people =
      for n <- 1..21 do
        person_fixture(%{
          "full_name" => "ExplicitPage #{String.pad_leading(to_string(n), 2, "0")}"
        })
      end

    first = hd(people)
    last = List.last(people)
    {:ok, view, _} = live(conn, ~p"/bo/people")
    filters = %{"filter_name" => "ExplicitPage"}
    render_change(view, "filter_people", filters)
    render_click(view, "toggle_person_selection", %{"id" => to_string(last.id)})
    refute has_element?(view, "#bulk-delete-button")

    view |> element("#person-select-#{first.id}") |> render_click()
    render_click(view, "change_page", %{"page" => "2"})
    view |> element("#people-selection-page") |> render_click()
    assert render(view) =~ "2 selected"
    view |> element("#people-selection-page") |> render_click()
    assert render(view) =~ "1 selected"
    render_change(view, "filter_people", filters)
    assert has_element?(view, "#person-select-#{first.id}[checked]")

    view |> element("#bulk-delete-button") |> render_click()
    render_click(view, "change_page", %{"page" => "2"})
    render_click(view, "toggle_person_selection", %{"id" => to_string(first.id)})
    assert has_element?(view, "#people-bulk-delete-dialog", "Delete 1 selected people?")
    view |> element("[phx-click='confirm_bulk_delete']") |> render_click()
    refute People.get_person(first.id)
    assert People.get_person(last.id)
    assert has_element?(view, "#person-row-#{last.id}")
    refute has_element?(view, "[phx-click='deselect_person']")
  end

  test "filters and selection changes invalidate pending confirmation", %{conn: conn} do
    person = person_fixture(%{"full_name" => "Pending"})
    {:ok, view, _} = live(conn, ~p"/bo/people")
    render_click(view, "confirm_bulk_delete")
    render_click(view, "toggle_person_selection", %{"id" => "bad"})
    render_click(view, "toggle_person_selection", %{"id" => "999999999"})
    refute has_element?(view, "#bulk-delete-button")
    view |> element("#person-select-#{person.id}") |> render_click()
    view |> element("#bulk-delete-button") |> render_click()
    view |> element("#people-selection-clear") |> render_click()
    refute has_element?(view, "[phx-click='confirm_bulk_delete']")
    render_click(view, "confirm_bulk_delete")
    assert People.get_person(person.id)
    view |> element("#person-select-#{person.id}") |> render_click()
    view |> element("#bulk-delete-button") |> render_click()
    render_change(view, "filter_people", %{"filter_name" => "Pending"})
    refute has_element?(view, "#bulk-delete-button")
    refute has_element?(view, "[phx-click='confirm_bulk_delete']")
    render_click(view, "confirm_bulk_delete")
    assert People.get_person(person.id)
  end

  test "stale frozen targets report rollback and retain selection for retry", %{conn: conn} do
    first = person_fixture(%{"full_name" => "Rollback A"})
    second = person_fixture(%{"full_name" => "Rollback B"})
    {:ok, view, _} = live(conn, ~p"/bo/people")

    for person <- [first, second],
        do: render_click(view, "toggle_person_selection", %{"id" => to_string(person.id)})

    view |> element("#bulk-delete-button") |> render_click()
    {:ok, _} = People.delete_person(second)
    view |> element("[phx-click='confirm_bulk_delete']") |> render_click()
    assert render(view) =~ "No people were deleted"
    assert People.get_person(first.id)
    refute has_element?(view, "[phx-click='confirm_bulk_delete']")
    assert has_element?(view, "#bulk-delete-button")
  end

  test "invalid scope cannot open deletion confirmation and all requires a selected page", %{
    conn: conn
  } do
    person = person_fixture()
    {:ok, view, _} = live(conn, ~p"/bo/people")
    render_click(view, "select_all_matching_people")
    refute has_element?(view, "#bulk-delete-button")
    render_click(view, "change_page", %{"page" => "bad"})
    render_click(view, "change_page", %{"page" => "0"})
    assert has_element?(view, "#person-row-#{person.id}")
    render_change(view, "filter_people", %{"filter_complete" => "invalid"})
    view |> element("#person-select-#{person.id}") |> render_click()
    view |> element("#bulk-delete-button") |> render_click()
    assert has_element?(view, "#flash-error", "Could not resolve selected people")
    refute has_element?(view, "#people-bulk-delete-dialog")
    render_click(view, "confirm_bulk_delete")
    assert People.get_person(person.id)
  end

  test "filter by name shows only matching people", %{conn: conn} do
    unique = "FilterTarget#{System.unique_integer([:positive])}"
    person_fixture(%{"full_name" => unique})
    other = person_fixture(%{"full_name" => "OtherPerson#{System.unique_integer([:positive])}"})

    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view
    |> form("[phx-change='filter_people']", %{
      "filter_name" => unique,
      "filter_email" => "",
      "filter_phone" => "",
      "filter_complete" => "all",
      "filter_team_id" => ""
    })
    |> render_change()

    assert render(view) =~ unique
    refute render(view) =~ other.full_name
  end

  test "filter by complete shows only complete people", %{conn: conn} do
    ts = System.unique_integer([:positive])

    {:ok, complete} =
      People.create_person(%{
        "full_name" => "CompleteFilter#{ts}",
        "email" => "cf#{ts}@example.com",
        "phone" => "+10000#{ts}"
      })

    incomplete = person_fixture(%{"full_name" => "IncompleteFilter#{ts}"})

    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view
    |> form("[phx-change='filter_people']", %{
      "filter_name" => "#{ts}",
      "filter_email" => "",
      "filter_phone" => "",
      "filter_complete" => "complete",
      "filter_team_id" => ""
    })
    |> render_change()

    html = render(view)
    assert html =~ complete.full_name
    refute html =~ incomplete.full_name
  end

  # ── Pagination ────────────────────────────────────────────────────────────

  test "change_page event updates displayed page", %{conn: conn} do
    # Create 25 people (per_page is 20) with a shared name prefix for isolation
    ts = System.unique_integer([:positive])

    for i <- 1..25 do
      People.create_person(%{
        "full_name" => "Pag#{ts} Person #{String.pad_leading(to_string(i), 2, "0")}",
        "email" => "pag#{ts}p#{i}@example.com"
      })
    end

    {:ok, view, _html} = live(conn, ~p"/bo/people")

    # Filter to only our 25 people
    view
    |> form("[phx-change='filter_people']", %{
      "filter_name" => "Pag#{ts}",
      "filter_email" => "",
      "filter_phone" => "",
      "filter_complete" => "all",
      "filter_team_id" => ""
    })
    |> render_change()

    # Page 1 has 20, so next button should appear
    assert has_element?(view, "button", "Next →")

    view |> element("button", "Next →") |> render_click()

    # Prev should now appear
    assert has_element?(view, "button", "← Prev")
  end

  # ── Channels ─────────────────────────────────────────────────────────────

  test "add new channel button opens modal and creates channel", %{conn: conn} do
    person = person_fixture(%{"full_name" => "Modal Channel Owner"})
    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view
    |> element("[phx-click='select_person'][phx-value-id='#{person.id}']")
    |> render_click()

    view |> element("#add-channel-button") |> render_click()

    assert has_element?(view, "#people-modal-overlay")
    assert has_element?(view, "h3", "Add Channel")

    channel_identifier = "@modal-#{System.unique_integer([:positive])}"
    render_change(view, "validate", %{"channel" => %{"platform" => "slack"}})

    view
    |> form("#channel-modal-form", %{
      "channel" => %{
        "platform" => "slack",
        "channel_identifier" => channel_identifier,
        "channel_config_id" => to_string(connector_fixture("slack").id)
      }
    })
    |> render_submit()

    assert render(view) =~ channel_identifier
  end

  test "editing a person ignores a stale routing selector and preserves the saved rule", %{
    conn: conn
  } do
    person = person_fixture(%{"full_name" => "Routed Person"})
    agent = create_conversation_agent(true, "people-global")

    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view
    |> element("[phx-click='select_person'][phx-value-id='#{person.id}']")
    |> render_click()

    id = "person-routing-#{person.id}"
    assert has_element?(view, "##{id}", "0 rules")
    editor = routing_editor(view, id)
    add_always(editor, agent.id)
    render_click(editor, "save_rules")

    assert IncomingMessageRouting.get_rule(%{person_id: person.id}).configured_agent_id ==
             agent.id

    assert has_element?(view, "##{id}", "1 rule")
    render_click(editor, "close_rules")

    view
    |> element(
      "[phx-click='open_modal'][phx-value-action='edit'][phx-value-entity='person'][phx-value-id='#{person.id}']"
    )
    |> render_click()

    view
    |> form("#person-modal-form")
    |> render_submit(%{"person" => %{"full_name" => "Renamed", "routing_agent_id" => ""}})

    assert People.get_person_with_channels!(person.id).full_name == "Renamed"

    assert IncomingMessageRouting.get_rule(%{person_id: person.id}).configured_agent_id ==
             agent.id
  end

  test "channel edit modal saves person provider and retrieval routing", %{conn: conn} do
    person = person_fixture(%{"full_name" => "Channel Routed"})

    # Routing facts require a configured bridge; Slack is disabled in config/config.exs.
    config = insert_channel_config(%{provider: "mattermost", name: "Mattermost Workspace"})

    channel =
      channel_fixture(person, %{
        "platform" => "mattermost",
        "channel_identifier" => "@routing",
        "channel_config_id" => config.id
      })

    retrieval =
      insert_retrieval_channel(config, %{channel_name: "support", channel_id: "support-1"})

    provider_agent = create_conversation_agent(true, "people-provider")
    retrieval_agent = create_conversation_agent(true, "people-retrieval")

    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view
    |> element("[phx-click='select_person'][phx-value-id='#{person.id}']")
    |> render_click()

    prefix = "person-routing-#{person.id}"
    refute has_element?(view, "##{prefix}-connector-#{config.id}")
    assert open_channel_editor(view, channel.id) =~ "Mattermost Workspace"

    view
    |> form("#channel-modal-form")
    |> render_change(%{"channel" => %{"dm_channel_id" => "unsaved-dm-channel"}})

    for {id, agent} <- [
          {"#{prefix}-connector-#{config.id}", provider_agent},
          {"#{prefix}-retrieval-#{retrieval.id}", retrieval_agent}
        ] do
      assert has_element?(view, "#channel-modal-form ##{id}", "0 rules")
      editor = routing_editor(view, id)
      add_always(editor, agent.id)
      render_click(editor, "save_rules")
      assert has_element?(view, "##{id}", "1 rule")
      render_click(editor, "close_rules")
    end

    assert has_element?(view, "#channel-modal-form input[value='unsaved-dm-channel']")

    assert IncomingMessageRouting.get_rule(%{
             person_id: person.id,
             channel_config_id: config.id
           }).configured_agent_id == provider_agent.id

    assert IncomingMessageRouting.get_rule(%{
             person_id: person.id,
             channel_config_id: config.id,
             retrieval_channel_id: retrieval.id
           }).configured_agent_id == retrieval_agent.id
  end

  test "email person channel uses imap receiving config and saves mailbox routing", %{conn: conn} do
    person = person_fixture(%{"full_name" => "Email Routed"})

    channel =
      channel_fixture(person, %{
        "platform" => "email",
        "channel_identifier" => "routed@example.com"
      })

    assert {:ok, _smtp} =
             ChannelConfig.upsert_by_provider("email:smtp", %{
               name: "Email SMTP",
               kind: "retrieval",
               enabled: true,
               settings: %{"relay" => "smtp.example.com", "port" => "587"}
             })

    assert {:ok, imap} =
             ChannelConfig.upsert_by_provider("email:imap", %{
               name: "Email IMAP",
               kind: "retrieval",
               enabled: true,
               url: "imap.example.com",
               token: "imap-token",
               settings: %{"imap" => %{"selected_mailboxes" => ["INBOX", "Support"]}}
             })

    agent = create_conversation_agent(true, "people-mailbox")

    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view
    |> element("[phx-click='select_person'][phx-value-id='#{person.id}']")
    |> render_click()

    refute render(view) =~ "Topic INBOX"
    html = open_channel_editor(view, channel.id)
    assert html =~ "Email IMAP"
    refute has_element?(view, "#person-channel-routing", "Email SMTP")
    assert html =~ "Topic INBOX"

    for {topic, destination} <- [{"INBOX", :none}, {"Support", agent.id}] do
      suffix = Base.url_encode64(topic, padding: false)
      id = "person-routing-#{person.id}-connector-#{imap.id}-#{suffix}"
      assert has_element?(view, "#channel-modal-form ##{id}", "0 rules")
      editor = routing_editor(view, id)
      add_always(editor, destination)
      render_click(editor, "save_rules")
      assert has_element?(view, "##{id}", "1 rule")
      render_click(editor, "close_rules")
    end

    assert IncomingMessageRouting.get_rule(%{
             person_id: person.id,
             channel_config_id: imap.id,
             topic_id: "INBOX"
           }).routing_mode == :none

    assert IncomingMessageRouting.get_rule(%{
             person_id: person.id,
             channel_config_id: imap.id,
             topic_id: "Support"
           }).configured_agent_id == agent.id
  end

  defp open_channel_editor(view, channel_id) do
    view
    |> element(
      "[phx-click='open_modal'][phx-value-action='edit'][phx-value-entity='channel'][phx-value-id='#{channel_id}']"
    )
    |> render_click()
  end

  # ── Teams tab ─────────────────────────────────────────────────────────────

  test "switching to Teams tab shows team list", %{conn: conn} do
    team = team_fixture()
    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view |> element("[phx-value-tab='teams']") |> render_click()

    assert has_element?(view, "#new-team-button")
    assert render(view) =~ team.name
  end

  test "new team button opens modal and creates team", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view |> element("[phx-value-tab='teams']") |> render_click()
    view |> element("#new-team-button") |> render_click()

    assert has_element?(view, "#people-modal-overlay")
    assert has_element?(view, "h3", "New Team")

    team_name = "LiveView Team #{System.unique_integer([:positive])}"

    view
    |> form("#team-modal-form", %{"team" => %{"name" => team_name}})
    |> render_submit()

    assert render(view) =~ team_name
  end

  test "delete team removes it and cleans up assigned persons", %{conn: conn} do
    team = team_fixture()
    person = person_fixture()
    People.assign_team(person, team.id)

    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view |> element("[phx-value-tab='teams']") |> render_click()

    view
    |> element("[phx-click='confirm_delete'][phx-value-entity='team'][phx-value-id='#{team.id}']")
    |> render_click()

    view |> element("[phx-click='delete']") |> render_click()

    refute render(view) =~ team.name

    updated = People.get_person!(person.id)
    refute team.id in updated.team_ids
  end

  # ── Team assignment ───────────────────────────────────────────────────────

  test "assign_team_select assigns team to selected person", %{conn: conn} do
    team = team_fixture(%{name: "Assignable#{System.unique_integer([:positive])}"})
    person = person_fixture()

    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view
    |> element("[phx-click='select_person'][phx-value-id='#{person.id}']")
    |> render_click()

    # The SearchableSelect component uses a JS hook to update the hidden input and submit.
    # In tests we fire the event directly to avoid hidden-input value validation.
    render_hook(view, "assign_team_select", %{"team_id" => to_string(team.id)})

    updated = People.get_person!(person.id)
    assert team.id in updated.team_ids
  end

  # ── Merge ─────────────────────────────────────────────────────────────────

  test "detail renders nil, empty and stored history from the supplied Person", %{user: user} do
    person = person_fixture()

    socket =
      %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, flash: %{}}}
      |> Phoenix.Component.assign(current_user: user)

    {:ok, socket} = PeopleLive.mount(%{}, %{}, socket)

    for history <- [nil, []] do
      assigns = Map.put(socket.assigns, :selected_person, %{person | merge_history: history})
      html = render_component(&PeopleLive.render/1, assigns)
      refute html =~ "person-merged-entries"
    end

    history = [
      %{"id" => 123, "label" => "Original display label", "merged_at" => "2026-01-01T00:00:00Z"}
    ]

    assigns = Map.put(socket.assigns, :selected_person, %{person | merge_history: history})
    html = render_component(&PeopleLive.render/1, assigns)
    assert html =~ "person-merged-entries"
    assert html =~ "123"
    assert html =~ "Original display label"
    assert html =~ "2026-01-01T00:00:00Z"
  end

  test "history follows Person selection, refresh and page reload", %{conn: conn} do
    survivor = person_fixture()
    loser = person_fixture(%{"full_name" => "Historical label"})
    other = person_fixture()
    next_loser = person_fixture(%{"full_name" => "Newly merged label"})
    team = team_fixture()
    {:ok, _} = People.merge_persons(survivor, loser)

    {:ok, view, _} = live(conn, ~p"/bo/people?person_id=#{survivor.id}")
    assert has_element?(view, "#person-merged-entries", loser.full_name)

    view
    |> element("[phx-click='select_person'][phx-value-id='#{other.id}']")
    |> render_click()

    refute has_element?(view, "#person-merged-entries")

    view
    |> element("[phx-click='select_person'][phx-value-id='#{survivor.id}']")
    |> render_click()

    assert has_element?(view, "#person-merged-entries", loser.full_name)
    {:ok, _} = People.merge_persons(survivor, next_loser)

    # Team updates reload the selected Person, including newly persisted history.
    render_hook(view, "toggle_team", %{"team_id" => to_string(team.id)})
    assert has_element?(view, "#person-merged-entries", next_loser.full_name)
    assert has_element?(view, "#person-merged-entries", loser.full_name)

    {:ok, reloaded_view, _} = live(conn, ~p"/bo/people?person_id=#{survivor.id}")
    assert has_element?(reloaded_view, "#person-merged-entries", next_loser.full_name)
    assert has_element?(reloaded_view, "#person-merged-entries", loser.full_name)
  end

  test "merge flow: open modal, search, select loser, confirm", %{conn: conn} do
    survivor = person_fixture(%{"full_name" => "Survivor#{System.unique_integer([:positive])}"})
    loser = person_fixture(%{"full_name" => "Loser#{System.unique_integer([:positive])}"})

    {:ok, view, _html} = live(conn, ~p"/bo/people")

    # Select survivor and open merge modal
    view
    |> element("[phx-click='select_person'][phx-value-id='#{survivor.id}']")
    |> render_click()

    view
    |> element("[phx-click='open_merge_modal'][phx-value-id='#{survivor.id}']")
    |> render_click()

    assert has_element?(view, "#people-modal-overlay")
    assert render(view) =~ "Merge Persons"

    # Search for loser
    view
    |> form("[phx-change='merge_search']", %{"merge_search" => loser.full_name})
    |> render_change()

    assert has_element?(view, "[phx-click='select_merge_loser'][phx-value-id='#{loser.id}']")

    # Select loser
    view
    |> element("[phx-click='select_merge_loser'][phx-value-id='#{loser.id}']")
    |> render_click()

    assert has_element?(view, "[phx-click='confirm_merge']")

    # Confirm merge
    view |> element("[phx-click='confirm_merge']") |> render_click()

    refute has_element?(view, "#people-modal-overlay")
    assert render(view) =~ "Persons merged successfully"

    assert People.get_person!(loser.id).id == survivor.id
    assert has_element?(view, "#person-merged-entries", loser.full_name)
    refute has_element?(view, "#person-merged-entries", loser.email)
    refute has_element?(view, "#people-table [phx-value-id='#{loser.id}']")
    {:ok, old_id_view, _} = live(conn, ~p"/bo/people?person_id=#{loser.id}")
    assert has_element?(old_id_view, "#people-detail-pane", survivor.full_name)
    assert has_element?(old_id_view, "#person-merged-entries", to_string(loser.id))
  end

  test "merge carries team_ids from loser to survivor", %{conn: _conn} do
    {:ok, team_a} = People.create_team(%{name: "MergeTeamA#{System.unique_integer([:positive])}"})
    {:ok, team_b} = People.create_team(%{name: "MergeTeamB#{System.unique_integer([:positive])}"})

    survivor = person_fixture()
    loser = person_fixture()

    {:ok, survivor} = People.assign_team(survivor, team_a.id)
    {:ok, loser} = People.assign_team(loser, team_b.id)

    survivor = People.get_person_with_channels!(survivor.id)
    loser = People.get_person_with_channels!(loser.id)

    {:ok, updated} = People.merge_persons(survivor, loser)
    assert team_a.id in updated.team_ids
    assert team_b.id in updated.team_ids
  end

  test "open_merge_modal with role=loser sets person as merge loser", %{conn: conn} do
    loser = person_fixture(%{"full_name" => "Loser Role#{System.unique_integer([:positive])}"})
    {:ok, view, _html} = live(conn, ~p"/bo/people")

    render_hook(view, "open_merge_modal", %{"id" => to_string(loser.id), "role" => "loser"})

    assert has_element?(view, "#people-modal-overlay")
    assert render(view) =~ "Merge Persons"
  end

  test "select_merge_survivor changes the survivor in merge modal", %{conn: conn} do
    survivor_a =
      person_fixture(%{"full_name" => "SurvivorA#{System.unique_integer([:positive])}"})

    survivor_b =
      person_fixture(%{"full_name" => "SurvivorB#{System.unique_integer([:positive])}"})

    {:ok, view, _html} = live(conn, ~p"/bo/people")

    # Open merge modal with survivor_a as survivor
    view
    |> element("[phx-click='select_person'][phx-value-id='#{survivor_a.id}']")
    |> render_click()

    view
    |> element("[phx-click='open_merge_modal'][phx-value-id='#{survivor_a.id}']")
    |> render_click()

    # Change survivor to survivor_b
    render_hook(view, "select_merge_survivor", %{"id" => to_string(survivor_b.id)})

    assert render(view) =~ survivor_b.full_name
  end

  test "merge_search with query shorter than 2 chars returns no candidates", %{conn: conn} do
    survivor = person_fixture()
    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view
    |> element("[phx-click='select_person'][phx-value-id='#{survivor.id}']")
    |> render_click()

    view
    |> element("[phx-click='open_merge_modal'][phx-value-id='#{survivor.id}']")
    |> render_click()

    view
    |> form("[phx-change='merge_search']", %{"merge_search" => "x"})
    |> render_change()

    # With query < 2 chars, no candidates section should appear
    refute has_element?(view, "[phx-click='select_merge_loser']")
  end

  test "close_modal dismisses the merge modal", %{conn: conn} do
    person = person_fixture()
    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view
    |> element("[phx-click='select_person'][phx-value-id='#{person.id}']")
    |> render_click()

    view
    |> element("[phx-click='open_merge_modal'][phx-value-id='#{person.id}']")
    |> render_click()

    assert has_element?(view, "#people-modal-overlay")

    render_hook(view, "close_modal", %{})

    refute has_element?(view, "#people-modal-overlay")
  end

  test "validate event updates changeset errors for new person form", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view |> element("#new-person-button") |> render_click()

    view
    |> form("#person-modal-form", %{"person" => %{"full_name" => ""}})
    |> render_change()

    assert has_element?(view, "#people-modal-overlay")
  end

  test "validate event in edit mode uses update_changeset", %{conn: conn} do
    person = person_fixture(%{"full_name" => "Edit Validate Target"})
    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view
    |> element("[phx-click='select_person'][phx-value-id='#{person.id}']")
    |> render_click()

    view
    |> element(
      "[phx-click='open_modal'][phx-value-action='edit'][phx-value-entity='person'][phx-value-id='#{person.id}']"
    )
    |> render_click()

    view
    |> form("#person-modal-form", %{"person" => %{"full_name" => "Updated Name"}})
    |> render_change()

    assert has_element?(view, "#people-modal-overlay")
  end

  test "edit channel modal pre-fills existing channel data", %{conn: conn} do
    person = person_fixture(%{"full_name" => "Channel Edit Owner"})

    {:ok, _channel} =
      People.add_channel(%{
        "person_id" => person.id,
        "platform" => "slack",
        "channel_config_id" => connector_fixture("slack").id,
        "channel_identifier" => "@edit-me"
      })

    person = People.get_person_with_channels!(person.id)
    channel = hd(person.channels)

    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view
    |> element("[phx-click='select_person'][phx-value-id='#{person.id}']")
    |> render_click()

    view
    |> element(
      "[phx-click='open_modal'][phx-value-action='edit'][phx-value-entity='channel'][phx-value-id='#{channel.id}']"
    )
    |> render_click()

    assert has_element?(view, "#people-modal-overlay")
    html = render(view)
    assert html =~ "@edit-me"
  end

  test "edit team modal pre-fills existing team data", %{conn: conn} do
    team = team_fixture(%{name: "Editable Team#{System.unique_integer([:positive])}"})
    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view |> element("[phx-value-tab='teams']") |> render_click()

    view
    |> element(
      "[phx-click='open_modal'][phx-value-action='edit'][phx-value-entity='team'][phx-value-id='#{team.id}']"
    )
    |> render_click()

    assert has_element?(view, "#people-modal-overlay")
    html = render(view)
    assert html =~ team.name
  end

  test "validate channel form updates changeset in modal", %{conn: conn} do
    person = person_fixture()
    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view
    |> element("[phx-click='select_person'][phx-value-id='#{person.id}']")
    |> render_click()

    view |> element("#add-channel-button") |> render_click()

    view
    |> form("#channel-modal-form", %{"channel" => %{"platform" => "", "channel_identifier" => ""}})
    |> render_change()

    assert has_element?(view, "#people-modal-overlay")
  end

  test "validate team form updates changeset in modal", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view |> element("[phx-value-tab='teams']") |> render_click()
    view |> element("#new-team-button") |> render_click()

    view
    |> form("#team-modal-form", %{"team" => %{"name" => ""}})
    |> render_change()

    assert has_element?(view, "#people-modal-overlay")
  end

  test "save channel with invalid attrs keeps modal open", %{conn: conn} do
    person = person_fixture()
    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view
    |> element("[phx-click='select_person'][phx-value-id='#{person.id}']")
    |> render_click()

    view |> element("#add-channel-button") |> render_click()

    view
    |> form("#channel-modal-form", %{"channel" => %{"platform" => "", "channel_identifier" => ""}})
    |> render_submit()

    assert has_element?(view, "#people-modal-overlay")
  end

  test "save team edit updates existing team", %{conn: conn} do
    team = team_fixture(%{name: "Before Team Name#{System.unique_integer([:positive])}"})
    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view |> element("[phx-value-tab='teams']") |> render_click()

    view
    |> element(
      "[phx-click='open_modal'][phx-value-action='edit'][phx-value-entity='team'][phx-value-id='#{team.id}']"
    )
    |> render_click()

    new_name = "After Team Name#{System.unique_integer([:positive])}"

    view
    |> form("#team-modal-form", %{"team" => %{"name" => new_name}})
    |> render_submit()

    assert render(view) =~ new_name
  end

  test "delete channel removes it from person detail", %{conn: conn} do
    person = person_fixture()
    channel = channel_fixture(person, %{"channel_identifier" => "@delete-me"})

    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view
    |> element("[phx-click='select_person'][phx-value-id='#{person.id}']")
    |> render_click()

    assert render(view) =~ "@delete-me"

    view
    |> element(
      "[phx-click='confirm_delete'][phx-value-entity='channel'][phx-value-id='#{channel.id}']"
    )
    |> render_click()

    view |> element("[phx-click='delete']") |> render_click()

    refute render(view) =~ "@delete-me"
  end

  test "move_channel_up and move_channel_down reorder channels", %{conn: conn} do
    person = person_fixture(%{"email" => nil})
    c1 = channel_fixture(person, %{"channel_identifier" => "@ch-first"})
    c2 = channel_fixture(person, %{"channel_identifier" => "@ch-second"})

    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view
    |> element("[phx-click='select_person'][phx-value-id='#{person.id}']")
    |> render_click()

    render_hook(view, "move_channel_up", %{"channel_id" => to_string(c2.id)})
    person_after_up = People.get_person_with_channels!(person.id)
    assert hd(person_after_up.channels).id == c2.id

    render_hook(view, "move_channel_down", %{"channel_id" => to_string(c2.id)})
    person_after_down = People.get_person_with_channels!(person.id)
    assert hd(person_after_down.channels).id == c1.id
  end

  test "move_channel_up/down no-op branches keep order", %{conn: conn} do
    person = person_fixture(%{"email" => nil})
    c1 = channel_fixture(person, %{"channel_identifier" => "@noop-first"})
    c2 = channel_fixture(person, %{"channel_identifier" => "@noop-second"})

    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view
    |> element("[phx-click='select_person'][phx-value-id='#{person.id}']")
    |> render_click()

    render_hook(view, "move_channel_up", %{"channel_id" => to_string(c1.id)})
    render_hook(view, "move_channel_down", %{"channel_id" => to_string(c2.id)})

    person_after = People.get_person_with_channels!(person.id)
    assert Enum.map(person_after.channels, & &1.id) == [c1.id, c2.id]
  end

  test "assign_team_select with empty team id is a no-op", %{conn: conn} do
    person = person_fixture()
    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view
    |> element("[phx-click='select_person'][phx-value-id='#{person.id}']")
    |> render_click()

    before = People.get_person!(person.id)
    render_hook(view, "assign_team_select", %{"team_id" => ""})
    after_person = People.get_person!(person.id)

    assert after_person.team_ids == before.team_ids
  end

  test "toggle_team adds and removes team assignment", %{conn: conn} do
    person = person_fixture()
    team = team_fixture(%{name: "ToggleTeam#{System.unique_integer([:positive])}"})

    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view
    |> element("[phx-click='select_person'][phx-value-id='#{person.id}']")
    |> render_click()

    render_hook(view, "toggle_team", %{"team_id" => to_string(team.id)})
    assert team.id in People.get_person!(person.id).team_ids

    render_hook(view, "toggle_team", %{"team_id" => to_string(team.id)})
    refute team.id in People.get_person!(person.id).team_ids
  end

  test "selecting a person loads person_documents from permissions", %{conn: conn} do
    person = person_fixture()

    {:ok, doc} =
      Document.create(%{source: "person-doc-#{person.id}.md", content: "doc"})

    {:ok, _} = Ingestion.set_document_permission(doc.id, :person, person.id, ["read"])

    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view
    |> element("[phx-click='select_person'][phx-value-id='#{person.id}']")
    |> render_click()

    state = :sys.get_state(view.pid)
    person_documents = state.socket.assigns.person_documents
    assert Enum.any?(person_documents, &(&1.person_id == person.id))
  end

  test "deselecting a person clears person_documents", %{conn: conn} do
    person = person_fixture()
    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view
    |> element("[phx-click='select_person'][phx-value-id='#{person.id}']")
    |> render_click()

    view |> element("[phx-click='deselect_person']") |> render_click()

    state = :sys.get_state(view.pid)
    assert state.socket.assigns.person_documents == []
  end

  test "create_and_assign_team creates a team and assigns it", %{conn: conn} do
    person = person_fixture()
    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view
    |> element("[phx-click='select_person'][phx-value-id='#{person.id}']")
    |> render_click()

    team_name = "HookCreateTeam#{System.unique_integer([:positive])}"
    render_hook(view, "create_and_assign_team", %{"name" => team_name})

    assert render(view) =~ "created and assigned"

    [created_team] = Enum.filter(People.list_teams(), &(&1.name == team_name))
    assert created_team.id in People.get_person!(person.id).team_ids
  end

  # ── handle_params with person_id ─────────────────────────────────────────

  test "navigating to /bo/people?person_id=<id> pre-selects person", %{conn: conn} do
    person = person_fixture(%{"full_name" => "Pre-Selected Person"})

    {:ok, view, _html} = live(conn, ~p"/bo/people?person_id=#{person.id}")

    state = :sys.get_state(view.pid)
    assert state.socket.assigns.selected_person.id == person.id
  end

  test "navigating to /bo/people?person_id=<nonexistent> does not crash", %{conn: conn} do
    {:ok, _view, _html} = live(conn, ~p"/bo/people?person_id=99999999")
  end

  # ── save person edit ─────────────────────────────────────────────────────

  test "save person edit updates person and refreshes list", %{conn: conn} do
    person = person_fixture(%{"full_name" => "Before Edit Name"})

    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view
    |> element("[phx-click='select_person'][phx-value-id='#{person.id}']")
    |> render_click()

    view
    |> element(
      "[phx-click='open_modal'][phx-value-action='edit'][phx-value-entity='person'][phx-value-id='#{person.id}']"
    )
    |> render_click()

    new_name = "After Edit Name#{System.unique_integer([:positive])}"

    view
    |> form("#person-modal-form", %{
      "person" => %{"full_name" => new_name, "email" => person.email}
    })
    |> render_submit()

    assert render(view) =~ new_name
  end

  # ── toggle_person_selection deselect branch ──────────────────────────────

  test "toggling an already-selected person deselects it", %{conn: conn} do
    person = person_fixture()
    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view
    |> element("[phx-click='toggle_person_selection'][phx-value-id='#{person.id}']")
    |> render_click()

    assert has_element?(view, "#bulk-delete-button")

    view
    |> element("[phx-click='toggle_person_selection'][phx-value-id='#{person.id}']")
    |> render_click()

    refute has_element?(view, "#bulk-delete-button")
  end

  # ── cancel_bulk_delete ────────────────────────────────────────────────────

  test "cancel_bulk_delete closes the confirmation popup", %{conn: conn} do
    person = person_fixture()
    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view
    |> element("[phx-click='toggle_person_selection'][phx-value-id='#{person.id}']")
    |> render_click()

    view |> element("#bulk-delete-button") |> render_click()
    assert has_element?(view, "[phx-click='confirm_bulk_delete']")

    view |> element("#cancel-people-bulk-delete") |> render_click()
    refute has_element?(view, "[phx-click='confirm_bulk_delete']")
  end

  # ── bulk delete with partial failures ────────────────────────────────────

  test "opening confirmation reports when all selected IDs are already gone",
       %{conn: conn} do
    person = person_fixture()
    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view
    |> element("[phx-click='toggle_person_selection'][phx-value-id='#{person.id}']")
    |> render_click()

    # Resolution happens when opening confirmation, so there is no target left.
    {:ok, _} = People.delete_person(People.get_person(person.id))

    view |> element("#bulk-delete-button") |> render_click()
    refute has_element?(view, "[phx-click='confirm_bulk_delete']")
    assert render(view) =~ "No selected people still match these filters."
  end

  # ── validate channel in edit mode ─────────────────────────────────────────

  test "validate channel in edit mode uses update_changeset", %{conn: conn} do
    person = person_fixture()
    channel = channel_fixture(person, %{"channel_identifier" => "@validate-edit"})
    person = People.get_person_with_channels!(person.id)
    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view
    |> element("[phx-click='select_person'][phx-value-id='#{person.id}']")
    |> render_click()

    view
    |> element(
      "[phx-click='open_modal'][phx-value-action='edit'][phx-value-entity='channel'][phx-value-id='#{channel.id}']"
    )
    |> render_click()

    view
    |> form("#channel-modal-form", %{"channel" => %{"channel_identifier" => ""}})
    |> render_change()

    assert has_element?(view, "#people-modal-overlay")
  end

  # ── validate team in edit mode ────────────────────────────────────────────

  test "validate team in edit mode uses update_changeset", %{conn: conn} do
    team = team_fixture(%{name: "ValidateEditTeam#{System.unique_integer([:positive])}"})
    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view |> element("[phx-value-tab='teams']") |> render_click()

    view
    |> element(
      "[phx-click='open_modal'][phx-value-action='edit'][phx-value-entity='team'][phx-value-id='#{team.id}']"
    )
    |> render_click()

    view
    |> form("#team-modal-form", %{"team" => %{"name" => ""}})
    |> render_change()

    assert has_element?(view, "#people-modal-overlay")
  end

  # ── save team with invalid data ───────────────────────────────────────────

  test "save team with blank name keeps modal open with validation error", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view |> element("[phx-value-tab='teams']") |> render_click()
    view |> element("#new-team-button") |> render_click()

    view
    |> form("#team-modal-form", %{"team" => %{"name" => ""}})
    |> render_submit()

    assert has_element?(view, "#people-modal-overlay")
  end

  # ── create_and_assign_team error branch ──────────────────────────────────

  test "create_and_assign_team shows error flash when team name is already taken", %{conn: conn} do
    ts = System.unique_integer([:positive])
    _existing = team_fixture(%{name: "DupTeam#{ts}"})
    person = person_fixture()
    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view
    |> element("[phx-click='select_person'][phx-value-id='#{person.id}']")
    |> render_click()

    render_hook(view, "create_and_assign_team", %{"name" => "DupTeam#{ts}"})

    assert render(view) =~ "Failed to create team"
  end

  # ── template: team description ────────────────────────────────────────────

  test "teams tab renders team description when present", %{conn: conn} do
    ts = System.unique_integer([:positive])
    _team = team_fixture(%{name: "DescTeam#{ts}", description: "Description text #{ts}"})
    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view |> element("[phx-value-tab='teams']") |> render_click()

    assert render(view) =~ "Description text #{ts}"
  end

  # ── template: channel dm_channel_id ──────────────────────────────────────

  test "person detail shows dm_channel_id for mattermost channel", %{conn: conn} do
    ts = System.unique_integer([:positive])
    person = person_fixture()

    channel_fixture(person, %{
      "platform" => "mattermost",
      "channel_identifier" => "@mm-#{ts}",
      "dm_channel_id" => "dm-#{ts}"
    })

    person = People.get_person_with_channels!(person.id)
    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view
    |> element("[phx-click='select_person'][phx-value-id='#{person.id}']")
    |> render_click()

    assert render(view) =~ "dm-#{ts}"
  end

  # ── template: person email validation error ───────────────────────────────

  test "person form shows email uniqueness error on duplicate email", %{conn: conn} do
    ts = System.unique_integer([:positive])
    email = "dup#{ts}@example.com"
    _existing = person_fixture(%{"email" => email})
    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view |> element("#new-person-button") |> render_click()

    view
    |> form("#person-modal-form", %{
      "person" => %{"full_name" => "Dup Email Person", "email" => email}
    })
    |> render_submit()

    assert has_element?(view, "#people-modal-overlay")
    assert render(view) =~ "has already been taken"
  end

  # ── template: mattermost DM channel field ────────────────────────────────

  test "add channel form shows DM channel ID field when platform is mattermost", %{conn: conn} do
    person = person_fixture()
    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view
    |> element("[phx-click='select_person'][phx-value-id='#{person.id}']")
    |> render_click()

    view |> element("#add-channel-button") |> render_click()

    view
    |> form("#channel-modal-form", %{
      "channel" => %{"platform" => "mattermost", "channel_identifier" => "@mm"}
    })
    |> render_change()

    assert render(view) =~ "DM Channel ID"
  end

  # ── template: merge candidates list ──────────────────────────────────────

  test "merge_search renders candidate list with name and email", %{conn: conn} do
    ts = System.unique_integer([:positive])
    survivor = person_fixture(%{"full_name" => "MergeSurvivor#{ts}"})

    candidate =
      person_fixture(%{
        "full_name" => "MergeCandidate#{ts}",
        "email" => "mc#{ts}@example.com"
      })

    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view
    |> element("[phx-click='select_person'][phx-value-id='#{survivor.id}']")
    |> render_click()

    view
    |> element("[phx-click='open_merge_modal'][phx-value-id='#{survivor.id}']")
    |> render_click()

    view
    |> form("[phx-change='merge_search']", %{"merge_search" => "MergeCandidate#{ts}"})
    |> render_change()

    html = render(view)
    assert html =~ candidate.full_name
    assert html =~ "mc#{ts}@example.com"
  end

  test "merge modal can search survivor candidates when opened from incomplete row", %{conn: conn} do
    ts = System.unique_integer([:positive])
    loser = person_fixture(%{"full_name" => "MergeLoser#{ts}"})

    survivor =
      person_fixture(%{
        "full_name" => "MergeKeep#{ts}",
        "email" => "keep#{ts}@example.com"
      })

    {:ok, view, _html} = live(conn, ~p"/bo/people")

    render_click(view, "open_merge_modal", %{
      "id" => to_string(loser.id),
      "role" => "loser"
    })

    view
    |> form("[phx-change='merge_search']", %{"merge_search" => "MergeKeep#{ts}"})
    |> render_change()

    html = render(view)
    assert html =~ survivor.full_name
    assert html =~ "keep#{ts}@example.com"
  end

  # ── timezone rendering ────────────────────────────────────────────────────

  test "channel last_interaction_at timestamps are shifted by configured timezone", %{conn: conn} do
    person = person_fixture()
    known = ~U[2026-06-15 12:00:00Z]

    channel_fixture(person, %{
      "platform" => "slack",
      "channel_identifier" => "@tz-check",
      "last_interaction_at" => known
    })

    Zaq.TimezoneTestHelpers.stub_system_timezone("GMT+03:00")

    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view
    |> element("[phx-click='select_person'][phx-value-id='#{person.id}']")
    |> render_click()

    html = render(view)
    assert html =~ "last seen"
    assert html =~ "15:00"
  end

  # ── switch_tab resets selected person ────────────────────────────────────

  test "switching to People tab after Teams clears selected state", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/bo/people")

    view |> element("[phx-value-tab='teams']") |> render_click()
    view |> element("[phx-value-tab='people']") |> render_click()

    state = :sys.get_state(view.pid)
    assert state.socket.assigns.active_tab == :people
    assert state.socket.assigns.selected_person == nil
  end

  defp insert_channel_config(attrs) do
    params =
      %{
        name: "Mattermost Main",
        provider: "mattermost",
        kind: "retrieval",
        url: "https://mattermost.local",
        token: "test-token",
        enabled: true
      }
      |> Map.merge(attrs)

    %ChannelConfig{}
    |> ChannelConfig.changeset(params)
    |> Repo.insert!()
  end

  defp insert_retrieval_channel(config, attrs) do
    params =
      %{
        channel_config_id: config.id,
        channel_id: "channel-#{System.unique_integer([:positive])}",
        channel_name: "engineering",
        team_id: "team-1",
        team_name: "Platform",
        active: true
      }
      |> Map.merge(attrs)

    %RetrievalChannel{}
    |> RetrievalChannel.changeset(params)
    |> Repo.insert!()
  end

  defp create_conversation_agent(conversation_enabled, name_suffix) do
    credential =
      ai_credential_fixture(%{
        provider: "openai",
        endpoint: "https://api.openai.com/v1",
        api_key: "x"
      })

    {:ok, agent} =
      Zaq.Agent.create_agent(%{
        name: "People #{name_suffix} #{System.unique_integer([:positive])}",
        description: "test",
        job: "You are a test agent",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: conversation_enabled,
        active: true,
        advanced_options: %{}
      })

    agent
  end
end
