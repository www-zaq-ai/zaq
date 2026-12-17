defmodule ZaqWeb.Live.BO.DataSourceEventsTest do
  use ExUnit.Case, async: true

  import Mox

  alias Zaq.Agent.Api
  alias Zaq.Contracts.RecordPage
  alias Zaq.Event
  alias ZaqWeb.Live.BO.DataSourceEvents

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

  test "BO listing reaches the Agent role before Channels authorizes the page" do
    user = %{id: 1, person_id: 2, role: %{name: "super_admin"}}

    stub(Zaq.NodeRouterMock, :dispatch, fn
      %Event{next_hop: %{destination: :agent}, request: request} = event ->
        assert event.opts[:action] == :list_documents
        assert event.opts[:confidential]
        assert request == %{provider: "disk", parent_id: "folder"}
        Api.handle_event(event, :list_documents, %{node_router: Zaq.NodeRouterMock})

      %Event{next_hop: %{destination: :channels}} = event ->
        assert event.opts[:action] == :data_source_list_files
        assert event.actor.person_id == user.person_id
        assert event.opts[:skip_permissions]
        assert event.opts[:data_source_bridge_module] == StubBridge

        assert event.request == %{
                 provider: "disk",
                 params: %{"filters" => %{"include_shared" => false, "parent" => "folder"}}
               }

        %{event | response: {:ok, %RecordPage{resource_type: :item, records: []}}}
    end)

    assert {:ok, %{count: 0, records: []}} =
             DataSourceEvents.list_documents(%{provider: "disk", parent_id: "folder"}, user,
               node_router: Zaq.NodeRouterMock,
               event_opts: [data_source_bridge_module: StubBridge]
             )
  end

  test "reports an unavailable Agent role without attempting a direct Channels call" do
    expect(Zaq.NodeRouterMock, :dispatch, fn %Event{next_hop: %{destination: :agent}} = event ->
      %{event | response: {:error, {:service_unavailable, :agent}}}
    end)

    assert {:error, %{message: "{:service_unavailable, :agent}"}} =
             DataSourceEvents.list_documents(%{provider: "disk"}, nil,
               node_router: Zaq.NodeRouterMock
             )
  end

  test "a create request cannot supply its own BO identity" do
    event =
      Event.new(%{provider: "disk", name: "Folder", user_id: 42, skip_permissions: true}, :agent,
        opts: [action: :create_document, confidential: true]
      )

    assert %Event{response: {:error, :unauthorized}} =
             Api.handle_event(event, :create_document, %{node_router: Zaq.NodeRouterMock})
  end
end
