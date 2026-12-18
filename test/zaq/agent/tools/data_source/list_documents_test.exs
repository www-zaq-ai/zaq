defmodule Zaq.Agent.Tools.DataSource.ListDocumentsTest do
  use Zaq.DataCase, async: true

  alias Zaq.Agent.Tools.DataSource.ListDocuments
  alias Zaq.Contracts.{Record, RecordPage}
  alias Zaq.Contracts.Record.Provenance

  test "returns signed records, count and the connector's pagination and stats" do
    {:ok, record} = Provenance.seal(%Record{id: "d1", kind: :file})
    page = %RecordPage{resource_type: :item, records: [record], stats: %{scanned: 2, returned: 1}}
    stub_listing({:ok, page})

    assert {:ok, %{records: [^record], count: 1, stats: %{scanned: 2, returned: 1}}} =
             browse(%{provider: "google_drive", config_id: "9"})

    assert_received {:browse, %{"config_id" => "9", "filters" => %{"parent" => "root"}}, nil, nil}
  end

  test "continues a scoped folder even when the previous page had no visible records" do
    page = %RecordPage{
      resource_type: :item,
      records: [],
      pagination: %{cursor: "next", has_more?: true, page_size: 10}
    }

    stub_listing({:ok, page})
    actor = %{person_id: nil, provider: "bo"}

    params = %{
      provider: "google_drive",
      config_id: 9,
      scope_id: "9",
      parent_id: "opaque-folder",
      page_size: 10,
      page_token: "previous",
      include_permissions: false
    }

    assert {:ok, %{records: [], count: 0, pagination: %{cursor: "next", has_more?: true}}} =
             browse(params, %{actor: actor})

    assert_received {:browse,
                     %{
                       "config_id" => 9,
                       "filters" => %{"parent" => "opaque-folder", "include_shared" => false},
                       "page_size" => 10,
                       "page_token" => "previous",
                       "include_permissions" => false
                     }, ^actor, nil}
  end

  test "an explicit folder without a scope does not require scope discovery" do
    stub_listing({:ok, %RecordPage{resource_type: :item, records: []}})

    assert {:ok, _} =
             browse(%{
               provider: "google_drive",
               parent_id: "configured-root",
               include_shared: true
             })

    assert_received {:browse,
                     %{"filters" => %{"parent" => "configured-root", "include_shared" => true}},
                     nil, nil}

    refute_received :scope_lookup
  end

  test "rejects legacy identifiers and unknown scopes before listing" do
    stub_listing(:unexpected)

    for params <- [%{path: "/name"}, %{root_selector: "root"}, %{scope_id: "unknown"}] do
      assert {:error, _} = browse(Map.put(params, :provider, "google_drive"))
    end

    refute_received {:browse, _, _, _}
  end

  test "passes an opaque empty cursor through unchanged when a connector uses one" do
    stub_listing(
      {:ok,
       %RecordPage{resource_type: :item, records: [], pagination: %{cursor: "", has_more?: true}}}
    )

    assert {:ok, %{pagination: %{cursor: "", has_more?: true}}} =
             browse(%{provider: "google_drive", parent_id: "folder", page_token: ""})

    assert_received {:browse, %{"page_token" => ""}, nil, nil}
  end

  test "rejects malformed or unsigned pages" do
    for page <- [
          %{status: "ok"},
          %RecordPage{resource_type: :item, records: [%Record{id: "unsigned", kind: :file}]},
          %RecordPage{resource_type: :item, records: [], pagination: %{cursor: "missing-flag"}}
        ] do
      stub_listing({:ok, page})
      assert {:error, _} = browse(%{provider: "google_drive"})
    end
  end

  test "reports provider errors and unexpected responses" do
    stub_listing({:error, :unauthorized})
    assert {:error, %{message: ":unauthorized"}} = browse(%{provider: "google_drive"})

    stub_listing(:timeout)

    assert {:error, %{message: "Unexpected document listing response"}} =
             browse(%{provider: "google_drive"})
  end

  defp browse(params, context \\ %{}) do
    Jido.Exec.run(ListDocuments, params, Map.put(context, :node_router, Zaq.NodeRouterMock),
      timeout: 0,
      max_retries: 0
    )
  end

  defp stub_listing(response) do
    stub(Zaq.NodeRouterMock, :dispatch, fn event ->
      case event.opts[:action] do
        :data_source_list_source_scopes ->
          send(self(), :scope_lookup)
          %{event | response: {:ok, [%{scope_id: "9", filters: %{"parent" => "root"}}]}}

        :data_source_list_files ->
          send(
            self(),
            {:browse, event.request.params, event.actor, event.opts[:skip_permissions]}
          )

          %{event | response: response}
      end
    end)
  end
end
