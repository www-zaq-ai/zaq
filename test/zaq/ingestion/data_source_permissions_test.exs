defmodule Zaq.Ingestion.DataSourcePermissionsTest do
  use Zaq.DataCase, async: false

  alias Zaq.Contracts.{Record, RecordPage}
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Event
  alias Zaq.Ingestion
  alias Zaq.Ingestion.{Document, ExternalPermissions, SyncSourcePermissionsWorker}
  alias Zaq.Permissions
  alias Zaq.Repo

  defmodule StubNodeRouter do
    def dispatch(%Event{opts: opts} = event) do
      send(self(), {:dispatch, opts[:action], event.request, event.actor, opts})

      response =
        case opts[:action] do
          :data_source_list_files ->
            params = event.request.params
            page = {params["filters"]["parent"], params["page_token"]}
            list_children(page, opts[:skip_permissions])

          :data_source_list_permissions ->
            Process.get(
              :permission_response,
              {:ok,
               %{
                 records: [
                   %Record{
                     id: "public",
                     kind: :permission,
                     attributes: %{"type" => "public", "access_rights" => ["read"]}
                   }
                 ]
               }}
            )
            |> permission_response(event.request.params["file_id"])
        end

      %{event | response: response}
    end

    defp permission_response(responses, file) when is_map(responses),
      do: Map.fetch!(responses, file)

    defp permission_response(response, _file), do: response

    defp list_children(page, true) do
      case Map.fetch!(Process.get(:children), page) do
        %RecordPage{} = children -> {:ok, children}
        {:error, _reason} = error -> error
      end
    end

    defp list_children(_page, _skip_permissions), do: {:error, :content_listing_failed}
  end

  defmodule FailedFolderListing do
    def get_file(provider, %{"file_id" => id, "config_id" => config}, _context) do
      {:ok, record} =
        Provenance.seal(%Record{id: id, kind: :folder}, %{
          "provider" => provider,
          "config_id" => config
        })

      {:ok, %{record: record}}
    end

    def list_files(_provider, _params, _context), do: {:error, :content_listing_failed}
  end

  for provider <- ["google_drive", "another_provider"] do
    @provider provider
    test "#{provider} watched-folder updates reconcile before a content-listing failure" do
      prefix = "data_source/#{@provider}/12/"

      assert {:ok, _} =
               Ingestion.mark_watch_active(%{source: prefix <> "root", kind: :folder}, %{})

      document = indexed_public_child(prefix <> "child")
      Process.put(:children, %{{"root", nil} => child_page()})
      Process.put(:permission_response, {:ok, %{records: []}})

      {:ok, %{record: folder}} =
        FailedFolderListing.get_file(@provider, %{"file_id" => "root", "config_id" => "12"}, %{})

      assert {:ok, %{root_job_id: id}} =
               Ingestion.process_data_source_changes(
                 %{provider: @provider, config_id: "12", records: [folder]},
                 %{node_router: StubNodeRouter}
               )

      refute Permissions.can?(nil, :read, document)

      previous = Application.get_env(:zaq, :ingestion_data_source_bridge_module)
      Application.put_env(:zaq, :ingestion_data_source_bridge_module, FailedFolderListing)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:zaq, :ingestion_data_source_bridge_module, previous),
          else: Application.delete_env(:zaq, :ingestion_data_source_bridge_module)
      end)

      assert %{failure: 1} = Oban.drain_queue(queue: :ingestion)
      assert [%{"error" => error}] = Repo.get!(Oban.Job, id).errors
      assert error =~ "content_listing_failed"
    end
  end

  test "a sparse folder update uses stored folder identity without provider-specific data" do
    prefix = "data_source/another_provider/12/"

    assert {:ok, _} =
             Ingestion.mark_watch_active(%{source: prefix <> "root", kind: :folder}, %{})

    document = indexed_public_child(prefix <> "child")
    Process.put(:children, %{{"root", nil} => child_page()})
    Process.put(:permission_response, {:ok, %{records: []}})

    assert {:ok, %{root_job_id: nil}} =
             Ingestion.process_data_source_changes(
               %{
                 provider: "another_provider",
                 config_id: "12",
                 signals: [%{provider_record_id: "root", change_type: "updated"}]
               },
               %{node_router: StubNodeRouter}
             )

    refute Permissions.can?(nil, :read, document)
  end

  test "an incomplete folder listing returns an error without replacing grants" do
    assert {:ok, _} =
             Ingestion.mark_watch_active(
               %{source: "data_source/google_drive/12/root", kind: :folder},
               %{}
             )

    document = indexed_public_child("data_source/google_drive/12/child")
    repeated = %{child_page() | pagination: %{has_more?: true, cursor: "repeated"}}
    Process.put(:children, %{{"root", nil} => repeated, {"root", "repeated"} => repeated})

    {:ok, folder} =
      Provenance.seal(%Record{id: "root", kind: :folder, change_type: :updated}, %{
        "provider" => "google_drive",
        "config_id" => "12"
      })

    assert {:error, :incomplete_watch_children} =
             Ingestion.process_data_source_changes(
               %{provider: "google_drive", config_id: "12", records: [folder]},
               %{node_router: StubNodeRouter}
             )

    assert Permissions.can?(nil, :read, document)
    refute_received {:dispatch, :data_source_list_permissions, _, _, _}
  end

  test "a failed child permission read queues reconciliation without clearing current grants" do
    assert {:ok, _} =
             Ingestion.mark_watch_active(
               %{source: "data_source/google_drive/12/root", kind: :folder},
               %{}
             )

    document = indexed_public_child("data_source/google_drive/12/child")
    Process.put(:children, %{{"root", nil} => child_page()})
    Process.put(:permission_response, {:error, :unavailable})

    Oban.Testing.with_testing_mode(:manual, fn ->
      assert {:ok, %{root_job_id: nil}} =
               Ingestion.process_data_source_changes(
                 %{
                   provider: "google_drive",
                   config_id: "12",
                   signals: [%{provider_record_id: "root", change_type: "updated"}]
                 },
                 %{node_router: StubNodeRouter}
               )

      assert [_] =
               Oban.Testing.all_enqueued(
                 repo: Repo,
                 worker: SyncSourcePermissionsWorker,
                 args: %{"source" => document.source}
               )
    end)

    assert Permissions.can?(nil, :read, document)
  end

  defp indexed_public_child(source) do
    {:ok, document} =
      Document.create(%{
        source: source,
        content: "Indexed child",
        metadata: %{"provider_parent_ids" => ["root"]}
      })

    assert {:ok, _} = Permissions.grant_public(document)
    assert Permissions.can?(nil, :read, document)
    document
  end

  defp child_page do
    %RecordPage{resource_type: :file, records: [%Record{id: "child", kind: :file}]}
  end

  test "a folder-only permission change reconciles scoped indexed children and grandchildren" do
    prefix = "data_source/google_drive/12/"

    assert {:ok, _} =
             Ingestion.mark_watch_active(%{source: prefix <> "root", kind: :folder}, %{})

    for {source, parent} <- [
          {prefix <> "child", "root"},
          {prefix <> "nested", "subfolder"},
          {"data_source/google_drive/123/child", "root"}
        ] do
      {:ok, document} =
        Document.create(%{
          source: source,
          content: "indexed",
          metadata: %{"provider_parent_ids" => [parent]}
        })

      grants = [
        %Record{
          id: "inherited-public",
          kind: :permission,
          attributes: %{"type" => "public", "access_rights" => ["read"]}
        }
      ]

      assert {:ok, _} =
               ExternalPermissions.replace_from_source(document, "google_drive", "file", grants)

      assert Permissions.public?(document)
    end

    child = Document.get_by_source(prefix <> "child")
    nested = Document.get_by_source(prefix <> "nested")

    Process.put(:children, %{
      {"root", nil} => %RecordPage{
        resource_type: :file,
        records: [%Record{id: "child", kind: :file}],
        pagination: %{has_more?: true, cursor: "next-page"}
      },
      {"root", "next-page"} => %RecordPage{
        resource_type: :file,
        records: [%Record{id: "subfolder", kind: :folder}]
      },
      {"subfolder", nil} => %RecordPage{
        resource_type: :file,
        records: [%Record{id: "nested", kind: :file}]
      }
    })

    direct_grant = %Record{
      id: "direct-public",
      kind: :permission,
      attributes: %{"type" => "public", "access_rights" => ["read"]}
    }

    Process.put(:permission_response, %{
      "child" => {:ok, %{records: []}},
      "nested" => {:ok, %{records: [direct_grant]}}
    })

    assert {:ok, %{root_job_id: nil, removed: 0}} =
             Ingestion.process_data_source_changes(
               %{
                 provider: "google_drive",
                 config_id: "12",
                 signals: [
                   %{provider_record_id: "root", change_type: :permissions_changed},
                   %{provider_record_id: "root", change_type: :permissions_changed}
                 ]
               },
               %{node_router: StubNodeRouter}
             )

    for id <- ~w(child nested) do
      assert_received {:dispatch, :data_source_list_permissions,
                       %{params: %{"file_id" => ^id, "config_id" => "12"}}, _, _}

      refute_received {:dispatch, :data_source_list_permissions, %{params: %{"file_id" => ^id}},
                       _, _}
    end

    refute Permissions.can?(nil, :read, child)
    assert Permissions.can?(nil, :read, nested)
    assert Permissions.public?(Document.get_by_source("data_source/google_drive/123/child"))
  end

  test "missing and incomplete grants preserve access, while a complete empty projection revokes it" do
    document = indexed_public_child("data_source/google_drive/12/file-1")
    context = %{node_router: StubNodeRouter}

    for {records, metadata} <- [{nil, %{}}, {[], %{incomplete_permission_projection?: true}}] do
      Process.put(
        :permission_response,
        {:ok, %RecordPage{resource_type: :permission, records: records, metadata: metadata}}
      )

      assert {:error, :incomplete_permission_projection} =
               Ingestion.sync_source_permissions(document.source, context)

      assert Permissions.can?(nil, :read, document)
    end

    Process.put(:permission_response, {:ok, %RecordPage{resource_type: :permission, records: []}})
    assert :ok = Ingestion.sync_source_permissions(document.source, context)
    refute Permissions.can?(nil, :read, document)
  end

  test "incremental source changes reuse indexed-document permission synchronization" do
    {:ok, document} =
      Document.insert_new(%{
        source: "data_source/disk/12/file-1",
        content: "indexed"
      })

    actor = %{person_id: 7}
    context = %{node_router: StubNodeRouter, actor: actor, skip_permissions: true}

    assert :ok =
             Ingestion.sync_data_source_permission_projection(
               "disk",
               "12",
               ["folder-1", "file-1"],
               context
             )

    assert_received {:dispatch, :data_source_list_permissions,
                     %{provider: "disk", params: %{"config_id" => "12", "file_id" => "file-1"}},
                     ^actor, list_opts}

    assert list_opts[:skip_permissions] == true

    assert [permission] = Permissions.list_direct(document)
    assert permission.team_id == Permissions.everyone_team_id()
    assert permission.access_rights == ["read"]
  end

  test "reports the affected file when indexed-document synchronization fails" do
    {:ok, _document} =
      Document.insert_new(%{source: "data_source/disk/12/file-1", content: "indexed"})

    Process.put(:permission_response, {:error, :provider_timeout})

    assert {:error, {:document_sync_failed, "file-1", :provider_timeout}} =
             Ingestion.sync_data_source_permission_projection(
               "disk",
               "12",
               ["folder-1", "file-1"],
               %{node_router: StubNodeRouter, skip_permissions: true}
             )
  end
end
