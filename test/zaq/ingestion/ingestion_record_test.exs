defmodule Zaq.Ingestion.RecordIngestionTest do
  use Zaq.DataCase, async: false
  use ExUnitProperties

  import Mox
  import ExUnit.CaptureLog

  alias Zaq.AccountsFixtures
  alias Zaq.Agent.Tools.ActionContract
  alias Zaq.Agent.Tools.Ingestion.IndexDocument
  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Ingestion
  alias Zaq.Ingestion.Document
  alias Zaq.Ingestion.IngestJob
  alias Zaq.Repo

  setup do
    tmp_dir =
      Path.join(System.tmp_dir!(), "ingestion_record_#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(tmp_dir, "docs"))
    File.write!(Path.join(tmp_dir, "docs/readme.md"), "# Readme")

    previous = Application.get_env(:zaq, Zaq.Ingestion)

    Application.put_env(:zaq, Zaq.Ingestion,
      base_path: tmp_dir,
      volumes: %{"docs" => Path.join(tmp_dir, "docs")}
    )

    on_exit(fn ->
      Application.put_env(:zaq, Zaq.Ingestion, previous || [])
      File.rm_rf!(tmp_dir)
    end)

    %{tmp_dir: tmp_dir}
  end

  setup :verify_on_exit!

  test "indexing rejects empty and unsupported selections without creating jobs" do
    user = AccountsFixtures.super_admin_fixture(%{must_change_password: false})
    context = %{actor: %{user_id: user.id}}
    queued = Repo.aggregate(Oban.Job, :count)

    for selection <- [
          %{records: []},
          %{record: %Record{id: "permission-1", kind: :permission}},
          %{record: %Record{id: "unsigned", kind: :file, path: "/tmp/unsigned.md"}}
        ] do
      params = Map.put(selection, :attempt_id, Ecto.UUID.generate())
      assert {:error, _reason} = ActionContract.execute(IndexDocument, params, context)
    end

    refute Repo.exists?(IngestJob)
    assert Repo.aggregate(Oban.Job, :count) == queued
  end

  property "watch ingestion preserves signed canonical projections across persistence" do
    check all(
            id <- string(:alphanumeric, min_length: 1, max_length: 30),
            projection <- member_of([:json, :atom]),
            permission_state <- member_of([:not_loaded, :empty, :loaded]),
            max_runs: 20
          ) do
      config_id = "watch-config-#{System.unique_integer([:positive])}"

      {:ok, permission} =
        Provenance.seal(%Record{
          id: "reader",
          kind: :permission,
          attributes: %{
            "principal" => %{"channel" => "email", "identifier" => "reader@example.test"},
            "access_rights" => ["read"]
          }
        })

      permissions =
        case permission_state do
          :not_loaded -> nil
          :empty -> []
          :loaded -> [permission]
        end

      {:ok, record} =
        Provenance.seal(
          %Record{
            id: id,
            kind: :file,
            name: "Changed.md",
            parent_id: "watched-folder",
            parent_ids: ["watched-folder"],
            permissions: permissions,
            materialization_handle: "preserve-opaque-handle",
            attributes: %{"provider" => "google_drive", "config_id" => config_id}
          },
          %{"provider" => "google_drive", "config_id" => config_id}
        )

      {:ok, _} =
        Document.create(%{
          source: "data_source/google_drive/#{config_id}/#{id}",
          watch_status: "watched"
        })

      map =
        if projection == :json,
          do: Jason.decode!(Jason.encode!(record)),
          else: Map.from_struct(record)

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:ok, %{root_job_id: id, removed: 0}} =
                 Ingestion.process_data_source_changes(%{
                   provider: "google_drive",
                   config_id: config_id,
                   signals: [%{record: map, change_type: :updated}]
                 })

        stored = Repo.get_by!(IngestJob, root_job_id: id).source_record
        assert {:ok, restored} = Record.from_map(stored)
        assert {:ok, ref} = Provenance.without_materialization_handle(record.provenance_ref)
        assert restored.provenance_ref == ref
        assert is_nil(restored.materialization_handle)
        assert restored.permissions == permissions
        assert restored.parent_id == record.parent_id
        assert restored.parent_ids == record.parent_ids
      end)
    end
  end

  property "watch maps with invalid provenance never become ingestion jobs" do
    check all(
            id <- string(:alphanumeric, min_length: 1, max_length: 20),
            mutation <- member_of([:identity, :permissions, :signature, :missing]),
            max_runs: 20
          ) do
      config_id = "watch-config-#{System.unique_integer([:positive])}"

      {:ok, record} =
        Provenance.seal(%Record{id: id, kind: :file, permissions: nil})

      map = Jason.decode!(Jason.encode!(record))

      map =
        case mutation do
          :identity -> Map.put(map, "id", id <> "-tampered")
          :permissions -> Map.put(map, "permissions", [])
          :signature -> Map.put(map, "provenance_ref", "invalid")
          :missing -> Map.put(map, "provenance_ref", nil)
        end

      {:ok, _} =
        Document.create(%{
          source: "data_source/google_drive/#{config_id}/#{map["id"]}",
          watch_status: "watched"
        })

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:ok, %{root_job_id: nil, removed: 0}} =
                 Ingestion.process_data_source_changes(%{
                   provider: "google_drive",
                   config_id: config_id,
                   records: [map]
                 })

        assert Repo.aggregate(IngestJob, :count) == 0
      end)
    end
  end

  test "rejected canonical maps log identity and reason without sensitive projections" do
    for map <- [
          %{id: "rejected-watch", kind: :file, provenance_ref: "private-token"},
          %{"id" => "rejected-watch", "kind" => "file", "provenance_ref" => "private-token"}
        ] do
      log =
        capture_log(fn ->
          assert {:ok, %{root_job_id: nil, removed: 0}} =
                   Ingestion.process_data_source_changes(%{
                     records: [Map.put(map, "raw", %{"secret" => "private-payload"})]
                   })
        end)

      assert log =~ "[warning]"
      assert log =~ "Rejected data-source record id=\"rejected-watch\""
      assert log =~ "reason=:invalid_record_provenance"
      refute log =~ "private-token"
      refute log =~ "private-payload"
      assert Repo.aggregate(IngestJob, :count) == 0
    end
  end

  property "rejection diagnostics bound and escape untrusted identifiers" do
    check all(id <- binary(min_length: 129, max_length: 512), max_runs: 20) do
      log =
        capture_log(fn ->
          assert {:ok, %{root_job_id: nil, removed: 0}} =
                   Ingestion.process_data_source_changes(%{
                     records: [%{id: id, kind: :file, provenance_ref: nil}]
                   })
        end)

      assert log =~ "Rejected data-source record"
      assert log =~ "reason=:missing_record_provenance"
      assert byte_size(log) < 2_000
      assert length(String.split(String.trim(log), "\n")) == 1
    end
  end

  test "unsigned JSON tombstones still delete only watched documents" do
    for status <- ["watched", "unwatched"] do
      id = "removed-#{status}"

      {:ok, document} =
        Document.insert_new(%{
          source: "data_source/google_drive/watch-config/#{id}",
          watch_status: status
        })

      tombstone = %Record{id: id, kind: :file, change_type: :deleted, lifecycle_state: :deleted}
      removed = if status == "watched", do: 1, else: 0

      assert {:ok, %{root_job_id: nil, removed: ^removed}} =
               Ingestion.process_data_source_changes(%{
                 provider: "google_drive",
                 config_id: "watch-config",
                 signals: [%{removed?: true, record: Jason.decode!(Jason.encode!(tombstone))}]
               })

      assert is_nil(Repo.get(Document, document.id)) == (status == "watched")
    end
  end
end
