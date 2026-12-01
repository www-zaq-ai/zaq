defmodule Zaq.Ingestion.IngestWorkerTest do
  use Zaq.DataCase, async: false

  @moduletag capture_log: true

  import ExUnit.CaptureLog
  import Mox
  import Ecto.Query

  alias Zaq.Accounts.People
  alias Zaq.AccountsFixtures
  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Ingestion

  alias Zaq.Ingestion.{
    Chunk,
    Document,
    IngestChunkJob,
    IngestChunkWorker,
    IngestJob,
    IngestWorker
  }

  alias Zaq.Ingestion.DocumentProcessor
  alias Zaq.Ingestion.RecordSource
  alias Zaq.Permissions
  alias Zaq.Repo
  alias Zaq.SystemConfigFixtures

  defmodule ChunkPipelineProcessor do
    alias Zaq.Ingestion.{Chunk, DocumentChunker}

    def prepare_file_chunks(_path, opts \\ []) do
      document_id = :persistent_term.get({__MODULE__, :document_id})

      # Exercise the progress callback the worker threads through, mimicking the
      # ZAQ_PROGRESS payloads the Python image-to-text step emits.
      case opts[:on_progress] do
        fun when is_function(fun, 1) ->
          fun.(%{
            "stage" => "image_to_text",
            "current" => 1,
            "total" => 1,
            "status" => "completed"
          })

        _ ->
          :ok
      end

      {:ok, %{id: document_id},
       [
         {payload("a", 1), 1},
         {payload("b", 2), 2}
       ]}
    end

    def store_chunk_with_metadata(
          %DocumentChunker.Chunk{} = chunk,
          document_id,
          chunk_index,
          _requested_at
        ) do
      Chunk.create(%{
        document_id: document_id,
        content: chunk.content,
        chunk_index: chunk_index
      })
    end

    defp payload(content, idx) do
      %{
        "section_id" => "sec-#{idx}",
        "content" => content,
        "section_path" => ["Sec #{idx}"],
        "tokens" => 10,
        "metadata" => %{"section_type" => "heading", "section_level" => 1, "position" => idx}
      }
    end
  end

  setup do
    SystemConfigFixtures.seed_embedding_config(%{model: "test-model", dimension: "1536"})
    Mox.set_mox_global()

    stub(Zaq.DocumentProcessorMock, :store_chunk_with_metadata, fn chunk, document_id, index, _ ->
      Chunk.create(%{document_id: document_id, content: chunk.content, chunk_index: index})
    end)

    :ok
  end

  setup :verify_on_exit!

  defp create_job(attrs \\ %{}) do
    %IngestJob{}
    |> IngestJob.changeset(
      Map.merge(%{file_path: "docs/test.md", status: "pending", mode: "async"}, attrs)
    )
    |> Repo.insert!()
  end

  defp create_document(attrs \\ %{}) do
    default = %{source: "worker-test-#{System.unique_integer([:positive])}.md", content: "# Test"}

    %Document{}
    |> Document.changeset(Map.merge(default, attrs))
    |> Repo.insert!()
  end

  defp prepare_document(source, opts, contents \\ ["Prepared content"]) do
    content = Enum.join(contents, "\n\n")

    with {:ok, document} <-
           Document.upsert(%{source: source, content: content}, opts[:refresh_requested_at],
             reset_chunks?: opts[:reset_chunks]
           ) do
      {:ok, document, Enum.with_index(Enum.map(contents, &%{"content" => &1}), 1)}
    end
  end

  defp complete_chunk_jobs(job) do
    assert Repo.get!(IngestJob, job.id).status == "processing"
    children = Repo.all(from child in IngestChunkJob, where: child.ingest_job_id == ^job.id)
    assert children != []

    for child <- children do
      assert :ok =
               IngestChunkWorker.perform(%Oban.Job{
                 args: %{"job_id" => job.id, "chunk_job_id" => child.id},
                 attempt: 1,
                 max_attempts: 5
               })
    end
  end

  defp signed_record(%Record{} = record) do
    {:ok, signed} = Provenance.seal(record, provenance_claims(record))
    signed
  end

  defp provenance_claims(%Record{attributes: attrs}) when is_map(attrs) do
    %{
      "provider" => Map.get(attrs, "provider") || Map.get(attrs, :provider),
      "config_id" => Map.get(attrs, "config_id") || Map.get(attrs, :config_id)
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defmodule ExternalDataSourceBridgeStub do
    def get_file(provider, params, context) do
      send(self(), {:get_file, provider, params, context})
      parent_ids = Process.get(:fresh_parent_ids, [])

      {:ok,
       %{
         record: %Record{
           id: params["file_id"],
           kind: :file,
           name: params["file_id"] <> ".pdf",
           mime_type: "application/pdf",
           parent_ids: parent_ids,
           attributes: %{"provider" => provider, "config_id" => params["config_id"]}
         }
       }}
    end

    def download_document(provider, params, context) do
      send(self(), {:download_document, provider, params})
      send(self(), {:download_context, context})

      {:ok,
       %{
         record: %Zaq.Contracts.Record{
           id: params["file_id"],
           kind: :file,
           name: params["file_id"] <> ".pdf",
           mime_type: "application/pdf",
           content: Base.encode64("PDF bytes"),
           attributes: %{"encoding" => "base64"}
         }
       }}
    end
  end

  describe "perform/1" do
    test "does not materialize a queued inherited watch when the fresh Record has moved" do
      bridge = Application.get_env(:zaq, :ingestion_data_source_bridge_module)

      Application.put_env(
        :zaq,
        :ingestion_data_source_bridge_module,
        ExternalDataSourceBridgeStub
      )

      on_exit(fn ->
        if bridge,
          do: Application.put_env(:zaq, :ingestion_data_source_bridge_module, bridge),
          else: Application.delete_env(:zaq, :ingestion_data_source_bridge_module)
      end)

      prefix = "data_source/google_drive/cfg-watch/"

      assert {:ok, _} =
               Ingestion.mark_watch_active(%{source: prefix <> "watched", kind: :folder}, %{})

      document = create_document(%{source: prefix <> "moved-file", content: "Visible original"})

      record =
        signed_record(%Record{
          id: "moved-file",
          kind: :file,
          name: "Moved.pdf",
          parent_ids: ["watched"],
          attributes: %{"provider" => "google_drive", "config_id" => "cfg-watch"}
        })

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:ok, %{jobs: [job]}} =
                 Ingestion.process_data_source_changes(%{
                   provider: "google_drive",
                   config_id: "cfg-watch",
                   records: [record]
                 })

        Process.put(:fresh_parent_ids, ["unwatched"])

        assert {:cancel, :watch_no_longer_active} =
                 IngestWorker.perform(%Oban.Job{
                   args: %{"job_id" => job.id},
                   attempt: 1,
                   max_attempts: 3
                 })

        assert_received {:get_file, "google_drive", %{"file_id" => "moved-file"}, _lookup}
        refute_received {:download_document, _, _}
        assert Repo.get!(Document, document.id) == document
      end)
    end

    test "fails instead of waiting forever when conversion produces only page markers" do
      original_processor = Application.get_env(:zaq, :document_processor)

      file_path =
        Path.join(System.tmp_dir!(), "empty-scan-#{System.unique_integer([:positive])}.md")

      on_exit(fn ->
        File.rm(file_path)
        Application.put_env(:zaq, :document_processor, original_processor)
      end)

      File.write!(file_path, Enum.map_join(1..6, "\n\n", &"<!-- page: #{&1} -->"))
      Application.put_env(:zaq, :document_processor, DocumentProcessor)
      job = create_job(%{file_path: file_path})

      assert {:cancel, :no_searchable_content} =
               IngestWorker.perform(%Oban.Job{
                 args: %{"job_id" => job.id},
                 attempt: 1,
                 max_attempts: 3
               })

      updated = Repo.get!(IngestJob, job.id)
      assert updated.status == "failed"
      assert updated.completed_at
      assert updated.error =~ "No searchable text was extracted"
      assert updated.error =~ "image-to-text"
      refute Repo.exists?(from(c in IngestChunkJob, where: c.ingest_job_id == ^job.id))
    end

    test "unsigned persisted source records still fail closed on the final attempt" do
      record = %Record{
        id: "unsigned-watch",
        kind: :file,
        attributes: %{"provider" => "google_drive", "config_id" => "cfg-watch"}
      }

      job = create_job(%{source_record: RecordSource.to_storage_map(record)})

      assert {:cancel, :invalid_source_record} =
               IngestWorker.perform(%Oban.Job{
                 args: %{"job_id" => job.id},
                 attempt: 3,
                 max_attempts: 3
               })

      assert Repo.get!(IngestJob, job.id).status == "failed"
    end

    test "materializes a persisted signed JSON watch change" do
      previous = Application.get_env(:zaq, :ingestion_data_source_bridge_module)

      Application.put_env(
        :zaq,
        :ingestion_data_source_bridge_module,
        __MODULE__.ExternalDataSourceBridgeStub
      )

      on_exit(fn ->
        if is_nil(previous),
          do: Application.delete_env(:zaq, :ingestion_data_source_bridge_module),
          else: Application.put_env(:zaq, :ingestion_data_source_bridge_module, previous)
      end)

      source = "data_source/google_drive/cfg-watch/watch-1"
      create_document(%{source: source, watch_status: "watched"})

      record =
        signed_record(%Record{
          id: "watch-1",
          kind: :file,
          name: "Watch.pdf",
          mime_type: "application/pdf",
          permissions: [],
          attributes: %{"provider" => "google_drive", "config_id" => "cfg-watch"}
        })

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:ok, %{jobs: [job]}} =
                 Zaq.Ingestion.process_data_source_changes(%{
                   provider: "google_drive",
                   config_id: "cfg-watch",
                   signals: [
                     %{record: Jason.decode!(Jason.encode!(record)), change_type: "updated"}
                   ]
                 })

        expect(Zaq.DocumentProcessorMock, :prepare_file_chunks, fn path, opts ->
          assert File.read!(path) == "PDF bytes"
          assert opts[:source_override] == source
          prepare_document(source, opts)
        end)

        assert :ok =
                 IngestWorker.perform(%Oban.Job{
                   args: %{"job_id" => job.id},
                   attempt: 1,
                   max_attempts: 3
                 })

        assert_received {:download_document, "google_drive", %{"file_id" => "watch-1"}}
        assert_received {:get_file, "google_drive", %{"file_id" => "watch-1"}, lookup_context}
        assert lookup_context.skip_permissions
        assert_received {:download_context, context}
        assert context.skip_permissions
        complete_chunk_jobs(job)
        assert Repo.get!(IngestJob, job.id).status == "completed"
      end)
    end

    test "materializes a reloaded ingestion job without its runtime router" do
      previous = Application.get_env(:zaq, :ingestion_data_source_bridge_module)

      Application.put_env(
        :zaq,
        :ingestion_data_source_bridge_module,
        __MODULE__.ExternalDataSourceBridgeStub
      )

      on_exit(fn ->
        if is_nil(previous) do
          Application.delete_env(:zaq, :ingestion_data_source_bridge_module)
        else
          Application.put_env(:zaq, :ingestion_data_source_bridge_module, previous)
        end
      end)

      record = %Record{
        id: "reload-1",
        kind: :file,
        name: "Reload.pdf",
        mime_type: "application/pdf",
        attributes: %{"provider" => "google_drive", "config_id" => "cfg-reload"}
      }

      user = AccountsFixtures.admin_fixture(%{must_change_password: false})
      user_id = user.id

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:ok, [job]} =
                 Zaq.Ingestion.ingest_records([signed_record(record)], %{
                   actor: %{user_id: user_id, person_id: nil},
                   node_router: Zaq.NodeRouterMock
                 })

        reloaded = Repo.get!(IngestJob, job.id)

        assert reloaded.source_record["materialization_context"] == %{
                 "actor" => %{"user_id" => user_id, "person_id" => nil}
               }

        expect(Zaq.DocumentProcessorMock, :prepare_file_chunks, fn path, opts ->
          assert File.read!(path) == "PDF bytes"
          assert opts[:source_override] == "data_source/google_drive/cfg-reload/reload-1"
          prepare_document(opts[:source_override], opts)
        end)

        assert :ok =
                 IngestWorker.perform(%Oban.Job{
                   args: %{"job_id" => reloaded.id},
                   attempt: 1,
                   max_attempts: 3
                 })

        assert_received {:download_document, "google_drive", %{"file_id" => "reload-1"}}
        assert_received {:get_file, "google_drive", %{"file_id" => "reload-1"}, lookup}
        assert lookup.actor == %{user_id: user_id, person_id: nil}
        refute lookup.skip_permissions
        assert_received {:download_context, context}
        assert context.actor == %{user_id: user_id, person_id: nil}
        refute context.skip_permissions
        complete_chunk_jobs(job)
        assert Repo.get!(IngestJob, job.id).status == "completed"
      end)
    end

    test "sets status to completed on success" do
      job = create_job()
      Zaq.Ingestion.subscribe()

      doc = create_document()

      expect(Zaq.DocumentProcessorMock, :prepare_file_chunks, fn _path, opts ->
        assert opts[:refresh_requested_at] == job.inserted_at
        prepare_document(doc.source, opts, ["first", "second"])
      end)

      assert :ok =
               IngestWorker.perform(%Oban.Job{
                 args: %{"job_id" => job.id},
                 attempt: 1,
                 max_attempts: 3
               })

      complete_chunk_jobs(job)
      job_id = job.id

      updated = Repo.get!(IngestJob, job.id)
      assert updated.status == "completed"
      assert updated.chunks_count == 2
      assert updated.document_id == doc.id
      assert updated.started_at != nil
      assert updated.completed_at != nil

      assert_receive {:job_updated, %{id: ^job_id, status: "processing"}}
      assert_receive {:job_updated, %{id: ^job_id, status: "completed", chunks_count: 2}}
    end

    test "sets status to failed on error" do
      job = create_job()
      Zaq.Ingestion.subscribe()

      expect(Zaq.DocumentProcessorMock, :prepare_file_chunks, fn _path, _opts ->
        {:error, :parse_error}
      end)

      assert {:cancel, :parse_error} =
               IngestWorker.perform(%Oban.Job{
                 args: %{"job_id" => job.id},
                 attempt: 3,
                 max_attempts: 3
               })

      job_id = job.id

      updated = Repo.get!(IngestJob, job.id)
      assert updated.status == "failed"
      assert updated.error =~ "parse_error"
      assert updated.completed_at != nil

      assert_receive {:job_updated, %{id: ^job_id, status: "processing"}}
      assert_receive {:job_updated, %{id: ^job_id, status: "failed"}}
    end

    @tag :skip
    test "processes non-binary unresolved paths" do
      job = create_job()

      Repo.query!("ALTER TABLE ingest_jobs ALTER COLUMN file_path DROP NOT NULL")

      on_exit(fn ->
        Repo.query!("ALTER TABLE ingest_jobs ALTER COLUMN file_path SET NOT NULL")
      end)

      {1, nil} =
        Repo.update_all(
          from(j in IngestJob, where: j.id == ^job.id),
          set: [file_path: nil, volume_name: "missing-volume"]
        )

      expect(Zaq.DocumentProcessorMock, :prepare_file_chunks, fn path, _opts ->
        assert path == nil
        {:error, :missing_path}
      end)

      assert {:error, :missing_path} =
               IngestWorker.perform(%Oban.Job{
                 args: %{"job_id" => job.id},
                 attempt: 1,
                 max_attempts: 3
               })

      updated = Repo.get!(IngestJob, job.id)
      assert updated.status == "pending"
      assert updated.error == "Attempt 1 failed: missing_path"
    end

    test "ignores already removed materialized external files during cleanup" do
      original_bridge = Application.get_env(:zaq, :ingestion_data_source_bridge_module)

      Application.put_env(
        :zaq,
        :ingestion_data_source_bridge_module,
        __MODULE__.ExternalDataSourceBridgeStub
      )

      on_exit(fn ->
        case original_bridge do
          nil -> Application.delete_env(:zaq, :ingestion_data_source_bridge_module)
          module -> Application.put_env(:zaq, :ingestion_data_source_bridge_module, module)
        end
      end)

      record = %Record{
        id: "pdf-enoent",
        kind: :file,
        name: "Missing Cleanup.pdf",
        mime_type: "application/pdf",
        attributes: %{
          "provider" => "google_drive",
          "config_id" => "cfg-cleanup",
          "provider_record_id" => "pdf-enoent"
        }
      }

      source_record = record |> signed_record() |> RecordSource.to_storage_map()
      job = create_job(%{source_record: source_record})

      expect(Zaq.DocumentProcessorMock, :prepare_file_chunks, fn path, opts ->
        assert File.exists?(path)
        File.rm!(path)
        refute File.exists?(path)

        prepare_document(opts[:source_override], opts)
      end)

      assert :ok =
               IngestWorker.perform(%Oban.Job{
                 args: %{"job_id" => job.id},
                 attempt: 1,
                 max_attempts: 3
               })

      complete_chunk_jobs(job)
      updated = Repo.get!(IngestJob, job.id)
      assert updated.status == "completed"
      assert updated.completed_at != nil
    end

    test "cleans up materialized external files recursively" do
      original_bridge = Application.get_env(:zaq, :ingestion_data_source_bridge_module)

      Application.put_env(
        :zaq,
        :ingestion_data_source_bridge_module,
        __MODULE__.ExternalDataSourceBridgeStub
      )

      on_exit(fn ->
        case original_bridge do
          nil -> Application.delete_env(:zaq, :ingestion_data_source_bridge_module)
          module -> Application.put_env(:zaq, :ingestion_data_source_bridge_module, module)
        end
      end)

      record = %Record{
        id: "pdf-cleanup-warning",
        kind: :file,
        name: "Cleanup Warning.pdf",
        mime_type: "application/pdf",
        attributes: %{
          "provider" => "google_drive",
          "config_id" => "cfg-cleanup",
          "provider_record_id" => "pdf-cleanup-warning"
        }
      }

      source_record = record |> signed_record() |> RecordSource.to_storage_map()
      job = create_job(%{source_record: source_record})

      cleanup_dir_ref = make_ref()

      expect(Zaq.DocumentProcessorMock, :prepare_file_chunks, fn path, opts ->
        assert File.exists?(path)

        File.rm!(path)
        File.mkdir_p!(path)

        send(self(), {cleanup_dir_ref, path})

        prepare_document(opts[:source_override], opts)
      end)

      log =
        capture_log(fn ->
          assert :ok =
                   IngestWorker.perform(%Oban.Job{
                     args: %{"job_id" => job.id},
                     attempt: 1,
                     max_attempts: 3
                   })
        end)

      assert_receive {^cleanup_dir_ref, cleanup_dir}

      on_exit(fn ->
        File.rm_rf(cleanup_dir)
      end)

      refute log =~ "Failed to remove materialized ingestion file"
      refute File.exists?(cleanup_dir)
      complete_chunk_jobs(job)

      updated = Repo.get!(IngestJob, job.id)
      assert updated.status == "completed"
      assert updated.completed_at != nil
    end

    test "passes canonical source options to preparation for data-source records" do
      original_bridge = Application.get_env(:zaq, :ingestion_data_source_bridge_module)

      Application.put_env(
        :zaq,
        :ingestion_data_source_bridge_module,
        __MODULE__.ExternalDataSourceBridgeStub
      )

      on_exit(fn ->
        case original_bridge do
          nil -> Application.delete_env(:zaq, :ingestion_data_source_bridge_module)
          module -> Application.put_env(:zaq, :ingestion_data_source_bridge_module, module)
        end
      end)

      record = %Record{
        id: "pdf-canonical-source",
        kind: :file,
        name: "Canonical Source.pdf",
        mime_type: "application/pdf",
        attributes: %{
          "provider" => "disk",
          "config_id" => "cfg-disk",
          "provider_record_id" => "pdf-canonical-source"
        }
      }

      source = "data_source/disk/cfg-disk/pdf-canonical-source"

      job =
        create_job(%{source_record: record |> signed_record() |> RecordSource.to_storage_map()})

      expect(Zaq.DocumentProcessorMock, :prepare_file_chunks, fn path, opts ->
        assert File.exists?(path)
        assert opts[:source_override] == source
        assert opts[:document_title] == "pdf-canonical-source.pdf"
        assert opts[:document_metadata]["provider"] == "disk"

        prepare_document(opts[:source_override], opts)
      end)

      assert :ok =
               IngestWorker.perform(%Oban.Job{
                 args: %{"job_id" => job.id},
                 attempt: 1,
                 max_attempts: 3
               })

      assert %Document{} = Document.get_by_source(source)
    end

    test "a first index stays private until independent permission sync imports public sharing" do
      original_bridge = Application.get_env(:zaq, :ingestion_data_source_bridge_module)

      Application.put_env(
        :zaq,
        :ingestion_data_source_bridge_module,
        __MODULE__.ExternalDataSourceBridgeStub
      )

      on_exit(fn ->
        case original_bridge do
          nil -> Application.delete_env(:zaq, :ingestion_data_source_bridge_module)
          module -> Application.put_env(:zaq, :ingestion_data_source_bridge_module, module)
        end
      end)

      {:ok, person} = People.create_person(%{full_name: "Public Storage Reader"})
      everyone_id = Permissions.everyone_team_id()
      source = "data_source/disk/cfg-public/public-file"

      record = %Record{
        id: "public-file",
        kind: :file,
        name: "Public.pdf",
        mime_type: "application/pdf",
        attributes: %{"provider" => "disk", "config_id" => "cfg-public"},
        permissions: [
          %Record{
            id: "public-grant",
            kind: :permission,
            name: "Public",
            attributes: %{
              "type" => "public",
              "target_id" => to_string(everyone_id),
              "access_rights" => ["read"]
            }
          }
        ]
      }

      source_record = record |> signed_record() |> RecordSource.to_storage_map()
      job = create_job(%{source_record: source_record})

      expect(Zaq.DocumentProcessorMock, :prepare_file_chunks, fn _path, opts ->
        assert opts[:source_override] == source

        {:ok, doc, _payloads} = prepared = prepare_document(source, opts, ["Public content"])
        refute Permissions.can?(person, :read, doc)
        prepared
      end)

      assert :ok =
               IngestWorker.perform(%Oban.Job{
                 args: %{"job_id" => job.id},
                 attempt: 1,
                 max_attempts: 3
               })

      complete_chunk_jobs(job)
      doc = Document.get_by_source(source)
      assert Repo.get!(IngestJob, job.id).status == "completed"
      refute Permissions.can?(person, :read, doc)

      expect(Zaq.NodeRouterMock, :dispatch, fn event ->
        assert event.opts[:action] == :data_source_list_permissions
        %{event | response: {:ok, %{records: record.permissions}}}
      end)

      assert :ok =
               Ingestion.sync_data_source_permission_projection(
                 "disk",
                 "cfg-public",
                 ["public-file"],
                 %{
                   node_router: Zaq.NodeRouterMock
                 }
               )

      [permission] = Ingestion.list_document_permissions(doc.id)
      assert permission.team_id == everyone_id
      assert permission.access_rights == ["read"]
      assert Permissions.can?(person, :read, doc)

      assert Ingestion.can_access_file?(source, %{person_id: person.id, role: %{name: "user"}})

      assert Repo.exists?(from c in Chunk, where: c.document_id == ^doc.id)
    end

    test "cancels immediately for structural string errors" do
      job = create_job()

      expect(Zaq.DocumentProcessorMock, :prepare_file_chunks, fn _path, _opts ->
        {:error, "Structural error while storing chunks: :dimension_mismatch"}
      end)

      assert {:cancel, "Structural error while storing chunks: :dimension_mismatch"} =
               IngestWorker.perform(%Oban.Job{
                 args: %{"job_id" => job.id},
                 attempt: 1,
                 max_attempts: 3
               })

      updated = Repo.get!(IngestJob, job.id)
      assert updated.status == "failed"
      assert updated.error =~ "Structural error (not retriable)"
      assert updated.completed_at != nil
    end

    test "cancels immediately for dimension mismatch atom errors" do
      job = create_job()

      expect(Zaq.DocumentProcessorMock, :prepare_file_chunks, fn _path, _opts ->
        {:error, :dimension_mismatch}
      end)

      assert {:cancel, :dimension_mismatch} =
               IngestWorker.perform(%Oban.Job{
                 args: %{"job_id" => job.id},
                 attempt: 1,
                 max_attempts: 3
               })

      updated = Repo.get!(IngestJob, job.id)
      assert updated.status == "failed"
      assert updated.error =~ "Structural error (not retriable): dimension_mismatch"
    end

    test "formats changeset-style error maps for pending retries" do
      job = create_job()
      reason = %{errors: [source: {"can't be blank", [validation: :required]}]}

      expect(Zaq.DocumentProcessorMock, :prepare_file_chunks, fn _path, _opts ->
        {:error, reason}
      end)

      assert {:error, ^reason} =
               IngestWorker.perform(%Oban.Job{
                 args: %{"job_id" => job.id},
                 attempt: 1,
                 max_attempts: 3
               })

      updated = Repo.get!(IngestJob, job.id)
      assert updated.status == "pending"
      assert updated.error =~ "source"
      assert updated.error =~ "can't be blank"
    end

    test "formats generic error terms for final failures" do
      job = create_job()
      reason = {:unexpected, %{stage: :prepare}}

      expect(Zaq.DocumentProcessorMock, :prepare_file_chunks, fn _path, _opts ->
        {:error, reason}
      end)

      assert {:cancel, ^reason} =
               IngestWorker.perform(%Oban.Job{
                 args: %{"job_id" => job.id},
                 attempt: 3,
                 max_attempts: 3
               })

      updated = Repo.get!(IngestJob, job.id)
      assert updated.status == "failed"
      assert updated.error =~ "unexpected"
      assert updated.error =~ "prepare"
    end

    test "prepares chunk child jobs and completes through their worker" do
      original_processor = Application.get_env(:zaq, :document_processor)

      on_exit(fn ->
        _ = :persistent_term.erase({ChunkPipelineProcessor, :document_id})

        if is_nil(original_processor) do
          Application.delete_env(:zaq, :document_processor)
        else
          Application.put_env(:zaq, :document_processor, original_processor)
        end
      end)

      Application.put_env(:zaq, :document_processor, ChunkPipelineProcessor)
      document = create_document()
      :persistent_term.put({ChunkPipelineProcessor, :document_id}, document.id)

      job = create_job()

      assert :ok =
               Oban.Testing.with_testing_mode(:inline, fn ->
                 IngestWorker.perform(%Oban.Job{
                   args: %{"job_id" => job.id},
                   attempt: 1,
                   max_attempts: 3
                 })
               end)

      updated = Repo.get!(IngestJob, job.id)
      assert updated.total_chunks == 2
      assert updated.ingested_chunks == 2
      assert updated.status == "completed"

      chunk_jobs = Repo.all(from(c in IngestChunkJob, where: c.ingest_job_id == ^job.id))
      assert length(chunk_jobs) == 2
      assert Enum.all?(chunk_jobs, &(&1.status == "completed"))
    end

    test "broadcasts prep progress emitted by the processor during preparation" do
      original_processor = Application.get_env(:zaq, :document_processor)

      on_exit(fn ->
        _ = :persistent_term.erase({ChunkPipelineProcessor, :document_id})

        if is_nil(original_processor) do
          Application.delete_env(:zaq, :document_processor)
        else
          Application.put_env(:zaq, :document_processor, original_processor)
        end
      end)

      Application.put_env(:zaq, :document_processor, ChunkPipelineProcessor)
      document = create_document()
      :persistent_term.put({ChunkPipelineProcessor, :document_id}, document.id)

      job = create_job()
      job_id = job.id
      Zaq.Ingestion.subscribe()

      assert :ok =
               IngestWorker.perform(%Oban.Job{
                 args: %{"job_id" => job.id},
                 attempt: 1,
                 max_attempts: 3
               })

      assert_receive {:job_progress, ^job_id,
                      %{"stage" => "image_to_text", "status" => "completed"}}
    end

    test "keeps job pending when attempt is below max" do
      job = create_job()
      Zaq.Ingestion.subscribe()

      expect(Zaq.DocumentProcessorMock, :prepare_file_chunks, fn _path, _opts ->
        {:error, "temporary failure"}
      end)

      assert {:error, "temporary failure"} =
               IngestWorker.perform(%Oban.Job{
                 args: %{"job_id" => job.id},
                 attempt: 1,
                 max_attempts: 3
               })

      job_id = job.id

      updated = Repo.get!(IngestJob, job.id)
      assert updated.status == "pending"
      assert updated.error == "Attempt 1 failed: temporary failure"

      assert_receive {:job_updated, %{id: ^job_id, status: "processing"}}
      assert_receive {:job_updated, %{id: ^job_id, status: "pending"}}
    end

    test "uses unresolved path when resolve_path fails" do
      job = create_job(%{file_path: "../../bad.md"})

      expect(Zaq.DocumentProcessorMock, :prepare_file_chunks, fn path, _opts ->
        assert path == "../../bad.md"
        {:error, :missing}
      end)

      assert {:error, :missing} =
               IngestWorker.perform(%Oban.Job{
                 args: %{"job_id" => job.id},
                 attempt: 1,
                 max_attempts: 3
               })
    end

    test "passes the materialized job path through without resolving volume_name" do
      job = create_job(%{file_path: "report.md", volume_name: "myvol"})

      expect(Zaq.DocumentProcessorMock, :prepare_file_chunks, fn path, opts ->
        assert path == "report.md"
        prepare_document(path, opts)
      end)

      assert :ok =
               IngestWorker.perform(%Oban.Job{
                 args: %{"job_id" => job.id},
                 attempt: 1,
                 max_attempts: 3
               })
    end

    test "uses unresolved relative path when volume resolution fails" do
      original = Application.get_env(:zaq, Zaq.Ingestion)

      on_exit(fn ->
        if is_nil(original) do
          Application.delete_env(:zaq, Zaq.Ingestion)
        else
          Application.put_env(:zaq, Zaq.Ingestion, original)
        end
      end)

      Application.put_env(:zaq, Zaq.Ingestion, volumes: %{})

      job = create_job(%{file_path: "orphan.md", volume_name: "missing-volume"})

      expect(Zaq.DocumentProcessorMock, :prepare_file_chunks, fn path, opts ->
        assert path == "orphan.md"
        prepare_document(path, opts)
      end)

      assert :ok =
               IngestWorker.perform(%Oban.Job{
                 args: %{"job_id" => job.id},
                 attempt: 1,
                 max_attempts: 3
               })
    end

    test "requeues failed final chunk jobs" do
      original_processor = Application.get_env(:zaq, :document_processor)

      on_exit(fn ->
        if is_nil(original_processor) do
          Application.delete_env(:zaq, :document_processor)
        else
          Application.put_env(:zaq, :document_processor, original_processor)
        end
      end)

      Application.put_env(:zaq, :document_processor, ChunkPipelineProcessor)

      document = create_document()

      job =
        create_job(%{
          status: "completed_with_errors",
          document_id: document.id,
          total_chunks: 1,
          failed_chunks: 1,
          failed_chunk_indices: [1],
          completed_at: DateTime.utc_now(),
          error: "1 chunks failed"
        })

      chunk_job =
        %IngestChunkJob{}
        |> IngestChunkJob.changeset(%{
          ingest_job_id: job.id,
          document_id: document.id,
          chunk_index: 1,
          chunk_payload: %{
            "content" => "retry me",
            "metadata" => %{}
          },
          status: "failed_final",
          attempts: 5,
          error: "boom"
        })
        |> Repo.insert!()

      assert :ok =
               Oban.Testing.with_testing_mode(:inline, fn ->
                 IngestWorker.perform(%Oban.Job{
                   args: %{"job_id" => job.id, "retry_failed_chunks" => true},
                   attempt: 1,
                   max_attempts: 3
                 })
               end)

      updated_chunk_job = Repo.get!(IngestChunkJob, chunk_job.id)
      assert updated_chunk_job.status == "completed"
      assert updated_chunk_job.attempts == 1
      assert updated_chunk_job.error == nil

      updated_job = Repo.get!(IngestJob, job.id)
      assert updated_job.status == "completed"
      assert updated_job.completed_at != nil
      assert updated_job.error == nil
    end

    test "converts crashes to retries" do
      job = create_job()

      expect(Zaq.DocumentProcessorMock, :prepare_file_chunks, fn _path, _opts ->
        raise "boom"
      end)

      assert {:error, "boom"} =
               IngestWorker.perform(%Oban.Job{
                 args: %{"job_id" => job.id},
                 attempt: 1,
                 max_attempts: 3
               })

      updated = Repo.get!(IngestJob, job.id)
      assert updated.status == "pending"
      assert updated.error == "Attempt 1 failed: boom"
    end

    test "converts thrown values to retries" do
      job = create_job()

      expect(Zaq.DocumentProcessorMock, :prepare_file_chunks, fn _path, _opts ->
        throw({:halted, :from_test})
      end)

      assert {:error, "{:halted, :from_test}"} =
               IngestWorker.perform(%Oban.Job{
                 args: %{"job_id" => job.id},
                 attempt: 1,
                 max_attempts: 3
               })

      updated = Repo.get!(IngestJob, job.id)
      assert updated.status == "pending"
      assert updated.error == "Attempt 1 failed: {:halted, :from_test}"
    end

    test "backoff scales linearly by attempt" do
      assert IngestWorker.backoff(%Oban.Job{attempt: 1}) == 5
      assert IngestWorker.backoff(%Oban.Job{attempt: 3}) == 15
    end
  end
end
