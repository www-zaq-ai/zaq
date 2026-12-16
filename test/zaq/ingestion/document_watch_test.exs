defmodule Zaq.Ingestion.DocumentWatchTest do
  use Zaq.DataCase, async: true
  use ExUnitProperties

  alias Ecto.Adapters.SQL.Sandbox
  alias Jido.Action.Error.ExecutionFailureError
  alias Zaq.Agent.{Factory, OpaqueAliases}
  alias Zaq.Agent.Tools.ActionContract
  alias Zaq.Agent.Tools.Ingestion.SetDocumentWatch
  alias Zaq.Agent.Tools.Registry
  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Event
  alias Zaq.Ingestion.{Document, DocumentWatch, ProcessingActions}
  alias Zaq.System, as: ZaqSystem

  @provider "google_drive"
  @config_id 123
  @scope "data_source/google_drive/123"

  defmodule WatchBridge do
    def capability_snapshot(_provider, _params),
      do: {:ok, %{resolved: %{watch_changes_webhook: true}}}

    def watch_item(_provider, params) do
      send(self(), {:watch_item, params})
      {:ok, %{status: "watched"}}
    end

    def unwatch_item(_provider, params) do
      send(self(), {:unwatch_item, params})
      Process.get(:unwatch_response, :ok)
    end

    def get_file(_provider, _params, context) do
      send(self(), {:read_context, context})
      {:error, :unauthorized}
    end
  end

  defmodule TestConfig do
    def get(:zaq, :ingestion_data_source_bridge_module, _default, _opts), do: WatchBridge
  end

  defmodule WatchRouter do
    def dispatch(%Event{opts: opts} = event) do
      :set_document_watch = opts[:action]
      true = opts[:confidential]
      context = %{actor: event.actor, config: TestConfig}
      %{event | response: DocumentWatch.set(event.request, context)}
    end
  end

  setup do
    user = super_admin_fixture(%{must_change_password: false})
    :ok = ZaqSystem.set_global_base_url("https://zaq.example")
    %{context: %{actor: %{user_id: user.id}, config: TestConfig}}
  end

  test "the validated Action shares a connector watch and clears it only after the last item", %{
    context: context
  } do
    folder = signed_record("folder", :folder)
    file = signed_record("file", :file)
    insert_file(file.id)

    assert {:ok, %{updated: 2, skipped: 0}} =
             execute(%{records: [folder, file], watching: true}, context)

    assert_received {:watch_item,
                     %{
                       "config_id" => @config_id,
                       "kind" => "folder",
                       "webhook_url" =>
                         "https://zaq.example/channels/webhook/data_source/google_drive/123"
                     }}

    refute_received {:watch_item, _}
    assert Document.get_by_source("#{@scope}/folder").watch_status == "watched"
    assert Document.get_by_source("#{@scope}/file").watch_status == "watched"

    assert {:ok, %{updated: 0, skipped: 0, results: [%{status: "unchanged"}]}} =
             execute(%{record: folder, watching: true}, context)

    refute_received {:watch_item, _}

    assert {:ok, %{updated: 1, skipped: 0}} =
             execute(%{record: folder, watching: false}, context)

    refute_received {:unwatch_item, _}

    assert {:ok, %{updated: 1, skipped: 0}} =
             execute(%{record: file, watching: false}, context)

    assert_received {:unwatch_item, %{"config_id" => @config_id, "target_source" => @scope}}
    assert Document.get_by_source("#{@scope}/file").watch_status == "unwatched"
  end

  test "a batch reports inherited and unindexed files while watching eligible folders", %{
    context: context
  } do
    parent = signed_record("parent", :folder)
    assert {:ok, %{updated: 1}} = DocumentWatch.set([parent], true, context)

    child = signed_record("child", :file, ["parent"])
    insert_file(child.id)
    missing = signed_record("missing", :file)
    other = signed_record("other", :folder)

    assert {:ok,
            %{
              updated: 1,
              skipped: 2,
              results: [
                %{id: "child", reason: "watch_inherited"},
                %{id: "missing", reason: "not_ingested"},
                %{id: "other", status: "watched"}
              ]
            }} = DocumentWatch.set([child, missing, other], true, context)

    assert {:ok, %{updated: 0, results: [%{reason: "watch_inherited"}]}} =
             DocumentWatch.set([child], false, context)
  end

  test "teardown failure keeps the document unwatched and the Action can retry it", %{
    context: context
  } do
    folder = signed_record("folder", :folder)
    assert {:ok, %{updated: 1}} = DocumentWatch.set([folder], true, context)
    Process.put(:unwatch_response, {:error, :provider_unavailable})

    assert {:ok, %{updated: 1, skipped: 1, teardown_errors: [%{source: @scope}]}} =
             DocumentWatch.set([folder], false, context)

    assert Document.get_by_source("#{@scope}/folder").watch_status == "unwatched"
    assert_received {:unwatch_item, _}

    Process.put(:unwatch_response, :ok)
    assert {:ok, %{updated: 0, skipped: 0}} = DocumentWatch.set([folder], false, context)
    assert_received {:unwatch_item, _}
  end

  test "a valid signature does not give a regular BO user access", %{context: context} do
    user = user_fixture(%{must_change_password: false})
    context = %{context | actor: %{user_id: user.id, skip_permissions: true}}

    assert {:ok, %{updated: 0, results: [%{reason: "unauthorized"}]}} =
             DocumentWatch.set([signed_record("private", :folder)], true, context)

    assert_received {:read_context, %{skip_permissions: false}}
    refute_received {:watch_item, _}
  end

  test "Action dispatch rejects an absent actor and invalid selection" do
    folder = signed_record("folder", :folder)

    assert {:error, :unauthorized} =
             SetDocumentWatch.run(%{record: folder, watching: true}, %{})

    assert {:error, _} = SetDocumentWatch.run(%{records: [], watching: true}, %{})

    assert {:error, _} =
             SetDocumentWatch.run(%{record: folder, records: [folder], watching: false}, %{})
  end

  test "the registered tool accepts scoped Record references and requires a Back Office actor", %{
    context: context
  } do
    scope = Ecto.UUID.generate()
    on_exit(fn -> OpaqueAliases.clear_scope(scope) end)

    folder = signed_record("folder", :folder)
    assert {:ok, model_record} = OpaqueAliases.alias_metadata(Record.metadata(folder), scope)
    model_record = model_record |> Jason.encode!() |> Jason.decode!()
    assert %{"provenance_ref" => "prov_" <> _} = model_record

    assert {:ok, [SetDocumentWatch]} = Registry.resolve_modules(["ingestion.set_document_watch"])

    tool_context = Map.merge(context, %{opaque_alias_scope: scope, node_router: WatchRouter})

    tool_call = %{
      action_module: SetDocumentWatch,
      arguments: %{"records" => [model_record], "watching" => true}
    }

    assert {:ok, %{arguments: arguments}} = Factory.before_tool_call(tool_call, tool_context)

    assert {:error, %ExecutionFailureError{details: %{reason: :unauthorized}}} =
             ActionContract.execute(SetDocumentWatch, arguments, Map.delete(tool_context, :actor))

    refute Document.get_by_source("#{@scope}/folder")

    assert {:ok, %{updated: 1, results: [%{id: "folder", status: "watched"}]}} =
             ActionContract.execute(SetDocumentWatch, arguments, tool_context)

    assert Document.get_by_source("#{@scope}/folder").watch_status == "watched"
  end

  test "a watch update waits for the same connector on a separate database connection", %{
    context: context
  } do
    test_pid = self()

    holder =
      Task.async(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          Repo.transaction(fn ->
            Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
              "watch:" <> @scope
            ])

            send(test_pid, :connector_locked)

            receive do
              :release_connector -> :ok
            end
          end)
        end)
      end)

    try do
      assert_receive :connector_locked, 2_000
      Repo.query!("SET LOCAL lock_timeout = '100ms'")

      error =
        assert_raise Postgrex.Error, fn ->
          DocumentWatch.set([signed_record("folder", :folder)], true, context)
        end

      assert error.postgres.code == :lock_not_available
      refute_received {:watch_item, _}
    after
      send(holder.pid, :release_connector)
      Task.await(holder)
    end
  end

  property "rebinding a signed folder to a different Record ID cannot create a watch", %{
    context: context
  } do
    folder = signed_record("folder", :folder)

    check all(new_id <- filter(string(:alphanumeric, min_length: 1), &(&1 != folder.id))) do
      assert {:ok, %{updated: 0, skipped: 1}} =
               DocumentWatch.set([%{folder | id: new_id}], true, context)

      refute_received {:watch_item, _}
    end
  end

  defp execute(input, context) do
    ProcessingActions.execute(
      SetDocumentWatch,
      input,
      Map.put(context, :node_router, WatchRouter)
    )
  end

  defp signed_record(id, kind, parents \\ []) do
    record = %Record{
      id: id,
      kind: kind,
      name: id,
      parent_ids: parents,
      parent_id: List.first(parents)
    }

    {:ok, record} = Provenance.seal(record, %{"provider" => @provider, "config_id" => @config_id})
    record
  end

  defp insert_file(id) do
    {:ok, _document} = Document.insert_new(%{source: "#{@scope}/#{id}", content: "Indexed file"})
  end
end
