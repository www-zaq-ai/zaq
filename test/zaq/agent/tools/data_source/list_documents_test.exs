defmodule Zaq.Agent.Tools.DataSource.ListDocumentsTest do
  use Zaq.DataCase, async: true

  alias Zaq.Agent.Tools.DataSource.ListDocuments
  alias Zaq.Contracts.RecordPage
  alias Zaq.Event

  defmodule BrowseRouter do
    def dispatch(%Event{opts: opts} = event) do
      case opts[:action] do
        :data_source_list_source_scopes ->
          %{event | response: {:ok, [%{scope_id: "9", filters: %{"parent" => "root"}}]}}

        :data_source_list_files ->
          send(self(), {:browse, event.request.params, event.actor, opts[:skip_permissions]})

          page = %RecordPage{
            resource_type: :item,
            records: [],
            pagination: %{cursor: "next", has_more?: true, page_size: 10}
          }

          %{event | response: {:ok, page}}
      end
    end
  end

  defmodule StubNodeRouter do
    def dispatch(%Event{request: %{provider: "google_drive", params: params}, opts: opts}) do
      send(self(), {:dispatch, opts[:action], params})

      %{Event.new(%{}, :channels) | response: {:ok, %{records: [%{"id" => "d1"}]}}}
    end
  end

  defmodule StubNodeRouterOkPayload do
    def dispatch(%Event{request: %{provider: "google_drive", params: params}, opts: opts}) do
      send(self(), {:dispatch, opts[:action], params})

      %{Event.new(%{}, :channels) | response: {:ok, %{status: "ok", source: "gdrive"}}}
    end
  end

  defmodule StubNodeRouterError do
    def dispatch(%Event{request: %{provider: "google_drive", params: params}, opts: opts}) do
      send(self(), {:dispatch, opts[:action], params})

      %{Event.new(%{}, :channels) | response: {:error, :unauthorized}}
    end
  end

  defmodule StubNodeRouterTimeout do
    def dispatch(%Event{request: %{provider: "google_drive", params: params}, opts: opts}) do
      send(self(), {:dispatch, opts[:action], params})

      %{Event.new(%{}, :channels) | response: :timeout}
    end
  end

  test "dispatches datasource list_files action and adds count" do
    assert {:ok, %{records: [%{"id" => "d1"}], count: 1}} =
             ListDocuments.run(%{provider: "google_drive", path: "/docs"}, %{
               node_router: StubNodeRouter
             })

    assert_received {:dispatch, :data_source_list_files, %{"path" => "/docs"}}
  end

  test "passes config_id when present" do
    assert {:ok, _} =
             ListDocuments.run(
               %{provider: "google_drive", path: "/docs", config_id: "9"},
               %{node_router: StubNodeRouter}
             )

    assert_received {:dispatch, :data_source_list_files, %{"path" => "/docs", "config_id" => "9"}}
  end

  test "returns ok payload unchanged when records are absent" do
    result =
      ListDocuments.run(%{provider: "google_drive", path: "/docs"}, %{
        node_router: StubNodeRouterOkPayload
      })

    assert {:ok, %{status: "ok", source: "gdrive"}} = result
    refute match?({:ok, %{count: _}}, result)
  end

  test "continues a scoped folder even when the previous page had no visible records" do
    actor = %{person_id: nil, provider: "bo"}

    assert {:ok, %{records: [], count: 0, pagination: %{cursor: "next", has_more?: true}}} =
             Jido.Exec.run(
               ListDocuments,
               %{
                 provider: "google_drive",
                 config_id: 9,
                 scope_id: "9",
                 parent_id: "opaque-folder",
                 page_size: 10,
                 page_token: "previous",
                 include_permissions: false
               },
               %{node_router: BrowseRouter, actor: actor},
               timeout: 0
             )

    assert_received {:browse,
                     %{
                       "config_id" => 9,
                       "filters" => %{"parent" => "opaque-folder", "include_shared" => false},
                       "page_size" => 10,
                       "page_token" => "previous",
                       "include_permissions" => false
                     }, ^actor, nil}
  end

  test "rejects ambiguous navigation and unknown scopes before listing" do
    context = %{node_router: BrowseRouter}
    params = %{provider: "google_drive", parent_id: "folder", path: "/name"}

    assert {:error, _} = Jido.Exec.run(ListDocuments, params, context, timeout: 0)

    assert {:error, _} =
             Jido.Exec.run(
               ListDocuments,
               %{provider: "google_drive", scope_id: "unknown"},
               context,
               timeout: 0
             )

    refute_received {:browse, _, _, _}
  end

  test "formats explicit errors from the dispatcher" do
    assert {:error, message} =
             ListDocuments.run(%{provider: "google_drive", path: "/docs"}, %{
               node_router: StubNodeRouterError
             })

    assert message == "Data source document listing failed: :unauthorized"
  end

  test "formats unexpected dispatcher responses" do
    assert {:error, message} =
             ListDocuments.run(%{provider: "google_drive", path: "/docs"}, %{
               node_router: StubNodeRouterTimeout
             })

    assert message == "Unexpected data source response: :timeout"
  end
end
