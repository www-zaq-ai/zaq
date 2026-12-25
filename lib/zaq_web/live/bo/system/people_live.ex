defmodule ZaqWeb.Live.BO.System.PeopleLive do
  @moduledoc "BO People directory orchestration, filter-scoped selection and confirmed actions."
  use ZaqWeb, :live_view

  import ZaqWeb.Components.SearchableSelect

  alias Zaq.Accounts.Person
  alias Zaq.Accounts.PersonChannel
  alias Zaq.Accounts.Team
  alias Zaq.Channels.ProviderCatalog, as: ChannelProvider
  alias Zaq.Ingestion
  alias ZaqWeb.Components.DesignSystem.Button, as: DSButton
  alias ZaqWeb.Components.DesignSystem.EmptyState
  alias ZaqWeb.Components.DesignSystem.ListSelection
  alias ZaqWeb.Components.DesignSystem.SimplePagination
  alias ZaqWeb.Components.DesignSystem.Switch, as: DSSwitch
  alias ZaqWeb.Components.DesignSystem.Table, as: DSTable
  alias ZaqWeb.Components.DesignSystem.Toggle, as: DSToggle
  alias ZaqWeb.Helpers.DateFormat
  alias ZaqWeb.Helpers.Selection
  alias ZaqWeb.Helpers.Timezone
  alias ZaqWeb.Live.BO.Communication.AgentRoutingOptions
  alias ZaqWeb.Live.BO.EngineDispatch
  alias ZaqWeb.Live.BO.System.PeopleTable
  alias ZaqWeb.Live.BO.System.PersonRouting
  alias ZaqWeb.Live.BO.System.TeamsTable

  def mount(_params, _session, socket) do
    socket =
      socket
      |> assign(:current_path, "/bo/people")
      |> assign(:teams, [])
      |> assign(:active_tab, :people)
      |> assign(:permissions_matrix, nil)
      |> assign(:resource_access_matrix, :hidden)
      |> assign(:permissions_generation, 0)
      |> assign(:loading, false)
      |> assign(:error, nil)
      |> assign(:selected_person, nil)
      |> assign(:routing_values, %{})
      |> assign(:modal_routing_values, %{})
      |> assign(:person_channels, [])
      |> assign(:person_documents, [])
      |> assign(:person_sessions, [])
      |> assign(:person_sessions_status, :idle)
      |> assign(:modal, nil)
      |> assign(:modal_entity, nil)
      |> assign(:modal_parent_id, nil)
      |> assign(:modal_changeset, nil)
      |> assign(:modal_errors, [])
      |> assign(:confirm_delete, nil)
      |> assign(:confirm_session, nil)
      |> assign(:selected_people, Selection.new(nil))
      |> assign(:merge_survivor, nil)
      |> assign(:merge_loser, nil)
      |> assign(:merge_search, "")
      |> assign(:merge_candidates, [])
      |> assign(:filter_name, "")
      |> assign(:filter_email, "")
      |> assign(:filter_phone, "")
      |> assign(:filter_complete, "all")
      |> assign(:filter_team_id, "")
      |> assign(:page, 1)
      |> assign(:per_page, 20)
      |> assign(:total_count, 0)
      |> assign(:agent_options, AgentRoutingOptions.agent_options())
      |> assign(:routing_targets, PersonRouting.routing_targets())

    {:ok, socket |> refresh_teams() |> refresh_people()}
  end

  def handle_params(%{"person_id" => id}, _uri, socket) do
    case fetch_person_with_channels(id) do
      nil ->
        {:noreply, socket}

      person ->
        person_documents = Ingestion.list_person_permissions(person.id)

        {:noreply,
         socket
         |> assign(:active_tab, :people)
         |> put_selected_person(person)
         |> assign(:person_channels, person.channels)
         |> assign(:person_documents, person_documents)
         |> put_person_sessions(person.id)
         |> assign(:confirm_delete, nil)}
    end
  end

  def handle_params(_params, _uri, socket), do: {:noreply, socket}

  # ── Tab ─────────────────────────────────────────────────────────────────

  def handle_event("switch_tab", %{"tab" => tab}, socket)
      when tab in ["people", "teams", "permissions"] do
    active_tab = %{"people" => :people, "teams" => :teams, "permissions" => :permissions}[tab]
    socket = if active_tab == :permissions, do: refresh_permissions(socket), else: socket

    {:noreply,
     socket
     |> assign(:active_tab, active_tab)
     |> assign(:selected_person, nil)
     |> assign(:person_channels, [])
     |> assign(:person_sessions, [])
     |> assign(:person_sessions_status, :idle)
     |> assign(:confirm_delete, nil)
     |> assign(:selected_people, Selection.clear(socket.assigns.selected_people))
     |> assign(:merge_survivor, nil)
     |> assign(:merge_loser, nil)
     |> assign(:merge_search, "")
     |> assign(:merge_candidates, [])}
  end

  def handle_event("switch_tab", _params, socket), do: {:noreply, socket}

  def handle_event(
        "set_permission",
        %{"scope" => scope, "permission" => permission, "enabled" => enabled},
        %{assigns: %{active_tab: :permissions, permissions_matrix: matrix}} = socket
      )
      when is_boolean(enabled) and is_binary(permission) and not is_nil(matrix) do
    column = Enum.find(matrix.scopes, &(permission_scope_key(&1.scope) == scope))

    if column do
      op = if enabled, do: :grant_permission, else: :revoke_permission
      result = people_command(op, %{scope: column.scope, permission: permission})
      socket = refresh_permissions(socket)

      case result do
        {:ok, _} ->
          {:noreply, socket}

        _ ->
          {:noreply, put_flash(socket, :error, "Permission change failed. Reload and try again.")}
      end
    else
      {:noreply,
       socket |> refresh_permissions() |> put_flash(:error, "Invalid permission change.")}
    end
  end

  def handle_event("set_permission", _params, socket),
    do:
      {:noreply,
       socket |> refresh_permissions() |> put_flash(:error, "Invalid permission change.")}

  def handle_event("reload_permissions", _params, socket),
    do: {:noreply, refresh_permissions(socket)}

  def handle_event(
        "set_team_resource_access",
        %{"team_id" => team_id, "resource_type" => resource_type, "enabled" => enabled} = params,
        %{assigns: %{active_tab: :permissions}} = socket
      )
      when is_integer(team_id) and is_binary(resource_type) and is_boolean(enabled) do
    request =
      if enabled do
        %{op: :grant, team_id: team_id, resource_type: resource_type}
      else
        %{
          op: :revoke,
          team_id: team_id,
          resource_type: resource_type,
          grant_id: params["grant_id"]
        }
      end

    result = resource_access_command(socket, request)
    socket = refresh_permissions(socket)

    case result do
      {:ok, _changed?} ->
        {:noreply, socket}

      _ ->
        {:noreply, put_flash(socket, :error, "Resource access could not be changed. Try again.")}
    end
  end

  def handle_event(
        "set_team_resource_access",
        _params,
        %{assigns: %{active_tab: :permissions}} = socket
      ),
      do:
        {:noreply,
         socket |> refresh_permissions() |> put_flash(:error, "Invalid resource access change.")}

  def handle_event("set_team_resource_access", _params, socket),
    do: {:noreply, socket}

  # ── Merge ────────────────────────────────────────────────────────────────

  # From incomplete tab — this person is the loser; user picks the survivor to keep
  def handle_event("open_merge_modal", %{"id" => id, "role" => "loser"}, socket) do
    loser = fetch_person_with_channels!(id)

    {:noreply,
     socket
     |> assign(:modal, :merge)
     |> assign(:modal_entity, :merge)
     |> assign(:merge_survivor, nil)
     |> assign(:merge_loser, loser)
     |> assign(:merge_search, "")
     |> assign(:merge_candidates, [])}
  end

  # From detail panel — this person is the survivor; user picks the loser to absorb
  def handle_event("open_merge_modal", %{"id" => id}, socket) do
    survivor = fetch_person_with_channels!(id)

    {:noreply,
     socket
     |> assign(:modal, :merge)
     |> assign(:modal_entity, :merge)
     |> assign(:merge_survivor, survivor)
     |> assign(:merge_loser, nil)
     |> assign(:merge_search, "")
     |> assign(:merge_candidates, [])}
  end

  def handle_event("merge_search", %{"merge_search" => query}, socket) do
    candidates =
      if String.length(query) >= 2 do
        exclude_ids =
          [
            socket.assigns.merge_survivor && socket.assigns.merge_survivor.id,
            socket.assigns.merge_loser && socket.assigns.merge_loser.id
          ]
          |> Enum.reject(&is_nil/1)

        search_people(query, exclude_ids)
      else
        []
      end

    {:noreply,
     socket
     |> assign(:merge_search, query)
     |> assign(:merge_candidates, candidates)}
  end

  def handle_event("select_merge_survivor", %{"id" => id}, socket) do
    survivor = fetch_person_with_channels!(id)

    {:noreply,
     socket
     |> assign(:merge_survivor, survivor)
     |> assign(:merge_search, "")
     |> assign(:merge_candidates, [])}
  end

  def handle_event("select_merge_loser", %{"id" => id}, socket) do
    loser = fetch_person_with_channels!(id)

    {:noreply,
     socket
     |> assign(:merge_loser, loser)
     |> assign(:merge_search, "")
     |> assign(:merge_candidates, [])}
  end

  def handle_event("confirm_merge", _params, socket) do
    survivor = socket.assigns.merge_survivor
    loser = socket.assigns.merge_loser

    case people_command(:merge, %{survivor_id: survivor.id, loser_id: loser.id}) do
      {:ok, updated_survivor} ->
        {:noreply,
         socket
         |> put_selected_person(updated_survivor)
         |> assign(:person_channels, updated_survivor.channels)
         |> assign(:modal, nil)
         |> assign(:modal_entity, nil)
         |> assign(:merge_survivor, nil)
         |> assign(:merge_loser, nil)
         |> refresh_people()
         |> put_flash(:info, "Persons merged successfully.")}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Merge failed. Please try again.")}
    end
  end

  # ── People selection ─────────────────────────────────────────────────────

  def handle_event("select_person", %{"id" => id}, socket) do
    person = fetch_person_with_channels!(id)
    person_documents = Ingestion.list_person_permissions(person.id)

    {:noreply,
     socket
     |> put_selected_person(person)
     |> assign(:person_channels, person.channels)
     |> assign(:person_documents, person_documents)
     |> put_person_sessions(person.id)
     |> assign(:confirm_delete, nil)}
  end

  def handle_event("open_revoke_session", %{"id" => id}, socket) do
    person = socket.assigns.selected_person

    if person && Enum.any?(socket.assigns.person_sessions, &(to_string(&1.id) == id)) do
      {:noreply,
       assign(socket, :confirm_session, %{
         action: :revoke,
         person_id: person.id,
         session_id: id
       })}
    else
      {:noreply, put_flash(socket, :error, "Session is no longer available.")}
    end
  end

  def handle_event(
        "reload_person_sessions",
        _params,
        %{assigns: %{selected_person: person}} = socket
      )
      when not is_nil(person),
      do: {:noreply, put_person_sessions(socket, person.id)}

  def handle_event("reload_person_sessions", _params, socket), do: {:noreply, socket}

  def handle_event(
        "open_revoke_all_sessions",
        _params,
        %{assigns: %{selected_person: person}} = socket
      )
      when not is_nil(person) do
    {:noreply, assign(socket, :confirm_session, %{action: :revoke_all, person_id: person.id})}
  end

  def handle_event("open_revoke_all_sessions", _params, socket), do: {:noreply, socket}

  def handle_event("cancel_session_revoke", _params, socket),
    do: {:noreply, assign(socket, :confirm_session, nil)}

  def handle_event(
        "confirm_session_revoke",
        _params,
        %{
          assigns: %{
            confirm_session: %{action: :revoke, person_id: person_id, session_id: session_id}
          }
        } =
          socket
      ) do
    result =
      people_command(:revoke_person_session, %{person_id: person_id, session_id: session_id})

    reload_sessions_after_action(socket, result, "Session revoked.")
  end

  def handle_event(
        "confirm_session_revoke",
        _params,
        %{assigns: %{confirm_session: %{action: :revoke_all, person_id: person_id}}} = socket
      ) do
    result = people_command(:revoke_all_person_sessions, %{person_id: person_id})
    reload_sessions_after_action(socket, result, "All sessions revoked.")
  end

  def handle_event("confirm_session_revoke", _params, socket), do: {:noreply, socket}

  def handle_event("toggle_person_selection", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.people, &(to_string(&1.id) == id)) do
      nil ->
        {:noreply, socket}

      person ->
        {:noreply,
         put_selection(socket, Selection.toggle(socket.assigns.selected_people, person.id))}
    end
  end

  def handle_event("toggle_people_page", _params, socket) do
    selection =
      Selection.toggle_page(
        socket.assigns.selected_people,
        Enum.map(socket.assigns.people, & &1.id)
      )

    {:noreply, put_selection(socket, selection)}
  end

  def handle_event("select_all_matching_people", _params, socket) do
    ids = Enum.map(socket.assigns.people, & &1.id)

    if Selection.page_state(socket.assigns.selected_people, ids) == :all do
      {:noreply, put_selection(socket, Selection.all_matching(socket.assigns.selected_people))}
    else
      {:noreply, socket}
    end
  end

  def handle_event("clear_people_selection", _params, socket) do
    {:noreply, put_selection(socket, Selection.clear(socket.assigns.selected_people))}
  end

  def handle_event("open_bulk_delete_modal", _params, socket) do
    selection = socket.assigns.selected_people

    request = %{
      mode: selection.mode,
      filters: selection.scope,
      ids: MapSet.to_list(selection.ids)
    }

    case people_command(:resolve_selection, request) do
      {:ok, []} ->
        {:noreply,
         socket
         |> assign(:confirm_delete, nil)
         |> put_flash(:info, "No selected people still match these filters.")}

      {:ok, ids} when is_list(ids) ->
        confirm = %{
          message: "Delete #{length(ids)} selected people? This cannot be undone.",
          event: "confirm_bulk_delete",
          cancel_event: "cancel_bulk_delete",
          person_ids: ids
        }

        {:noreply, assign(socket, :confirm_delete, confirm)}

      _ ->
        {:noreply,
         socket
         |> assign(:confirm_delete, nil)
         |> put_flash(:error, "Could not resolve selected people. Please try again.")}
    end
  end

  def handle_event("cancel_bulk_delete", _params, socket) do
    {:noreply, assign(socket, :confirm_delete, nil)}
  end

  def handle_event(
        "confirm_bulk_delete",
        _params,
        %{assigns: %{confirm_delete: %{event: "confirm_bulk_delete", person_ids: person_ids}}} =
          socket
      ) do
    case people_command(:bulk_delete, %{person_ids: person_ids}) do
      {:ok, %{deleted_count: deleted_count, failed_ids: []}} ->
        selected_person = socket.assigns.selected_person

        selected_person =
          if selected_person && selected_person.id in person_ids do
            nil
          else
            selected_person
          end

        {:noreply,
         socket
         |> put_selected_person(selected_person)
         |> assign(
           :person_channels,
           if(selected_person, do: socket.assigns.person_channels, else: [])
         )
         |> assign(
           :person_documents,
           if(selected_person, do: socket.assigns.person_documents, else: [])
         )
         |> assign(:selected_people, Selection.clear(socket.assigns.selected_people))
         |> assign(:confirm_delete, nil)
         |> refresh_people()
         |> put_flash(:info, "Deleted #{deleted_count} people.")}

      {:ok, %{failed_ids: failed_ids}} ->
        {:noreply,
         socket
         |> assign(:confirm_delete, nil)
         |> put_flash(
           :error,
           "No people were deleted. Could not delete IDs: #{Enum.join(failed_ids, ", ")}. Please review the selection and retry."
         )}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:confirm_delete, nil)
         |> put_flash(:error, "Bulk delete failed: #{inspect(reason)}")}
    end
  end

  def handle_event("confirm_bulk_delete", _params, socket), do: {:noreply, socket}

  def handle_event("deselect_person", _params, socket) do
    {:noreply,
     socket
     |> assign(:selected_person, nil)
     |> assign(:person_channels, [])
     |> assign(:person_documents, [])
     |> assign(:person_sessions, [])
     |> assign(:person_sessions_status, :idle)
     |> assign(:confirm_delete, nil)}
  end

  # ── Modal open ───────────────────────────────────────────────────────────

  def handle_event(
        "open_modal",
        %{"action" => action, "entity" => "person"} = params,
        socket
      ) do
    changeset =
      case action do
        "edit" ->
          person = fetch_person!(params["id"])
          Person.update_changeset(person, %{})

        _ ->
          Person.changeset(%Person{}, %{})
      end

    {:noreply,
     socket
     |> assign(:modal, String.to_existing_atom(action))
     |> assign(:modal_entity, :person)
     |> assign(:modal_parent_id, nil)
     |> assign(:modal_changeset, changeset)
     |> assign(:modal_routing_values, PersonRouting.routing_values(changeset.data))
     |> assign(:modal_errors, [])}
  end

  def handle_event(
        "open_modal",
        %{"action" => action, "entity" => "channel"} = params,
        socket
      ) do
    changeset =
      case action do
        "edit" ->
          channel =
            Enum.find(socket.assigns.person_channels, &(&1.id == String.to_integer(params["id"])))

          PersonChannel.update_changeset(channel, %{})

        _ ->
          PersonChannel.changeset(%PersonChannel{}, %{})
      end

    {:noreply,
     socket
     |> assign(:modal, String.to_existing_atom(action))
     |> assign(:modal_entity, :channel)
     |> assign(:modal_parent_id, params["parent_id"])
     |> assign(:modal_changeset, changeset)
     |> assign(:modal_errors, [])}
  end

  def handle_event(
        "open_modal",
        %{"action" => action, "entity" => "team"} = params,
        socket
      ) do
    changeset =
      case action do
        "edit" ->
          team = fetch_team!(params["id"])
          Team.update_changeset(team, %{})

        _ ->
          Team.changeset(%Team{}, %{})
      end

    {:noreply,
     socket
     |> assign(:modal, String.to_existing_atom(action))
     |> assign(:modal_entity, :team)
     |> assign(:modal_parent_id, nil)
     |> assign(:modal_changeset, changeset)
     |> assign(:modal_errors, [])}
  end

  def handle_event("close_modal", _params, socket) do
    {:noreply,
     socket
     |> assign(:modal, nil)
     |> assign(:modal_entity, nil)
     |> assign(:modal_parent_id, nil)
     |> assign(:modal_changeset, nil)
     |> assign(:modal_errors, [])
     |> assign(:merge_survivor, nil)
     |> assign(:merge_loser, nil)
     |> assign(:merge_search, "")
     |> assign(:merge_candidates, [])}
  end

  # ── Validate ─────────────────────────────────────────────────────────────

  def handle_event("validate", %{"person" => attrs}, socket) do
    changeset =
      case socket.assigns.modal do
        :edit -> Person.update_changeset(socket.assigns.modal_changeset.data, attrs)
        _ -> Person.changeset(%Person{}, attrs)
      end
      |> Map.put(:action, :validate)

    {:noreply, assign(socket, :modal_changeset, changeset)}
  end

  def handle_event("validate", %{"channel" => attrs}, socket) do
    changeset =
      case socket.assigns.modal do
        :edit -> PersonChannel.update_changeset(socket.assigns.modal_changeset.data, attrs)
        _ -> PersonChannel.changeset(%PersonChannel{}, attrs)
      end
      |> Map.put(:action, :validate)

    {:noreply, assign(socket, :modal_changeset, changeset)}
  end

  def handle_event("validate", %{"team" => attrs}, socket) do
    changeset =
      case socket.assigns.modal do
        :edit -> Team.update_changeset(socket.assigns.modal_changeset.data, attrs)
        _ -> Team.changeset(%Team{}, attrs)
      end
      |> Map.put(:action, :validate)

    {:noreply, assign(socket, :modal_changeset, changeset)}
  end

  # ── Save ─────────────────────────────────────────────────────────────────

  def handle_event("save", %{"person" => attrs}, socket) do
    result =
      case socket.assigns.modal do
        :edit ->
          people_command(:update, %{id: socket.assigns.modal_changeset.data.id, attrs: attrs})

        _ ->
          people_command(:create, %{attrs: attrs})
      end

    case result do
      {:ok, person} ->
        routing_result = PersonRouting.maybe_persist_person_global_rule(person, attrs)

        selected =
          if socket.assigns.selected_person do
            fetch_person_with_channels!(socket.assigns.selected_person.id)
          end

        socket =
          socket
          |> put_selected_person(selected)
          |> assign(:person_channels, if(selected, do: selected.channels, else: []))
          |> assign(:modal, nil)
          |> assign(:modal_entity, nil)
          |> assign(:modal_changeset, nil)
          |> assign(:modal_errors, [])
          |> refresh_people()

        {:noreply, maybe_put_routing_error(socket, routing_result)}

      {:error, changeset} ->
        {:noreply, assign(socket, :modal_changeset, changeset)}
    end
  end

  def handle_event("save", %{"channel" => attrs}, socket) do
    person_id = socket.assigns.modal_parent_id || socket.assigns.selected_person.id

    result =
      case AgentRoutingOptions.form_rules(attrs["rules"]) do
        {:ok, rules} ->
          attrs = Map.delete(attrs, "rules")

          case socket.assigns.modal do
            :edit ->
              people_command(:update_channel, %{
                id: socket.assigns.modal_changeset.data.id,
                attrs: attrs,
                rules: rules
              })

            _ ->
              attrs
              |> Map.put("person_id", person_id)
              |> then(&people_command(:add_channel, %{attrs: &1, rules: rules}))
          end

        {:error, reason} ->
          {:error,
           Ecto.Changeset.add_error(
             socket.assigns.modal_changeset,
             :channel_config_id,
             "invalid routing selection: #{inspect(reason)}"
           )}
      end

    case result do
      {:ok, _channel} ->
        person = fetch_person_with_channels!(person_id)

        socket =
          socket
          |> put_selected_person(person)
          |> assign(:person_channels, person.channels)
          |> assign(:modal, nil)
          |> assign(:modal_entity, nil)
          |> assign(:modal_changeset, nil)
          |> assign(:modal_errors, [])
          |> refresh_people()

        {:noreply, socket}

      {:error, changeset} ->
        {:noreply, assign(socket, :modal_changeset, changeset)}
    end
  end

  def handle_event("save", %{"team" => attrs}, socket) do
    result =
      case socket.assigns.modal do
        :edit ->
          people_command(:update_team, %{id: socket.assigns.modal_changeset.data.id, attrs: attrs})

        _ ->
          people_command(:create_team, %{attrs: attrs})
      end

    case result do
      {:ok, _team} ->
        {:noreply,
         socket
         |> refresh_teams()
         |> assign(:modal, nil)
         |> assign(:modal_entity, nil)
         |> assign(:modal_changeset, nil)
         |> assign(:modal_errors, [])
         |> refresh_people()}

      {:error, changeset} ->
        {:noreply, assign(socket, :modal_changeset, changeset)}
    end
  end

  # ── Delete ───────────────────────────────────────────────────────────────

  def handle_event("confirm_delete", %{"entity" => entity, "id" => id}, socket) do
    {:noreply, assign(socket, :confirm_delete, %{entity: entity, id: id})}
  end

  def handle_event("cancel_delete", _params, socket) do
    {:noreply, assign(socket, :confirm_delete, nil)}
  end

  def handle_event(
        "delete",
        _params,
        %{assigns: %{confirm_delete: %{entity: "person", id: id}}} = socket
      ) do
    case people_command(:delete, %{id: id}) do
      {:ok, _} ->
        deselect =
          socket.assigns.selected_person && to_string(socket.assigns.selected_person.id) == id

        {:noreply,
         socket
         |> assign(:selected_person, if(deselect, do: nil, else: socket.assigns.selected_person))
         |> assign(:person_channels, if(deselect, do: [], else: socket.assigns.person_channels))
         |> assign(:confirm_delete, nil)
         |> refresh_people()}

      {:error, _} ->
        {:noreply, assign(socket, :confirm_delete, nil)}
    end
  end

  def handle_event(
        "delete",
        _params,
        %{assigns: %{confirm_delete: %{entity: "channel", id: id}}} = socket
      ) do
    channel = Enum.find(socket.assigns.person_channels, &(to_string(&1.id) == id))

    case people_command(:delete_channel, %{id: channel.id}) do
      {:ok, _} ->
        person = fetch_person_with_channels!(socket.assigns.selected_person.id)

        {:noreply,
         socket
         |> put_selected_person(person)
         |> assign(:person_channels, person.channels)
         |> assign(:confirm_delete, nil)
         |> refresh_people()}

      {:error, _} ->
        {:noreply, assign(socket, :confirm_delete, nil)}
    end
  end

  def handle_event(
        "delete",
        _params,
        %{assigns: %{confirm_delete: %{entity: "team", id: id}}} = socket
      ) do
    case people_command(:delete_team, %{id: id}) do
      {:ok, _} ->
        {:noreply,
         socket
         |> refresh_teams()
         |> assign(:confirm_delete, nil)
         |> refresh_people()}

      {:error, _} ->
        {:noreply, assign(socket, :confirm_delete, nil)}
    end
  end

  # ── Channel reorder ───────────────────────────────────────────────────────

  def handle_event("move_channel_up", %{"channel_id" => channel_id}, socket) do
    channels = socket.assigns.person_channels
    idx = Enum.find_index(channels, &(to_string(&1.id) == channel_id))

    if idx && idx > 0 do
      current = Enum.at(channels, idx)
      previous = Enum.at(channels, idx - 1)
      people_command(:swap_channel_weights, %{a_id: current.id, b_id: previous.id})
      person = fetch_person_with_channels!(socket.assigns.selected_person.id)

      {:noreply,
       socket
       |> put_selected_person(person)
       |> assign(:person_channels, person.channels)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("move_channel_down", %{"channel_id" => channel_id}, socket) do
    channels = socket.assigns.person_channels
    idx = Enum.find_index(channels, &(to_string(&1.id) == channel_id))

    if idx && idx < length(channels) - 1 do
      current = Enum.at(channels, idx)
      next = Enum.at(channels, idx + 1)
      people_command(:swap_channel_weights, %{a_id: current.id, b_id: next.id})
      person = fetch_person_with_channels!(socket.assigns.selected_person.id)

      {:noreply,
       socket
       |> put_selected_person(person)
       |> assign(:person_channels, person.channels)}
    else
      {:noreply, socket}
    end
  end

  # ── Team assignment ───────────────────────────────────────────────────────

  def handle_event("assign_team_select", %{"team_id" => team_id_str}, socket) do
    case Integer.parse(team_id_str) do
      {team_id, ""} -> assign_team_to_selected(socket, team_id)
      # Non-numeric value (e.g. a not-yet-created team name typed in the inline
      # create flow, or a blank selection) — `create_and_assign_team` owns that
      # path, so ignore it here instead of crashing on `String.to_integer/1`.
      _ -> {:noreply, socket}
    end
  end

  def handle_event("toggle_team", %{"team_id" => team_id_str}, socket) do
    team_id = String.to_integer(team_id_str)
    person = socket.assigns.selected_person

    result =
      if team_id in person.team_ids do
        people_command(:unassign_team, %{person_id: person.id, team_id: team_id})
      else
        people_command(:assign_team, %{person_id: person.id, team_id: team_id})
      end

    case result do
      {:ok, updated_person} ->
        person_with_channels = fetch_person_with_channels!(updated_person.id)

        {:noreply,
         socket
         |> put_selected_person(person_with_channels)
         |> assign(:person_channels, person_with_channels.channels)
         |> refresh_people()}

      {:error, _} ->
        {:noreply, socket}
    end
  end

  # ── Inline team create (fired by SearchableSelect via pushEvent) ─────────────

  def handle_event("create_and_assign_team", %{"name" => name}, socket) do
    person = socket.assigns.selected_person

    with {:ok, team} <- people_command(:create_team, %{attrs: %{name: name}}),
         {:ok, _} <- people_command(:assign_team, %{person_id: person.id, team_id: team.id}) do
      person_with_channels = fetch_person_with_channels!(person.id)

      {:noreply,
       socket
       |> refresh_teams()
       |> put_selected_person(person_with_channels)
       |> assign(:person_channels, person_with_channels.channels)
       |> refresh_people()
       |> put_flash(:info, "Team \"#{name}\" created and assigned.")}
    else
      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Failed to create team.")}
    end
  end

  # ── People filters ────────────────────────────────────────────────────────────

  def handle_event("filter_people", params, socket) do
    {:noreply,
     socket
     |> assign(:filter_name, Map.get(params, "filter_name", ""))
     |> assign(:filter_email, Map.get(params, "filter_email", ""))
     |> assign(:filter_phone, Map.get(params, "filter_phone", ""))
     |> assign(:filter_complete, Map.get(params, "filter_complete", "all"))
     |> assign(:filter_team_id, Map.get(params, "filter_team_id", ""))
     |> assign(:page, 1)
     |> refresh_people()}
  end

  def handle_event("change_page", %{"page" => page}, socket) do
    case Integer.parse(page) do
      {page, ""} when page > 0 -> {:noreply, socket |> assign(:page, page) |> refresh_people()}
      _ -> {:noreply, socket}
    end
  end

  # ── Helpers ─────────────────────────────────────────────────────────────────

  defp assign_team_to_selected(socket, team_id) do
    person = socket.assigns.selected_person

    case people_command(:assign_team, %{person_id: person.id, team_id: team_id}) do
      {:ok, updated_person} ->
        person_with_channels = fetch_person_with_channels!(updated_person.id)

        {:noreply,
         socket
         |> put_selected_person(person_with_channels)
         |> assign(:person_channels, person_with_channels.channels)
         |> refresh_people()}

      {:error, _} ->
        {:noreply, socket}
    end
  end

  defp refresh_people(socket) do
    filters = %{
      "name" => socket.assigns.filter_name,
      "email" => socket.assigns.filter_email,
      "phone" => socket.assigns.filter_phone,
      "complete" => socket.assigns.filter_complete,
      "team_id" => socket.assigns.filter_team_id
    }

    opts = [page: socket.assigns.page, per_page: socket.assigns.per_page]

    {people, total} =
      case people_command(:filter, %{filters: filters, opts: opts}) do
        {rows, count} when is_list(rows) and is_integer(count) -> {rows, count}
        _ -> {[], 0}
      end

    selected_people = Selection.scope(socket.assigns.selected_people, filters)

    socket =
      if selected_people == socket.assigns.selected_people,
        do: socket,
        else: put_selection(socket, selected_people)

    last_page = max(ceil(total / socket.assigns.per_page), 1)

    if socket.assigns.page > last_page do
      socket |> assign(:page, last_page) |> refresh_people()
    else
      socket |> assign(:people, people) |> assign(:total_count, total)
    end
  end

  defp put_selection(socket, selection) do
    socket |> assign(:selected_people, selection) |> assign(:confirm_delete, nil)
  end

  defp refresh_teams(socket) do
    teams =
      case people_command(:list_teams, %{}) do
        {:ok, teams} when is_list(teams) -> teams
        _ -> []
      end

    assign(socket, :teams, teams)
  end

  defp people_command(op, params) when is_atom(op) and is_map(params) do
    EngineDispatch.dispatch(:people_command, %{op: op, params: params})
  end

  defp put_selected_person(socket, person) do
    socket
    |> assign(:selected_person, person)
    |> assign(:routing_values, PersonRouting.routing_values(person))
  end

  defp fetch_person_sessions(person_id) do
    case people_command(:list_person_sessions, %{person_id: person_id, active_only: true}) do
      {:ok, sessions} when is_list(sessions) -> {:ok, sessions}
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_response}
    end
  end

  defp put_person_sessions(socket, person_id) do
    case fetch_person_sessions(person_id) do
      {:ok, sessions} ->
        socket
        |> assign(:person_sessions, sessions)
        |> assign(:person_sessions_status, :loaded)

      {:error, _reason} ->
        socket
        |> assign(:person_sessions, [])
        |> assign(:person_sessions_status, :unavailable)
    end
  end

  defp reload_sessions_after_action(socket, {:ok, _result}, message) do
    person = socket.assigns.selected_person

    case person && fetch_person_with_channels(person.id) do
      nil ->
        {:noreply,
         socket
         |> assign(:selected_person, nil)
         |> assign(:person_channels, [])
         |> assign(:person_documents, [])
         |> assign(:person_sessions, [])
         |> assign(:person_sessions_status, :idle)
         |> assign(:confirm_session, nil)
         |> put_flash(:info, message)}

      selected ->
        {:noreply,
         socket
         |> put_selected_person(selected)
         |> assign(:person_channels, selected.channels)
         |> assign(:person_documents, Ingestion.list_person_permissions(selected.id))
         |> put_person_sessions(selected.id)
         |> assign(:confirm_session, nil)
         |> put_flash(:info, message)}
    end
  end

  defp reload_sessions_after_action(socket, {:error, _reason}, _message) do
    {:noreply,
     socket
     |> assign(:confirm_session, nil)
     |> put_flash(:error, "Session action failed. Reload and try again.")}
  end

  defp refresh_permissions(socket) do
    # Native checkboxes mutate before the event. Reconcile their DOM even when
    # the authoritative matrix equals the previous assign (failed/no-op writes).
    resource_access =
      case resource_access_command(socket, %{op: :list}) do
        {:ok, matrix} -> matrix
        {:error, :unauthorized} -> :hidden
        _ -> :unavailable
      end

    socket =
      socket
      |> update(:permissions_generation, &(&1 + 1))
      |> assign(:resource_access_matrix, resource_access)

    case people_command(:permissions_matrix, %{}) do
      {:ok, matrix} ->
        assign(socket, :permissions_matrix, matrix)

      _ ->
        socket
        |> assign(:permissions_matrix, nil)
        |> put_flash(:error, "Permissions could not be loaded. Reload before making changes.")
    end
  end

  defp resource_access_command(socket, request) do
    EngineDispatch.dispatch(:team_resource_access, request,
      actor: %{user_id: socket.assigns.current_user.id},
      confidential: true
    )
  end

  defp permission_scope_key(:everyone), do: "everyone"
  defp permission_scope_key({:team, id}), do: "team-#{id}"

  defp maybe_put_routing_error(socket, {:ok, _result}), do: socket

  defp maybe_put_routing_error(socket, {:error, reason}),
    do: put_flash(socket, :error, "Routing rule save failed: #{inspect(reason)}")

  defp fetch_person_with_channels(id) do
    case people_command(:get_with_channels, %{id: id}) do
      {:ok, person} -> person
      _ -> nil
    end
  end

  defp fetch_person_with_channels!(id) do
    case fetch_person_with_channels(id) do
      nil -> raise Ecto.NoResultsError, queryable: Person
      person -> person
    end
  end

  defp fetch_person!(id) do
    case people_command(:get, %{id: id}) do
      {:ok, person} -> person
      _ -> raise Ecto.NoResultsError, queryable: Person
    end
  end

  defp format_session_time(nil), do: "Never"

  defp format_session_time(%DateTime{} = datetime), do: DateFormat.format_datetime(datetime)

  defp fetch_team!(id) do
    case people_command(:get_team, %{id: id}) do
      {:ok, team} -> team
      _ -> raise Ecto.NoResultsError, queryable: Team
    end
  end

  defp search_people(query, exclude_ids) do
    case people_command(:search, %{query: query, exclude_ids: exclude_ids, limit: 10}) do
      {:ok, people} when is_list(people) -> people
      _ -> []
    end
  end

  # ── Components ──────────────────────────────────────────────────────────────

  defp delete_confirm_bar(assigns) do
    ~H"""
    <div
      id={Map.get(@confirm_delete, :id, "people-delete-confirmation")}
      class="mb-4 rounded-xl bg-red-50 border border-red-200 px-5 py-3 flex items-center justify-between gap-4"
    >
      <p class="font-mono text-sm text-red-700">
        {Map.get(@confirm_delete, :message) ||
          "Are you sure you want to delete this #{@confirm_delete.entity}? This cannot be undone."}
      </p>
      <div class="flex items-center gap-2 flex-shrink-0">
        <button
          phx-click={Map.get(@confirm_delete, :event, "delete")}
          class="font-mono text-[0.75rem] font-bold px-4 py-1.5 rounded-lg bg-red-600 text-white hover:bg-red-700 transition-colors"
        >
          Confirm
        </button>
        <button
          phx-click={Map.get(@confirm_delete, :cancel_event, "cancel_delete")}
          class="font-mono text-[0.75rem] px-4 py-1.5 rounded-lg border border-black/15 text-black/60 hover:bg-black/5 transition-colors"
        >
          Cancel
        </button>
      </div>
    </div>
    """
  end

  defp people_tab(assigns) do
    ~H"""
    <div>
      <form
        id="people-filter-form"
        phx-change="filter_people"
        class="zaq-master-pane-filter-bar"
      >
        <input
          type="text"
          name="filter_name"
          value={@filter_name}
          phx-debounce="300"
          placeholder="Name…"
          class="font-mono text-[0.72rem] text-black px-2.5 py-1.5 rounded-lg border border-black/12 bg-black/[0.02] focus:outline-none focus:ring-1 focus:ring-[var(--zaq-color-accent-border)] min-w-[80px] flex-1"
        />
        <input
          type="text"
          name="filter_email"
          value={@filter_email}
          phx-debounce="300"
          placeholder="Email…"
          class="font-mono text-[0.72rem] text-black px-2.5 py-1.5 rounded-lg border border-black/12 bg-black/[0.02] focus:outline-none focus:ring-1 focus:ring-[var(--zaq-color-accent-border)] min-w-[80px] flex-1"
        />
        <input
          type="text"
          name="filter_phone"
          value={@filter_phone}
          phx-debounce="300"
          placeholder="Phone…"
          class="font-mono text-[0.72rem] text-black px-2.5 py-1.5 rounded-lg border border-black/12 bg-black/[0.02] focus:outline-none focus:ring-1 focus:ring-[var(--zaq-color-accent-border)] min-w-[70px] flex-1"
        />
        <select
          name="filter_complete"
          class="font-mono text-[0.72rem] text-black px-2 py-1.5 rounded-lg border border-black/12 bg-white focus:outline-none focus:ring-1 focus:ring-[var(--zaq-color-accent-border)]"
        >
          <option value="all" selected={@filter_complete == "all"}>All</option>
          <option value="complete" selected={@filter_complete == "complete"}>Complete</option>
          <option value="incomplete" selected={@filter_complete == "incomplete"}>Incomplete</option>
        </select>
        <div class="min-w-[130px]">
          <.searchable_select
            id="filter-team-select"
            name="filter_team_id"
            value={@filter_team_id}
            options={[{"All teams", ""} | Enum.map(@teams, &{&1.name, &1.id})]}
            placeholder="Search teams…"
            empty_label="All teams"
            compact={true}
          />
        </div>
      </form>
      <ListSelection.list_selection
        id="people-selection"
        selection={@selected_people}
        page_ids={Enum.map(@people, & &1.id)}
        total_count={@total_count}
        page_event="toggle_people_page"
        all_event="select_all_matching_people"
        clear_event="clear_people_selection"
      >
        <:actions>
          <DSButton.button
            id="bulk-delete-button"
            variant={:tertiary}
            danger
            phx-click="open_bulk_delete_modal"
          >
            Delete selected
          </DSButton.button>
        </:actions>
      </ListSelection.list_selection>
      <EmptyState.empty_state
        :if={@people == []}
        title="No people yet."
        hint={"Click \"New Person\" to add one."}
      />
      <PeopleTable.people_table
        :if={@people != []}
        people={@people}
        selected_people={@selected_people}
        selected_person={@selected_person}
      />
      <SimplePagination.simple_pagination
        page={@page}
        per_page={@per_page}
        total_count={@total_count}
      />
    </div>
    """
  end

  defp teams_tab(assigns) do
    ~H"""
    <div>
      <EmptyState.empty_state
        :if={@teams == []}
        title="No teams yet."
        hint={"Click \"New Team\" to add one."}
      />
      <TeamsTable.teams_table :if={@teams != []} teams={@teams} />
    </div>
    """
  end

  defp person_detail(assigns) do
    ~H"""
    <div class="flex-1 min-w-0">
      <div class="bg-white rounded-xl border border-black/10">
        <%!-- Header --%>
        <div class="flex items-start justify-between px-6 py-5 border-b border-black/8">
          <div class="flex items-center gap-4 min-w-0">
            <div class="w-12 h-12 rounded-xl zaq-bg-ink-soft grid place-items-center flex-shrink-0 font-mono text-lg font-bold zaq-text-ink-soft">
              {String.first(@selected_person.full_name) |> String.upcase()}
            </div>
            <div class="min-w-0">
              <h3 class="font-mono text-base font-bold zaq-text-ink truncate">
                {@selected_person.full_name}
              </h3>
              <p :if={@selected_person.email} class="font-mono text-[0.72rem] text-black/45 mt-0.5">
                {@selected_person.email}
              </p>
            </div>
          </div>
          <div class="flex items-center gap-2 flex-shrink-0 ml-4">
            <button
              phx-click="open_modal"
              phx-value-action="edit"
              phx-value-entity="person"
              phx-value-id={@selected_person.id}
              class="font-mono text-[0.7rem] px-3 py-1.5 rounded-lg border border-black/15 text-black/60 hover:bg-black/5 transition-colors"
            >
              Edit
            </button>
            <button
              phx-click="open_merge_modal"
              phx-value-id={@selected_person.id}
              class="font-mono text-[0.7rem] px-3 py-1.5 rounded-lg border border-[var(--zaq-color-accent)] zaq-text-accent hover:bg-[var(--zaq-color-accent-soft)] transition-colors"
            >
              Merge
            </button>
            <button
              phx-click="confirm_delete"
              phx-value-entity="person"
              phx-value-id={@selected_person.id}
              class="font-mono text-[0.7rem] px-3 py-1.5 rounded-lg border border-red-200 text-red-500 hover:bg-red-50 transition-colors"
            >
              Delete
            </button>
            <button
              phx-click="deselect_person"
              class="w-7 h-7 rounded-lg border border-black/15 text-black/40 hover:bg-black/5 flex items-center justify-center transition-colors"
            >
              <svg
                class="w-3.5 h-3.5"
                fill="none"
                stroke="currentColor"
                stroke-width="2.5"
                viewBox="0 0 24 24"
              >
                <path stroke-linecap="round" stroke-linejoin="round" d="M6 18L18 6M6 6l12 12" />
              </svg>
            </button>
          </div>
        </div>
        <%!-- Info grid --%>
        <div class="px-6 py-4 grid grid-cols-3 gap-4 border-b border-black/6">
          <div>
            <p class="font-mono text-[0.62rem] text-black/35 uppercase tracking-wider mb-1">Role</p>
            <p class="font-mono text-[0.78rem] text-black/70">{@selected_person.role || "—"}</p>
          </div>
          <div>
            <p class="font-mono text-[0.62rem] text-black/35 uppercase tracking-wider mb-1">Status</p>
            <div class="flex items-center gap-1.5 flex-wrap">
              <DSTable.table_badge status={@selected_person.status} />
              <span
                :if={@selected_person.incomplete}
                class="font-mono text-[0.62rem] px-1.5 py-0.5 rounded bg-amber-100 text-amber-600 border border-amber-200"
              >
                incomplete
              </span>
              <% global_routing_value = PersonRouting.cached_value(@routing_values) %>
              <span
                id="person-global-routing-badge"
                class="font-mono text-[0.62rem] px-1.5 py-0.5 rounded zaq-bg-accent-soft zaq-text-accent border border-[var(--zaq-color-accent)]"
              >
                routes: {PersonRouting.routing_choice_label(global_routing_value, @agent_options)}
              </span>
            </div>
          </div>
          <div>
            <p class="font-mono text-[0.62rem] text-black/35 uppercase tracking-wider mb-1">Email</p>
            <p class="font-mono text-[0.78rem] text-black/70 truncate">
              {@selected_person.email || "—"}
            </p>
          </div>
          <div>
            <p class="font-mono text-[0.62rem] text-black/35 uppercase tracking-wider mb-1">Phone</p>
            <p class="font-mono text-[0.78rem] text-black/70 truncate">
              {@selected_person.phone || "—"}
            </p>
          </div>
        </div>
        <section
          :if={(@selected_person.merge_history || []) != []}
          class="zaq-layout-stack p-4"
          aria-label="Merged entries"
        >
          <h4 class="zaq-text-h4">Merged entries</h4>
          <DSTable.table id="person-merged-entries">
            <:head>
              <DSTable.table_head_row>
                <DSTable.table_cell
                  :for={label <- ["Previous ID", "Label", "Merged at (UTC)"]}
                  element={:th}
                >
                  <DSTable.table_text label={label} tone={:tertiary} />
                </DSTable.table_cell>
              </DSTable.table_head_row>
            </:head>
            <:body>
              <DSTable.table_row :for={entry <- @selected_person.merge_history || []}>
                <DSTable.table_cell>
                  <DSTable.table_text label={to_string(entry["id"])} />
                </DSTable.table_cell>
                <DSTable.table_cell>
                  <DSTable.table_text label={entry["label"]} />
                </DSTable.table_cell>
                <DSTable.table_cell>
                  <DSTable.table_text label={entry["merged_at"]} />
                </DSTable.table_cell>
              </DSTable.table_row>
            </:body>
          </DSTable.table>
        </section>
        <%!-- Active sessions section --%>
        <section id="person-sessions" class="px-6 py-4 border-b border-black/6">
          <div class="flex items-center justify-between gap-4 mb-3">
            <p class="font-mono text-[0.62rem] text-black/35 uppercase tracking-wider">
              Active sessions
            </p>
            <DSButton.button
              :if={@person_sessions_status == :loaded and @person_sessions != []}
              id="revoke-all-person-sessions"
              variant={:tertiary}
              danger
              phx-click="open_revoke_all_sessions"
            >
              Revoke all
            </DSButton.button>
          </div>
          <div
            :if={@person_sessions_status == :unavailable}
            class="flex items-center justify-between gap-3"
          >
            <p
              class="zaq-text-body-sm"
              style="color: var(--zaq-text-color-body-danger)"
            >
              Active sessions could not be loaded.
            </p>
            <DSButton.button
              id="retry-person-sessions"
              variant={:tertiary}
              phx-click="reload_person_sessions"
            >
              Retry
            </DSButton.button>
          </div>
          <p
            :if={@person_sessions_status == :loaded and @person_sessions == []}
            class="zaq-text-body-sm text-black/40"
          >
            No active sessions.
          </p>
          <DSTable.table
            :if={@person_sessions_status == :loaded and @person_sessions != []}
            id="person-active-sessions"
          >
            <:head>
              <DSTable.table_head_row>
                <DSTable.table_cell
                  :for={label <- ["Created", "Last activity", "Expires", ""]}
                  element={:th}
                >
                  <DSTable.table_text label={label} tone={:tertiary} />
                </DSTable.table_cell>
              </DSTable.table_head_row>
            </:head>
            <:body>
              <DSTable.table_row :for={session <- @person_sessions}>
                <DSTable.table_cell>
                  <DSTable.table_text label={format_session_time(session.inserted_at)} />
                </DSTable.table_cell>
                <DSTable.table_cell>
                  <DSTable.table_text label={format_session_time(session.last_seen_at)} />
                </DSTable.table_cell>
                <DSTable.table_cell>
                  <DSTable.table_text label={format_session_time(session.expires_at)} />
                </DSTable.table_cell>
                <DSTable.table_cell>
                  <DSButton.button
                    id={"revoke-person-session-#{session.id}"}
                    variant={:secondary}
                    phx-click="open_revoke_session"
                    phx-value-id={session.id}
                  >
                    Revoke
                  </DSButton.button>
                </DSTable.table_cell>
              </DSTable.table_row>
            </:body>
          </DSTable.table>
        </section>
        <%!-- Teams section --%>
        <div class="px-6 py-4 border-b border-black/6">
          <p class="font-mono text-[0.62rem] text-black/35 uppercase tracking-wider mb-3">Teams</p>
          <% teams_map = Map.new(@teams, &{&1.id, &1}) %>
          <div class="flex flex-wrap gap-1.5 mb-3">
            <span :if={@selected_person.team_ids == []} class="font-mono text-[0.72rem] text-black/30">
              No teams assigned.
            </span>
            <span
              :for={tid <- @selected_person.team_ids}
              :if={Map.has_key?(teams_map, tid)}
              data-testid={"person-team-badge-#{tid}"}
              class="inline-flex items-center gap-1 font-mono text-[0.68rem] pl-2 pr-1 py-0.5 rounded-full zaq-bg-ink-soft zaq-text-ink-soft border zaq-border-ink-soft"
            >
              {teams_map[tid].name}
              <button
                phx-click="toggle_team"
                phx-value-team_id={tid}
                class="w-3.5 h-3.5 rounded-full flex items-center justify-center zaq-text-ink-soft hover:text-[var(--zaq-color-ink)] hover:bg-black/10 transition-colors"
                title="Remove"
              >
                <svg
                  class="w-2.5 h-2.5"
                  fill="none"
                  stroke="currentColor"
                  stroke-width="2.5"
                  viewBox="0 0 24 24"
                >
                  <path stroke-linecap="round" stroke-linejoin="round" d="M6 18L18 6M6 6l12 12" />
                </svg>
              </button>
            </span>
          </div>
          <% unassigned_teams = Enum.reject(@teams, &(&1.id in @selected_person.team_ids)) %>
          <form id={"assign-team-form-#{@selected_person.id}"} phx-change="assign_team_select">
            <.searchable_select
              id={"team-select-#{@selected_person.id}-#{length(@selected_person.team_ids)}"}
              name="team_id"
              value=""
              options={Enum.map(unassigned_teams, &{&1.name, &1.id})}
              placeholder="Search or create team…"
              empty_label="Assign a team…"
              allow_create={true}
              on_create_event="create_and_assign_team"
            />
          </form>
        </div>
        <%!-- Documents section --%>
        <div class="px-6 py-4 border-b border-black/6">
          <p class="font-mono text-[0.62rem] text-black/35 uppercase tracking-wider mb-3">
            Documents
          </p>
          <div :if={@person_documents == []} class="py-2">
            <p class="font-mono text-[0.72rem] text-black/25">
              No documents shared with this person.
            </p>
          </div>
          <div :if={@person_documents != []} class="max-h-48 overflow-y-auto space-y-1.5 pr-1">
            <div
              :for={perm <- @person_documents}
              class="flex items-center gap-2 px-3 py-2 rounded-lg bg-black/[0.02] border border-black/6"
            >
              <div class="flex-1 min-w-0">
                <p class="font-mono text-[0.75rem] text-black/70 truncate">
                  {perm.document.title || perm.document.source}
                </p>
              </div>
              <div class="flex items-center gap-1 flex-shrink-0">
                <span
                  :for={right <- perm.access_rights}
                  class="font-mono text-[0.6rem] px-1.5 py-0.5 rounded zaq-bg-accent-soft zaq-text-accent border border-[var(--zaq-color-accent)]"
                >
                  {right}
                </span>
              </div>
            </div>
          </div>
        </div>
        <%!-- Channels section --%>
        <div class="px-6 py-4">
          <div class="flex items-center justify-between mb-3">
            <h4 class="font-mono text-[0.72rem] uppercase tracking-wider text-black/35">Channels</h4>
            <button
              id="add-channel-button"
              phx-click="open_modal"
              phx-value-action="new"
              phx-value-entity="channel"
              phx-value-parent_id={@selected_person.id}
              class="font-mono text-[0.68rem] px-2.5 py-1 rounded-lg border border-[var(--zaq-color-accent)] zaq-text-accent hover:bg-[var(--zaq-color-accent-soft)] transition-colors"
            >
              + Add Channel
            </button>
          </div>
          <div :if={@person_channels == []} class="py-6 text-center">
            <p class="font-mono text-[0.72rem] text-black/25">No channels yet.</p>
          </div>
          <div :if={@person_channels != []} class="space-y-2">
            <div
              :for={{channel, idx} <- Enum.with_index(@person_channels)}
              class="flex items-center gap-3 px-3 py-2.5 rounded-lg bg-black/[0.02] border border-black/6"
            >
              <span class="font-mono text-[0.65rem] font-semibold px-2 py-0.5 rounded zaq-bg-ink-soft zaq-text-ink-soft flex-shrink-0">
                {channel.platform}
              </span>
              <div class="flex-1 min-w-0">
                <p class="font-mono text-[0.78rem] text-black/70 truncate">
                  {channel.channel_identifier}
                </p>
                <p
                  :if={channel.display_name || channel.username}
                  class="font-mono text-[0.65rem] text-black/40 truncate"
                >
                  {channel.display_name || channel.username}
                </p>
                <p
                  :if={channel.dm_channel_id}
                  class="font-mono text-[0.62rem] text-black/30 truncate mt-0.5"
                >
                  dm: {channel.dm_channel_id}
                </p>
                <p
                  :if={channel.last_interaction_at}
                  class="font-mono text-[0.62rem] text-black/30 mt-0.5"
                >
                  last seen {channel.last_interaction_at
                  |> Timezone.shift()
                  |> Calendar.strftime("%Y-%m-%d %H:%M")}
                </p>
                <div
                  :for={
                    routing <- PersonRouting.person_channel_routing_configs(channel, @routing_targets)
                  }
                  class="mt-2 rounded-lg border border-black/6 bg-white px-2.5 py-2"
                >
                  <p class="font-mono text-[0.62rem] text-black/45 truncate">
                    {routing.config.name} · provider route: {PersonRouting.routing_choice_label(
                      PersonRouting.cached_value(@routing_values, routing.config.id),
                      @agent_options
                    )}
                  </p>
                  <p
                    :for={retrieval_channel <- routing.retrieval_channels}
                    class="font-mono text-[0.6rem] text-black/35 truncate mt-1"
                  >
                    #{retrieval_channel.channel_name}: {PersonRouting.routing_choice_label(
                      PersonRouting.cached_value(
                        @routing_values,
                        routing.config.id,
                        retrieval_channel.id
                      ),
                      @agent_options
                    )}
                  </p>
                  <p
                    :for={topic <- routing.topics}
                    class="font-mono text-[0.6rem] text-black/35 truncate mt-1"
                  >
                    topic {topic}: {PersonRouting.routing_choice_label(
                      PersonRouting.cached_value(@routing_values, routing.config.id, nil, topic),
                      @agent_options
                    )}
                  </p>
                </div>
              </div>
              <span
                :if={idx == 0}
                class="font-mono text-[0.62rem] px-1.5 py-0.5 rounded bg-amber-100 text-amber-600 border border-amber-200 flex-shrink-0"
              >
                primary
              </span>
              <div class="flex items-center gap-1 flex-shrink-0">
                <button
                  :if={idx > 0}
                  phx-click="move_channel_up"
                  phx-value-channel_id={channel.id}
                  class="w-6 h-6 rounded flex items-center justify-center text-black/30 hover:text-black/60 hover:bg-black/8 transition-colors"
                  title="Move up"
                >
                  <svg
                    class="w-3 h-3"
                    fill="none"
                    stroke="currentColor"
                    stroke-width="2.5"
                    viewBox="0 0 24 24"
                  >
                    <path stroke-linecap="round" stroke-linejoin="round" d="M5 15l7-7 7 7" />
                  </svg>
                </button>
                <button
                  :if={idx < length(@person_channels) - 1}
                  phx-click="move_channel_down"
                  phx-value-channel_id={channel.id}
                  class="w-6 h-6 rounded flex items-center justify-center text-black/30 hover:text-black/60 hover:bg-black/8 transition-colors"
                  title="Move down"
                >
                  <svg
                    class="w-3 h-3"
                    fill="none"
                    stroke="currentColor"
                    stroke-width="2.5"
                    viewBox="0 0 24 24"
                  >
                    <path stroke-linecap="round" stroke-linejoin="round" d="M19 9l-7 7-7-7" />
                  </svg>
                </button>
                <button
                  phx-click="open_modal"
                  phx-value-action="edit"
                  phx-value-entity="channel"
                  phx-value-id={channel.id}
                  class="w-6 h-6 rounded flex items-center justify-center text-black/30 hover:text-black/60 hover:bg-black/8 transition-colors"
                  title="Edit"
                >
                  <svg
                    class="w-3 h-3"
                    fill="none"
                    stroke="currentColor"
                    stroke-width="2"
                    viewBox="0 0 24 24"
                  >
                    <path d="M11 5H6a2 2 0 00-2 2v11a2 2 0 002 2h11a2 2 0 002-2v-5m-1.414-9.414a2 2 0 112.828 2.828L11.828 15H9v-2.828l8.586-8.586z" />
                  </svg>
                </button>
                <button
                  phx-click="confirm_delete"
                  phx-value-entity="channel"
                  phx-value-id={channel.id}
                  class="w-6 h-6 rounded flex items-center justify-center text-red-300 hover:text-red-500 hover:bg-red-50 transition-colors"
                  title="Delete"
                >
                  <svg
                    class="w-3 h-3"
                    fill="none"
                    stroke="currentColor"
                    stroke-width="2"
                    viewBox="0 0 24 24"
                  >
                    <polyline points="3 6 5 6 21 6" /><path d="M19 6l-1 14a2 2 0 01-2 2H8a2 2 0 01-2-2L5 6" /><path d="M10 11v6m4-6v6" /><path d="M9 6V4h6v2" />
                  </svg>
                </button>
              </div>
            </div>
          </div>
        </div>
      </div>
    </div>
    """
  end

  defp people_modal(assigns) do
    ~H"""
    <div
      id="people-modal-overlay"
      class="fixed inset-0 z-50 flex items-center justify-center bg-black/30 backdrop-blur-sm"
    >
      <div class="bg-white rounded-2xl shadow-2xl border border-black/10 w-full max-w-md mx-4">
        <div class="flex items-center justify-between px-6 py-4 border-b border-black/8">
          <h3 class="font-mono text-sm font-bold zaq-text-ink">
            {case {@modal, @modal_entity} do
              {:new, :person} -> "New Person"
              {:edit, :person} -> "Edit Person"
              {:new, :channel} -> "Add Channel"
              {:edit, :channel} -> "Edit Channel"
              {:new, :team} -> "New Team"
              {:edit, :team} -> "Edit Team"
              {:merge, :merge} -> "Merge Persons"
              _ -> ""
            end}
          </h3>
          <button
            phx-click="close_modal"
            class="w-7 h-7 rounded-lg border border-black/15 text-black/40 hover:bg-black/5 flex items-center justify-center transition-colors"
          >
            <svg
              class="w-3.5 h-3.5"
              fill="none"
              stroke="currentColor"
              stroke-width="2.5"
              viewBox="0 0 24 24"
            >
              <path stroke-linecap="round" stroke-linejoin="round" d="M6 18L18 6M6 6l12 12" />
            </svg>
          </button>
        </div>
        <.person_form
          :if={@modal_entity == :person}
          modal={@modal}
          modal_changeset={@modal_changeset}
          agent_options={@agent_options}
          routing_values={@modal_routing_values}
        />
        <.channel_form
          :if={@modal_entity == :channel}
          modal_changeset={@modal_changeset}
          selected_person={@selected_person}
          agent_options={@agent_options}
          routing_targets={@routing_targets}
          routing_values={@routing_values}
        />
        <.merge_form
          :if={@modal == :merge}
          merge_survivor={@merge_survivor}
          merge_loser={@merge_loser}
          merge_search={@merge_search}
          merge_candidates={@merge_candidates}
        />
        <.team_form :if={@modal_entity == :team} modal_changeset={@modal_changeset} />
      </div>
    </div>
    """
  end

  defp person_form(assigns) do
    ~H"""
    <div class="px-6 py-5">
      <.form
        id="person-modal-form"
        for={@modal_changeset}
        phx-change="validate"
        phx-submit="save"
        class="space-y-4"
      >
        <div>
          <label class="block font-mono text-[0.7rem] text-black/50 mb-1.5">Full Name *</label>
          <input
            type="text"
            name="person[full_name]"
            value={Ecto.Changeset.get_field(@modal_changeset, :full_name)}
            phx-debounce="300"
            class="w-full font-mono text-black text-sm px-3 py-2 rounded-lg border border-black/15 bg-black/[0.02] focus:outline-none focus:ring-2 focus:ring-[var(--zaq-color-accent-border)]"
            placeholder="Jane Smith"
          />
          <p
            :if={@modal_changeset.errors[:full_name]}
            class="font-mono text-[0.68rem] text-red-500 mt-1"
          >
            {translate_error(@modal_changeset.errors[:full_name])}
          </p>
        </div>
        <div>
          <label class="block font-mono text-[0.7rem] text-black/50 mb-1.5">Email</label>
          <input
            type="email"
            name="person[email]"
            value={Ecto.Changeset.get_field(@modal_changeset, :email)}
            phx-debounce="300"
            class="w-full font-mono text-black text-sm px-3 py-2 rounded-lg border border-black/15 bg-black/[0.02] focus:outline-none focus:ring-2 focus:ring-[var(--zaq-color-accent-border)]"
            placeholder="jane@example.com"
          />
          <p :if={@modal_changeset.errors[:email]} class="font-mono text-[0.68rem] text-red-500 mt-1">
            {translate_error(@modal_changeset.errors[:email])}
          </p>
        </div>
        <div>
          <label class="block font-mono text-[0.7rem] text-black/50 mb-1.5">Phone</label>
          <input
            type="tel"
            name="person[phone]"
            value={Ecto.Changeset.get_field(@modal_changeset, :phone)}
            phx-debounce="300"
            class="w-full font-mono text-black text-sm px-3 py-2 rounded-lg border border-black/15 bg-black/[0.02] focus:outline-none focus:ring-2 focus:ring-[var(--zaq-color-accent-border)]"
            placeholder="+1 555 000 0000"
          />
        </div>
        <div>
          <label class="block font-mono text-[0.7rem] text-black/50 mb-1.5">Role</label>
          <input
            type="text"
            name="person[role]"
            value={Ecto.Changeset.get_field(@modal_changeset, :role)}
            phx-debounce="300"
            class="w-full font-mono text-black text-sm px-3 py-2 rounded-lg border border-black/15 bg-black/[0.02] focus:outline-none focus:ring-2 focus:ring-[var(--zaq-color-accent-border)]"
            placeholder="Senior Engineer"
          />
        </div>
        <div>
          <label class="block font-mono text-[0.7rem] text-black/50 mb-1.5">Status</label>
          <select
            name="person[status]"
            class="w-full font-mono text-black text-sm px-3 py-2 rounded-lg border border-black/15 bg-black/[0.02] focus:outline-none focus:ring-2 focus:ring-[var(--zaq-color-accent-border)]"
          >
            <option
              value="active"
              selected={Ecto.Changeset.get_field(@modal_changeset, :status) == "active"}
            >
              active
            </option>
            <option
              value="inactive"
              selected={Ecto.Changeset.get_field(@modal_changeset, :status) == "inactive"}
            >
              inactive
            </option>
          </select>
        </div>
        <div :if={@modal == :edit}>
          <label class="block font-mono text-[0.7rem] text-black/50 mb-1.5">
            Incoming routing
          </label>
          <select
            id="person-global-routing-select"
            name="person[routing_agent_id]"
            class="w-full font-mono text-black text-sm px-3 py-2 rounded-lg border border-black/15 bg-black/[0.02] focus:outline-none focus:ring-2 focus:ring-[var(--zaq-color-accent-border)]"
          >
            <option
              :for={{label, value} <- PersonRouting.routing_select_options(@agent_options)}
              value={value}
              selected={PersonRouting.cached_value(@routing_values) == to_string(value)}
            >
              {label}
            </option>
          </select>
          <p class="font-mono text-[0.65rem] text-black/35 mt-1">
            Overrides the default incoming-message route for this person.
          </p>
        </div>
        <div class="flex justify-end gap-2 pt-2">
          <button
            type="button"
            phx-click="close_modal"
            class="font-mono text-[0.75rem] px-4 py-2 rounded-lg border border-black/15 text-black/60 hover:bg-black/5 transition-colors"
          >
            Cancel
          </button>
          <button
            id="save-person-button"
            type="submit"
            class="font-mono text-[0.75rem] font-bold px-4 py-2 rounded-lg bg-[var(--zaq-color-accent)] text-white hover:bg-[var(--zaq-color-accent-hover)] transition-colors"
          >
            Save
          </button>
        </div>
      </.form>
    </div>
    """
  end

  defp channel_form(%{modal_changeset: changeset} = assigns) do
    current = Ecto.Changeset.get_field(changeset, :platform)

    platform_options =
      PersonChannel.supported_platforms()
      |> Enum.map_join(fn p ->
        selected = if current == p, do: ~s( selected="selected"), else: ""
        ~s(<option value="#{p}"#{selected}>#{ChannelProvider.label(p)}</option>)
      end)
      |> Phoenix.HTML.raw()

    assigns = assign(assigns, :platform_options, platform_options)

    config_id = Ecto.Changeset.get_field(changeset, :channel_config_id)
    connectors = PersonRouting.routing_configs_for_platform(current, assigns.routing_targets)

    assigns =
      assigns
      |> assign(:connectors, connectors)
      |> assign(
        :routing_configs,
        Enum.filter(connectors, &(&1.config.id == config_id and &1.incoming?))
      )

    ~H"""
    <div class="px-6 py-5">
      <.form
        id="channel-modal-form"
        for={@modal_changeset}
        phx-change="validate"
        phx-submit="save"
        class="space-y-4"
      >
        <div class="zaq-field">
          <label for="person-channel-connector" class="zaq-field-label">Connector *</label>
          <input
            :if={not is_nil(@modal_changeset.data.id)}
            type="hidden"
            name="channel[channel_config_id]"
            value={@modal_changeset.data.channel_config_id}
          />
          <select
            id="person-channel-connector"
            name="channel[channel_config_id]"
            class="zaq-control-select"
            disabled={not is_nil(@modal_changeset.data.id)}
          >
            <option value="">Select connector…</option>
            <option
              :for={target <- @connectors}
              value={target.config.id}
              selected={
                Ecto.Changeset.get_field(@modal_changeset, :channel_config_id) == target.config.id
              }
            >
              {target.config.name}{if target.config.enabled, do: "", else: " (disabled)"}
            </option>
          </select>
          <p
            :for={
              {message, options} <- Keyword.get_values(@modal_changeset.errors, :channel_config_id)
            }
            class="zaq-field-error"
          >
            {translate_error({message, options})}
          </p>
        </div>
        <div>
          <label class="block font-mono text-[0.7rem] text-black/50 mb-1.5">Platform *</label>
          <select
            name="channel[platform]"
            class="w-full font-mono text-black text-sm px-3 py-2 rounded-lg border border-black/15 bg-black/[0.02] focus:outline-none focus:ring-2 focus:ring-[var(--zaq-color-accent-border)]"
          >
            <option value="">Select platform…</option>
            {@platform_options}
          </select>
          <p
            :if={@modal_changeset.errors[:platform]}
            class="font-mono text-[0.68rem] text-red-500 mt-1"
          >
            {translate_error(@modal_changeset.errors[:platform])}
          </p>
        </div>
        <div>
          <label class="block font-mono text-[0.7rem] text-black/50 mb-1.5">
            Channel Identifier *
          </label>
          <input
            type="text"
            name="channel[channel_identifier]"
            value={Ecto.Changeset.get_field(@modal_changeset, :channel_identifier)}
            phx-debounce="300"
            class="w-full font-mono text-black text-sm px-3 py-2 rounded-lg border border-black/15 bg-black/[0.02] focus:outline-none focus:ring-2 focus:ring-[var(--zaq-color-accent-border)]"
            placeholder="@jane or jane@example.com"
          />
          <p
            :if={@modal_changeset.errors[:channel_identifier]}
            class="font-mono text-[0.68rem] text-red-500 mt-1"
          >
            {translate_error(@modal_changeset.errors[:channel_identifier])}
          </p>
        </div>
        <div :if={Ecto.Changeset.get_field(@modal_changeset, :platform) == "mattermost"}>
          <label class="block font-mono text-[0.7rem] text-black/50 mb-1.5">DM Channel ID</label>
          <input
            type="text"
            name="channel[dm_channel_id]"
            value={Ecto.Changeset.get_field(@modal_changeset, :dm_channel_id)}
            phx-debounce="300"
            class="w-full font-mono text-black text-sm px-3 py-2 rounded-lg border border-black/15 bg-black/[0.02] focus:outline-none focus:ring-2 focus:ring-[var(--zaq-color-accent-border)]"
            placeholder="Mattermost DM channel ID"
          />
        </div>
        <div
          :if={@selected_person && @routing_configs != []}
          class="space-y-3 rounded-xl border border-black/8 bg-black/[0.015] px-3 py-3"
        >
          <div>
            <p class="font-mono text-[0.7rem] text-black/50">Incoming routing</p>
            <p class="font-mono text-[0.65rem] text-black/35 mt-0.5">
              Person-specific overrides for matching receiving configs.
            </p>
          </div>
          <div :for={routing <- @routing_configs} class="space-y-2">
            <div>
              <label class="block font-mono text-[0.65rem] text-black/45 mb-1">
                {routing.config.name}
              </label>
              <AgentRoutingOptions.rule_select
                id={"person-provider-routing-select-#{routing.config.id}"}
                form="channel"
                scope={%{channel_config_id: routing.config.id}}
                options={@agent_options}
                value={
                  PersonRouting.form_value(
                    @modal_changeset.params,
                    @routing_values,
                    routing.config.id
                  )
                }
              />
            </div>
            <div :for={retrieval_channel <- routing.retrieval_channels}>
              <label class="block font-mono text-[0.65rem] text-black/45 mb-1">
                #{retrieval_channel.channel_name}
              </label>
              <AgentRoutingOptions.rule_select
                id={"person-retrieval-routing-select-#{retrieval_channel.id}"}
                form="channel"
                scope={
                  %{channel_config_id: routing.config.id, retrieval_channel_id: retrieval_channel.id}
                }
                options={@agent_options}
                value={
                  PersonRouting.form_value(
                    @modal_changeset.params,
                    @routing_values,
                    routing.config.id,
                    retrieval_channel.id
                  )
                }
              />
            </div>
            <div :for={topic <- routing.topics}>
              <label class="block font-mono text-[0.65rem] text-black/45 mb-1">
                topic {topic}
              </label>
              <AgentRoutingOptions.rule_select
                id={"person-topic-routing-select-#{routing.config.id}-#{Base.url_encode64(topic, padding: false)}"}
                form="channel"
                scope={%{channel_config_id: routing.config.id, topic_id: topic}}
                options={@agent_options}
                value={
                  PersonRouting.form_value(
                    @modal_changeset.params,
                    @routing_values,
                    routing.config.id,
                    nil,
                    topic
                  )
                }
              />
            </div>
          </div>
        </div>
        <div class="flex justify-end gap-2 pt-2">
          <button
            type="button"
            phx-click="close_modal"
            class="font-mono text-[0.75rem] px-4 py-2 rounded-lg border border-black/15 text-black/60 hover:bg-black/5 transition-colors"
          >
            Cancel
          </button>
          <button
            id="save-channel-button"
            type="submit"
            class="font-mono text-[0.75rem] font-bold px-4 py-2 rounded-lg bg-[var(--zaq-color-accent)] text-white hover:bg-[var(--zaq-color-accent-hover)] transition-colors"
          >
            Save
          </button>
        </div>
      </.form>
    </div>
    """
  end

  defp merge_form(assigns) do
    ~H"""
    <div class="px-6 py-5 space-y-4">
      <%!-- Survivor row --%>
      <div>
        <p class="font-mono text-[0.62rem] text-black/35 uppercase tracking-wider mb-1">
          Survivor (kept)
        </p>
        <div
          :if={@merge_survivor}
          class="flex items-center gap-2 px-3 py-2 rounded-lg bg-emerald-50 border border-emerald-200"
        >
          <div class="w-7 h-7 rounded bg-emerald-100 grid place-items-center font-mono text-xs font-bold text-emerald-700 flex-shrink-0">
            {String.first(@merge_survivor.full_name) |> String.upcase()}
          </div>
          <div class="min-w-0 flex-1">
            <p class="font-mono text-[0.78rem] font-semibold text-emerald-800 truncate">
              {@merge_survivor.full_name}
            </p>
            <p :if={@merge_survivor.email} class="font-mono text-[0.65rem] text-emerald-600 truncate">
              {@merge_survivor.email}
            </p>
          </div>
          <button
            :if={@merge_loser == nil}
            phx-click="select_merge_survivor"
            phx-value-id=""
            class="font-mono text-[0.62rem] text-emerald-500 hover:text-emerald-700 transition-colors"
          >
            change
          </button>
        </div>
        <div :if={@merge_survivor == nil}>
          <form id="merge-survivor-search-form" phx-change="merge_search">
            <input
              type="text"
              name="merge_search"
              value={@merge_search}
              class="w-full font-mono text-black text-sm px-3 py-2 rounded-lg border border-black/15 bg-black/[0.02] focus:outline-none focus:ring-2 focus:ring-[var(--zaq-color-accent-border)]"
              placeholder="Search person to keep…"
              autocomplete="off"
            />
          </form>
          <div
            :if={@merge_candidates != []}
            class="mt-1 rounded-lg border border-black/10 overflow-hidden divide-y divide-black/6"
          >
            <button
              :for={candidate <- @merge_candidates}
              phx-click="select_merge_survivor"
              phx-value-id={candidate.id}
              class="w-full flex items-center gap-2 px-3 py-2.5 hover:bg-black/[0.03] text-left transition-colors"
            >
              <div class="w-6 h-6 rounded zaq-bg-ink-soft grid place-items-center font-mono text-xs font-bold zaq-text-ink-soft flex-shrink-0">
                {String.first(candidate.full_name) |> String.upcase()}
              </div>
              <div class="min-w-0">
                <p class="font-mono text-[0.75rem] font-semibold zaq-text-ink truncate">
                  {candidate.full_name}
                </p>
                <p :if={candidate.email} class="font-mono text-[0.65rem] text-black/40 truncate">
                  {candidate.email}
                </p>
              </div>
            </button>
          </div>
        </div>
      </div>
      <%!-- Loser row --%>
      <div>
        <p class="font-mono text-[0.62rem] text-black/35 uppercase tracking-wider mb-1">
          Delete (loser — channels moved to survivor)
        </p>
        <div
          :if={@merge_loser}
          class="flex items-center gap-2 px-3 py-2 rounded-lg bg-red-50 border border-red-200"
        >
          <div class="w-7 h-7 rounded bg-red-100 grid place-items-center font-mono text-xs font-bold text-red-700 flex-shrink-0">
            {String.first(@merge_loser.full_name) |> String.upcase()}
          </div>
          <div class="min-w-0 flex-1">
            <p class="font-mono text-[0.78rem] font-semibold text-red-800 truncate">
              {@merge_loser.full_name}
            </p>
            <p :if={@merge_loser.email} class="font-mono text-[0.65rem] text-red-600 truncate">
              {@merge_loser.email}
            </p>
          </div>
          <button
            :if={@merge_survivor == nil}
            phx-click="select_merge_loser"
            phx-value-id=""
            class="font-mono text-[0.62rem] text-red-400 hover:text-red-600 transition-colors"
          >
            change
          </button>
        </div>
        <div :if={@merge_loser == nil}>
          <form id="merge-loser-search-form" phx-change="merge_search">
            <input
              type="text"
              name="merge_search"
              value={@merge_search}
              class="w-full font-mono text-black text-sm px-3 py-2 rounded-lg border border-black/15 bg-black/[0.02] focus:outline-none focus:ring-2 focus:ring-[var(--zaq-color-accent-border)]"
              placeholder="Search person to delete…"
              autocomplete="off"
            />
          </form>
          <div
            :if={@merge_candidates != []}
            class="mt-1 rounded-lg border border-black/10 overflow-hidden divide-y divide-black/6"
          >
            <button
              :for={candidate <- @merge_candidates}
              phx-click="select_merge_loser"
              phx-value-id={candidate.id}
              class="w-full flex items-center gap-2 px-3 py-2.5 hover:bg-black/[0.03] text-left transition-colors"
            >
              <div class="w-6 h-6 rounded zaq-bg-ink-soft grid place-items-center font-mono text-xs font-bold zaq-text-ink-soft flex-shrink-0">
                {String.first(candidate.full_name) |> String.upcase()}
              </div>
              <div class="min-w-0">
                <p class="font-mono text-[0.75rem] font-semibold zaq-text-ink truncate">
                  {candidate.full_name}
                </p>
                <p :if={candidate.email} class="font-mono text-[0.65rem] text-black/40 truncate">
                  {candidate.email}
                </p>
              </div>
            </button>
          </div>
        </div>
      </div>
      <%!-- Preview --%>
      <div
        :if={@merge_survivor && @merge_loser}
        class="px-3 py-2.5 rounded-lg bg-black/[0.02] border border-black/8"
      >
        <p class="font-mono text-[0.65rem] text-black/50">
          {length(@merge_loser.channels)} channel(s) from
          <span class="font-semibold text-black/70">{@merge_loser.full_name}</span>
          will move to <span class="font-semibold text-black/70">{@merge_survivor.full_name}</span>.
          Any missing name/email/phone will be copied. The duplicate will be permanently deleted.
        </p>
      </div>
      <div class="flex justify-end gap-2 pt-1">
        <button
          type="button"
          phx-click="close_modal"
          class="font-mono text-[0.75rem] px-4 py-2 rounded-lg border border-black/15 text-black/60 hover:bg-black/5 transition-colors"
        >
          Cancel
        </button>
        <button
          :if={@merge_survivor && @merge_loser}
          phx-click="confirm_merge"
          class="font-mono text-[0.75rem] font-bold px-4 py-2 rounded-lg bg-red-500 text-white hover:bg-red-600 transition-colors"
        >
          Confirm Merge
        </button>
      </div>
    </div>
    """
  end

  defp team_form(assigns) do
    ~H"""
    <div class="px-6 py-5">
      <.form
        id="team-modal-form"
        for={@modal_changeset}
        phx-change="validate"
        phx-submit="save"
        class="space-y-4"
      >
        <div>
          <label class="block font-mono text-[0.7rem] text-black/50 mb-1.5">Name *</label>
          <input
            type="text"
            name="team[name]"
            value={Ecto.Changeset.get_field(@modal_changeset, :name)}
            phx-debounce="300"
            class="w-full font-mono text-black text-sm px-3 py-2 rounded-lg border border-black/15 bg-black/[0.02] focus:outline-none focus:ring-2 focus:ring-[var(--zaq-color-accent-border)]"
            placeholder="Engineering"
          />
          <p :if={@modal_changeset.errors[:name]} class="font-mono text-[0.68rem] text-red-500 mt-1">
            {translate_error(@modal_changeset.errors[:name])}
          </p>
        </div>
        <div>
          <label class="block font-mono text-[0.7rem] text-black/50 mb-1.5">Description</label>
          <textarea
            name="team[description]"
            phx-debounce="300"
            rows="3"
            class="w-full font-mono text-black text-sm px-3 py-2 rounded-lg border border-black/15 bg-black/[0.02] focus:outline-none focus:ring-2 focus:ring-[var(--zaq-color-accent-border)] resize-none"
            placeholder="Optional description…"
          >{Ecto.Changeset.get_field(@modal_changeset, :description)}</textarea>
        </div>
        <div class="flex justify-end gap-2 pt-2">
          <button
            type="button"
            phx-click="close_modal"
            class="font-mono text-[0.75rem] px-4 py-2 rounded-lg border border-black/15 text-black/60 hover:bg-black/5 transition-colors"
          >
            Cancel
          </button>
          <button
            id="save-team-button"
            type="submit"
            class="font-mono text-[0.75rem] font-bold px-4 py-2 rounded-lg bg-[var(--zaq-color-accent)] text-white hover:bg-[var(--zaq-color-accent-hover)] transition-colors"
          >
            Save
          </button>
        </div>
      </.form>
    </div>
    """
  end
end
