defmodule ZaqWeb.Live.BO.DataSourceEventsTest do
  use ExUnit.Case, async: true

  alias Zaq.NodeRouter
  alias ZaqWeb.Live.BO.DataSourceEvents

  test "builds dedicated Agent listing events using trusted BO identity" do
    params = %{provider: "disk", path: "/", include_permissions: false}

    for {user, person_id, bypass} <- [
          {nil, nil, false},
          {%{person_id: 2, role: %{name: "staff"}}, 2, false},
          {%{person_id: 3, role: %{name: "super_admin"}}, 3, true}
        ] do
      event = DataSourceEvents.build_list_documents(params, user)

      assert event.next_hop.destination == :agent
      assert event.opts[:action] == :list_data_source_documents
      assert event.request == params
      assert event.actor.person_id == person_id
      assert Keyword.get(event.opts, :skip_permissions, false) == bypass
    end
  end

  test "listing reports an unavailable Agent role" do
    event = DataSourceEvents.build_list_documents(%{provider: "disk", path: "/"}, nil)

    assert NodeRouter.dispatch(event, %{
             node_list_fn: fn -> [] end,
             whereis_fn: fn _ -> nil end
           }).response == {:error, {:service_unavailable, :agent}}
  end

  test "builds a dedicated update event with trusted actor and reports an unavailable role" do
    params = %{changes: %{path: "/"}}

    event =
      DataSourceEvents.build_update_document(params, %{person_id: 3, role: %{name: "super_admin"}})

    assert event.request == params
    assert event.actor.person_id == 3
    assert event.opts[:skip_permissions]
    assert event.opts[:action] == :update_data_source_document
    assert event.next_hop.destination == :agent

    assert NodeRouter.dispatch(event, %{node_list_fn: fn -> [] end, whereis_fn: fn _ -> nil end}).response ==
             {:error, {:service_unavailable, :agent}}
  end

  test "builds data-source channel event with a regular BO actor" do
    user = %{id: 1, person_id: 2, username: "regular"}

    event =
      DataSourceEvents.build(
        :data_source_list_files,
        %{provider: :google_drive, params: %{}},
        user,
        event_opts: [data_source_bridge_module: StubBridge]
      )

    assert event.next_hop.destination == :channels
    assert event.opts[:action] == :data_source_list_files
    assert event.opts[:data_source_bridge_module] == StubBridge
    refute Keyword.has_key?(event.opts, :skip_permissions)
    assert event.actor.person_id == 2
    assert event.actor.provider == "bo"
    assert event.actor.skip_permissions == false
  end

  test "projects super-admin bypass into trusted event options" do
    user = %{id: 1, person_id: 2, username: "root", role: %{name: "super_admin"}}

    event =
      DataSourceEvents.build(
        :data_source_list_files,
        %{provider: :google_drive, params: %{}},
        user
      )

    assert event.opts[:skip_permissions] == true
    assert event.actor.skip_permissions == true
  end
end
