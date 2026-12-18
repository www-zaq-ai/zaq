defmodule Zaq.Ingestion.IngestBatchWorkerTest do
  use Zaq.DataCase, async: false
  use ExUnitProperties
  import Ecto.Query

  alias Zaq.AccountsFixtures
  alias Zaq.Contracts.{Record, RecordPage}
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Ingestion.{IndexRequest, IngestBatchWorker, IngestJobInput}
  alias Zaq.Oban.JobTracking
  alias Zaq.Repo
  alias Zaq.SystemConfigFixtures

  defmodule DataSourceBridge do
    alias Zaq.Contracts.Record
    alias Zaq.Contracts.Record.Provenance

    def get_file(provider, %{"file_id" => id, "config_id" => config}, _context) do
      send(self(), {:get_file, id})

      case Map.fetch!(Process.get(:batch_get_responses), id) do
        {:error, _} = error -> error
        %Record{} = record -> {:ok, %{record: record}}
        :signed_folder -> {:ok, %{record: signed(id, provider, config, :folder, nil)}}
      end
    end

    def list_files(_provider, params, _context) do
      id = params["filters"]["parent"]
      cursor = params["page_token"]
      send(self(), {:list_files, id, cursor})
      Map.fetch!(Process.get(:batch_pages), {id, cursor})
    end

    def signed(id, provider, config, kind, content) do
      {:ok, record} =
        Provenance.seal(
          %Record{
            id: id,
            kind: kind,
            content: content,
            name: "#{id}.md",
            mime_type: "text/markdown"
          },
          %{"provider" => provider, "config_id" => config}
        )

      record
    end
  end

  setup do
    previous = Application.fetch_env(:zaq, :ingestion_data_source_bridge_module)
    Application.put_env(:zaq, :ingestion_data_source_bridge_module, DataSourceBridge)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:zaq, :ingestion_data_source_bridge_module, value)
        :error -> Application.delete_env(:zaq, :ingestion_data_source_bridge_module)
      end
    end)

    :ok
  end

  test "rejects a batch whose private input was released" do
    {context, [record]} = enqueue_records([{"missing", "content"}])

    {:ok, %{root_job_id: root_id}} =
      IndexRequest.enqueue(
        %{attempt_id: Ecto.UUID.generate(), records: [record]},
        context
      )

    :ok = IndexRequest.release_input(root_id)
    assert_error_unchanged(root_id, nil, :invalid_index_document_input)
  end

  test "rejects malformed staged data after an earlier valid record" do
    {context, records} = enqueue_records([{"valid", "first"}, {"malformed", "second"}])

    {:ok, %{root_job_id: root_id}} =
      IndexRequest.enqueue(%{attempt_id: Ecto.UUID.generate(), records: records}, context)

    payload = IndexRequest.read_input(root_id)
    malformed = List.update_at(payload["records"], 1, &Map.put(&1, "content", "%%%"))
    :ok = IndexRequest.replace_input(root_id, Map.put(payload, "records", malformed))
    input_before = Repo.get!(IngestJobInput, root_id)
    assert_error_unchanged(root_id, input_before, :invalid_index_document_input)
  end

  test "allows a file page after exactly one thousand selection entries" do
    folder = signed("folder-limit", :folder)
    first_page = Enum.map(1..999, &signed("limit-file-#{&1}", :file))
    second_page = [signed("limit-last-file", :file)]
    Process.put(:batch_get_responses, %{"folder-limit" => :signed_folder})

    Process.put(:batch_pages, %{
      {"folder-limit", nil} => page(first_page, true, "next"),
      {"folder-limit", "next"} => page(second_page)
    })

    assert_error(enqueue_folder(folder), :index_selection_too_large)
    assert_received {:list_files, "folder-limit", nil}
    assert_received {:list_files, "folder-limit", "next"}
  end

  test "rejects a new folder at the selection limit before fetching it" do
    folder = signed("folder-guard", :folder)
    first_page = Enum.map(1..999, &signed("guard-file-#{&1}", :file))
    nested = signed("nested-folder", :folder)
    Process.put(:batch_get_responses, %{"folder-guard" => :signed_folder})

    Process.put(:batch_pages, %{
      {"folder-guard", nil} => page(first_page, true, "next"),
      {"folder-guard", "next"} => page([nested])
    })

    assert_error(enqueue_folder(folder), :index_selection_too_large)
    assert_received {:list_files, "folder-guard", nil}
    assert_received {:list_files, "folder-guard", "next"}
    refute_received {:get_file, "nested-folder"}
    refute_received {:list_files, "nested-folder", _}
  end

  test "propagates a folder reload failure without listing it" do
    folder = signed("missing-folder", :folder)
    Process.put(:batch_get_responses, %{"missing-folder" => {:error, :not_found}})
    Process.put(:batch_pages, %{})

    assert_error(enqueue_folder(folder), :not_found)
    assert_received {:get_file, "missing-folder"}
    refute_received {:list_files, _, _}
  end

  test "retains the first materialized file per source" do
    SystemConfigFixtures.seed_embedding_config()

    check all(
            original <- string(:alphanumeric, min_length: 1, max_length: 24),
            replacement <- string(:alphanumeric, min_length: 1, max_length: 24),
            leading <- integer(1..3),
            trailing <- integer(1..3),
            max_runs: 10
          ) do
      records =
        Enum.map(1..leading, fn _ -> signed("property-primary", :file) end) ++
          [signed("property-primary", :file, "original-" <> original)] ++
          [signed("property-primary", :file, "replacement-" <> replacement)] ++
          Enum.map(1..trailing, fn _ -> signed("property-primary", :file) end) ++
          [signed("property-separate", :file, "separate-content")]

      {:ok, %{root_job_id: root_id}} =
        IndexRequest.enqueue(%{attempt_id: Ecto.UUID.generate(), records: records}, context())

      assert :ok = perform(root_id)
      assert JobTracking.sealed?(root_id)
      root = Repo.get!(Oban.Job, root_id)
      assert root.meta["result"]["file_count"] == 2
      refute Map.has_key?(IndexRequest.read_input(root_id), "records")
      children = child_jobs(root_id)
      assert length(children) == 2

      by_id =
        Map.new(children, fn child ->
          payload = IndexRequest.read_input(child.id)
          {:ok, record} = IndexRequest.record(payload)
          {record.id, record.content}
        end)

      assert by_id == %{
               "property-primary" => "original-" <> original,
               "property-separate" => "separate-content"
             }
    end
  end

  test "rejects has-more pagination without a usable cursor" do
    folder = signed("empty-cursor-folder", :folder)
    Process.put(:batch_get_responses, %{"empty-cursor-folder" => :signed_folder})

    Process.put(:batch_pages, %{
      {"empty-cursor-folder", nil} =>
        {:ok,
         %RecordPage{
           resource_type: :file,
           records: [signed("unpublished", :file)],
           pagination: %{has_more?: true, cursor: ""}
         }}
    })

    assert_error(enqueue_folder(folder), :invalid_index_page)
    assert_received {:list_files, "empty-cursor-folder", nil}
    refute_received {:list_files, _, _}
  end

  test "rejects a repeated page cursor before listing it again" do
    folder = signed("loop-folder", :folder)
    Process.put(:batch_get_responses, %{"loop-folder" => :signed_folder})

    Process.put(:batch_pages, %{
      {"loop-folder", nil} => page([signed("loop-child", :file)], true, "loop"),
      {"loop-folder", "loop"} => page([], true, "loop")
    })

    assert_error(enqueue_folder(folder), :invalid_index_page)
    assert_received {:list_files, "loop-folder", nil}
    assert_received {:list_files, "loop-folder", "loop"}
    refute_received {:list_files, "loop-folder", "loop"}
  end

  defp enqueue_records(pairs) do
    {context(), Enum.map(pairs, fn {id, content} -> signed(id, :file, content) end)}
  end

  defp context do
    user = AccountsFixtures.super_admin_fixture(%{must_change_password: false})
    %{actor: %{user_id: user.id}}
  end

  defp signed(id, kind, content \\ nil, suffix \\ nil) do
    DataSourceBridge.signed(
      if(suffix, do: "#{id}-#{suffix}", else: id),
      "disk",
      "batch-test",
      kind,
      content
    )
  end

  defp page(records, has_more? \\ false, cursor \\ nil) do
    {:ok,
     %RecordPage{
       resource_type: :file,
       records: records,
       pagination: %{has_more?: has_more?, cursor: cursor}
     }}
  end

  defp perform(root_id), do: IngestBatchWorker.perform(Repo.get!(Oban.Job, root_id))

  defp enqueue_folder(folder) do
    {:ok, %{root_job_id: root_id}} =
      IndexRequest.enqueue(%{attempt_id: Ecto.UUID.generate(), records: [folder]}, context())

    root_id
  end

  defp assert_error(root_id, reason) do
    assert {:error, ^reason} = perform(root_id)
    refute JobTracking.sealed?(root_id)
    assert child_jobs(root_id) == []
  end

  defp assert_error_unchanged(root_id, before, reason) do
    assert_error(root_id, reason)
    assert Repo.get(IngestJobInput, root_id) == before
  end

  defp child_jobs(root_id) do
    Repo.all(
      from job in Oban.Job,
        where: fragment("?->>'parent_job_id' = ?", job.meta, ^to_string(root_id))
    )
  end
end
