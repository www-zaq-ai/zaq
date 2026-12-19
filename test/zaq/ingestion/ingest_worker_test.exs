defmodule Zaq.Ingestion.IngestWorkerTest do
  use Zaq.DataCase, async: false

  alias Zaq.AccountsFixtures
  alias Zaq.Agent.Tools.ActionContract
  alias Zaq.Agent.Tools.Ingestion.IndexDocument
  alias Zaq.Contracts.{Record, RecordPage}
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Ingestion
  alias Zaq.Ingestion.{Chunk, Document, IndexRequest, IngestChunkJob, IngestJob, IngestWorker}
  alias Zaq.SystemConfigFixtures
  alias Zaq.TestSupport.{IndexingFixtures, OpenAIStub}

  defmodule ChannelsStub do
    alias Zaq.Channels.Materializers.DataSourceDocument

    def get_file(provider, %{"file_id" => id, "config_id" => config}, context) do
      send(self(), {:get_source, context.skip_permissions})

      case Process.get(:fresh_record) do
        {:error, _reason} = error -> error
        %Record{} = record -> {:ok, %{record: record}}
        nil -> {:ok, %{record: signed_file(id, provider, config)}}
      end
    end

    def download_document(provider, %{"file_id" => id, "config_id" => config}, context) do
      send(self(), {:download_source, context.skip_permissions})
      record = signed_file(id, provider, config)
      {:ok, %{record: %{record | content: "# Watched\n\nIndex this watched file."}}}
    end

    def list_files(_provider, params, _context) do
      cursor = params["page_token"]
      send(self(), {:list_source_page, cursor})
      {:ok, Map.fetch!(Process.get(:folder_pages), cursor)}
    end

    def signed_file(id, provider, config, parents \\ []) do
      {:ok, handle} = DataSourceDocument.issue(provider, id, %{"config_id" => config})

      {:ok, record} =
        Provenance.seal(
          %Record{
            id: id,
            kind: :file,
            name: "watched.md",
            mime_type: "text/markdown",
            parent_id: List.first(parents),
            parent_ids: parents,
            materialization_handle: handle,
            attributes: %{"provider" => provider, "config_id" => config}
          },
          %{"provider" => provider, "config_id" => config}
        )

      record
    end
  end

  setup do
    previous =
      Application.get_env(
        :zaq,
        :ingestion_data_source_bridge_module,
        Zaq.Channels.DataSourceBridge
      )

    Application.put_env(:zaq, :ingestion_data_source_bridge_module, ChannelsStub)
    on_exit(fn -> Application.put_env(:zaq, :ingestion_data_source_bridge_module, previous) end)
    :ok
  end

  test "rechecks inherited watch authority before downloading lazy source content" do
    source = "data_source/fixture_drive/watch-config/"
    watched = ChannelsStub.signed_file("file", "fixture_drive", "watch-config", ["folder"])

    assert {:ok, _} =
             Ingestion.mark_watch_active(%{source: source <> "folder", kind: :folder}, %{})

    assert {:ok, %{root_job_id: id}} =
             Ingestion.process_data_source_changes(%{
               provider: "fixture_drive",
               config_id: "watch-config",
               records: [watched]
             })

    moved = ChannelsStub.signed_file("file", "fixture_drive", "watch-config", ["other-folder"])
    Process.put(:fresh_record, moved)

    assert {:cancel, :watch_no_longer_active} = IngestWorker.perform(oban_attempt(id, 1))
    assert_received {:get_source, true}
    refute_received {:download_source, _}
    assert %{status: "failed"} = Repo.get_by!(IngestJob, root_job_id: id)
    refute Repo.exists?(IngestChunkJob)
  end

  test "queues watched content under the same refresh identity and chunk worker" do
    SystemConfigFixtures.seed_embedding_config()
    :ok = Chunk.create_table(1536)

    Req.Test.stub(Zaq.Embedding.Client, fn conn ->
      Req.Test.json(conn, OpenAIStub.embedding_response(1536))
    end)

    record = ChannelsStub.signed_file("file", "fixture_drive", "watch-config", ["folder"])
    source = "data_source/fixture_drive/watch-config/file"
    folder = "data_source/fixture_drive/watch-config/folder"
    assert {:ok, _} = Ingestion.mark_watch_active(%{source: folder, kind: :folder}, %{})
    Process.put(:fresh_record, record)

    assert {:ok, %{root_job_id: id}} =
             Ingestion.process_data_source_changes(%{
               provider: "fixture_drive",
               config_id: "watch-config",
               records: [record]
             })

    assert %{success: 1} = Oban.drain_queue(queue: :ingestion)
    assert_received {:get_source, true}
    assert_received {:download_source, true}
    assert %{success: 1} = IndexingFixtures.drain_chunks()

    assert %IngestJob{id: attempt, status: "completed", document_id: document_id} =
             Repo.get_by!(IngestJob, root_job_id: id)

    assert %Document{id: ^document_id, chunk_refresh_id: ^attempt} =
             Document.get_by_source(source)
  end

  test "a lazy provider Record without a handle acquires one only for the download" do
    SystemConfigFixtures.seed_embedding_config()
    :ok = Chunk.create_table(1536)

    record = ChannelsStub.signed_file("file", "fixture_drive", "watch-config")
    assert {:ok, ref} = Provenance.without_materialization_handle(record.provenance_ref)
    record = %{record | provenance_ref: ref, materialization_handle: nil}
    Process.put(:fresh_record, record)

    assert {:ok, _document} =
             Document.insert_new(%{
               source: "data_source/fixture_drive/watch-config/file",
               watch_status: "watched"
             })

    assert {:ok, %{root_job_id: id}} =
             Ingestion.process_data_source_changes(%{
               provider: "fixture_drive",
               config_id: "watch-config",
               records: [record]
             })

    assert %{success: 1} = Oban.drain_queue(queue: :ingestion)
    assert_received {:download_source, true}
    assert %{"record" => stored} = IndexRequest.read_input(id)

    assert {:ok, %Record{materialization_handle: nil, provenance_ref: ^ref}} =
             Record.from_map(stored)
  end

  test "retries lazy acquisition failures with the same job and preserves its staged input" do
    user = AccountsFixtures.super_admin_fixture(%{must_change_password: false})
    record = ChannelsStub.signed_file("retry", "fixture_drive", "config")
    attempt = Ecto.UUID.generate()

    assert {:ok, %{root_job_id: id}} =
             ActionContract.execute(IndexDocument, %{record: record, attempt_id: attempt}, %{
               actor: %{user_id: user.id}
             })

    Process.put(:fresh_record, {:error, :not_found})
    assert %{failure: 1} = Oban.drain_queue(queue: :ingestion)
    assert Repo.get!(IngestJob, attempt).status == "pending"
    assert %{failure: 1} = Oban.drain_queue(queue: :ingestion, with_scheduled: true)
    assert %{cancelled: 1} = Oban.drain_queue(queue: :ingestion, with_scheduled: true)
    assert Repo.get!(IngestJob, attempt).status == "failed"

    Process.delete(:fresh_record)
    assert {:ok, %IngestJob{root_job_id: ^id, status: "pending"}} = Ingestion.retry_job(attempt)
    assert %{success: 1} = Oban.drain_queue(queue: :ingestion)
  end

  test "expands every folder page and deduplicates a file listed twice" do
    user = AccountsFixtures.super_admin_fixture(%{must_change_password: false})
    claims = %{"provider" => "fixture_drive", "config_id" => "pages"}
    {:ok, folder} = Provenance.seal(%Record{id: "folder", kind: :folder}, claims)
    first = ChannelsStub.signed_file("first", "fixture_drive", "pages", ["folder"])
    second = ChannelsStub.signed_file("second", "fixture_drive", "pages", ["folder"])
    Process.put(:fresh_record, folder)

    Process.put(:folder_pages, %{
      nil => %RecordPage{
        resource_type: :folder,
        records: [first],
        pagination: %{has_more?: true, cursor: "second-page"}
      },
      "second-page" => %RecordPage{
        resource_type: :folder,
        records: [first, second],
        pagination: %{has_more?: false}
      }
    })

    context = %{actor: %{user_id: user.id}}

    assert {:ok, %{root_job_id: id}} =
             ActionContract.execute(
               IndexDocument,
               %{attempt_id: Ecto.UUID.generate(), record: folder},
               context
             )

    assert %{success: 1} = Oban.drain_queue(queue: :ingestion)
    assert_received {:list_source_page, nil}
    assert_received {:list_source_page, "second-page"}
    assert %{"file_count" => 2} = Repo.get!(Oban.Job, id).meta["result"]
    assert Repo.aggregate(IngestJob, :count) == 2
  end

  defp oban_attempt(id, attempt) do
    %{Repo.get!(Oban.Job, id) | attempt: attempt, state: "executing"}
  end
end
