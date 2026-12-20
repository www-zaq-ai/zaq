defmodule Zaq.Storage.MountUpgrade.ReportTest do
  use Zaq.DataCase, async: true
  use ExUnitProperties

  alias Zaq.Engine.Notifications
  alias Zaq.Engine.Notifications.{AdminReport, NotificationLog}
  alias Zaq.Permissions.ResourcePermission
  alias Zaq.Storage.EntryCatalog
  alias Zaq.Storage.MountUpgrade.{Report, Run}

  test "serializes complete affected facts and separate counts without structs, content or opaque metadata" do
    snapshot = snapshot()
    assert {:ok, report} = Report.build(snapshot)
    assert report.warning?
    assert report.fingerprint =~ ~r/\A[0-9a-f]{64}\z/
    assert report.facts == report.facts |> Jason.encode!() |> Jason.decode!()

    assert report.facts["counts"] == %{
             "affected_tree_count" => 1,
             "affected_entry_count" => 2,
             "orphan_count" => 1,
             "storage_grant_count" => 1,
             "indexed_document_count" => 1,
             "document_grant_count" => 1,
             "preserved_entry_count" => 1
           }

    assert report.body =~ "Affected storage entries: 2"
    assert report.body =~ "Storage grants: 1"
    assert report.body =~ "Indexed documents: 1"
    assert report.body =~ hd(snapshot.entries).id
    assert report.body =~ "deleted.md"
    refute report.body =~ "CLEAN-ONLY"
    refute Jason.encode!(report.facts) =~ "secret-handle"
    refute Jason.encode!(report.facts) =~ "indexed content"
    refute Jason.encode!(report.facts) =~ "do not serialize"
  end

  test "conflict evidence is complete and canonical, and nonreports are invalid" do
    base = snapshot()
    [tree | rest] = base.classification.trees
    ids = Enum.map(base.entries, & &1.id) |> Enum.sort()

    conflict = %{
      relative_path: "folder/report.md",
      entry_ids: Enum.reverse(ids),
      mounted_entry_ids: [hd(ids)]
    }

    tree = %{tree | conflicts: [conflict]}
    input = %{base | classification: %{base.classification | trees: [tree | rest]}}

    assert {:ok, report} = Report.build(input)
    assert Report.valid?(report)

    assert Enum.any?(report.facts["classification"]["trees"], fn fact ->
             fact["conflicts"] == [
               %{
                 "relative_path" => "folder/report.md",
                 "entry_ids" => ids,
                 "mounted_entry_ids" => [hd(ids)]
               }
             ]
           end)

    refute Report.valid?(nil)
    refute Report.valid?(%{})
  end

  test "large unusual filenames and zero-grant entries remain complete in human text and facts" do
    base = snapshot()

    entries =
      for index <- 1..600 do
        %EntryCatalog{
          id: Ecto.UUID.generate(),
          volume: "docs",
          relative_path: "folder/line\n\"<#{index}> résumé.md",
          kind: "file"
        }
      end

    [tree, clean] = base.classification.trees

    snapshot = %{
      base
      | entries: entries ++ [List.last(base.entries)],
        storage_grants: [],
        classification: %{
          base.classification
          | trees: [%{tree | entry_ids: Enum.map(entries, & &1.id)}, clean]
        }
    }

    assert {:ok, report} = Report.build(snapshot)
    assert report.facts["counts"]["affected_entry_count"] == 600
    for entry <- entries, do: assert(report.body =~ entry.id)
    assert length(report.facts["entries"]) == 601
    assert report.body =~ "résumé.md"
  end

  property "fingerprint and full text are invariant to snapshot row order and grant-right order" do
    base = snapshot()
    {:ok, expected} = Report.build(base)

    check all(
            entries <- shuffle(base.entries),
            grants <- shuffle(base.storage_grants),
            trees <- shuffle(base.classification.trees),
            rights <- shuffle(["write", "read"]),
            max_runs: 25
          ) do
      actual = %{
        base
        | entries: entries,
          storage_grants: Enum.map(grants, &%{&1 | access_rights: rights}),
          classification: %{base.classification | trees: trees}
      }

      assert {:ok, ^expected} = Report.build(actual)
    end
  end

  test "source coordinates, current config evidence and grant changes alter the fingerprint" do
    snapshot = snapshot()
    {:ok, original} = Report.build(snapshot)

    changes = [
      %{snapshot | indexed: %{snapshot.indexed | source_fingerprint: String.duplicate("b", 64)}},
      %{snapshot | configs: [%{hd(snapshot.configs) | enabled: false}]},
      %{
        snapshot
        | storage_grants:
            Enum.map(snapshot.storage_grants, &%{&1 | access_rights: ["read", "manage"]})
      }
    ]

    for change <- changes do
      assert {:ok, report} = Report.build(change)
      refute report.fingerprint == original.fingerprint
    end
  end

  test "recording persists original structured facts and Engine intent together; exact retries reuse both" do
    {:ok, report} = Report.build(snapshot())
    assert {:error, :unauthorized} = Run.record(report)
    assert {:error, :unauthorized} = Run.fetch()
    assert {:ok, run} = Run.record(report, skip_permissions: true)
    assert run.producer_key == "storage-mount-identity/v1"
    assert run.facts == report.facts
    assert run.snapshot_fingerprint == report.fingerprint
    intent = Repo.get!(AdminReport, run.admin_report_id)
    assert intent.report_key == run.producer_key
    assert intent.body == report.body
    assert intent.status == "pending"
    assert Repo.aggregate(NotificationLog, :count) == 0
    assert {:ok, same} = Run.record(report, skip_permissions: true)
    assert same.id == run.id
    assert same.admin_report_id == intent.id
    assert {:ok, saved} = Run.fetch(skip_permissions: true)
    assert saved.facts == report.facts
    assert Repo.aggregate(Run, :count) == 1
    assert Repo.aggregate(AdminReport, :count) == 1
  end

  test "a changed rerun cannot replace original report facts or create a second intent" do
    {:ok, report} = Report.build(snapshot())
    {:ok, run} = Run.record(report, skip_permissions: true)
    {:ok, different} = Report.build(%{snapshot() | storage_grants: []})
    assert {:error, :run_key_conflict} = Run.record(different, skip_permissions: true)
    assert Repo.get!(Run, run.id).facts == report.facts
    assert Repo.get!(AdminReport, run.admin_report_id).body == report.body
    assert Repo.aggregate(AdminReport, :count) == 1
  end

  test "inconsistent report fingerprints, text or warning flags cannot create run or intent rows" do
    {:ok, report} = Report.build(snapshot())

    for invalid <- [
          %{report | fingerprint: String.duplicate("0", 64)},
          %{report | body: "truncated"},
          %{report | warning?: false}
        ] do
      assert {:error, :invalid_report} = Run.record(invalid, skip_permissions: true)
    end

    assert Repo.aggregate(Run, :count) == 0
    assert Repo.aggregate(AdminReport, :count) == 0
  end

  test "an Engine intent conflict cannot leave structured facts behind" do
    {:ok, _} =
      Notifications.record_admin_report(
        "storage-mount-identity/v1",
        %{subject: "Original", body: "Immutable original report"},
        skip_permissions: true
      )

    {:ok, report} = Report.build(snapshot())
    assert {:error, :report_key_conflict} = Run.record(report, skip_permissions: true)
    assert Repo.aggregate(Run, :count) == 0
    assert Repo.aggregate(AdminReport, :count) == 1
  end

  test "clean reports record the run without creating a warning intent" do
    snapshot = snapshot()
    [clean] = Enum.filter(snapshot.classification.trees, &(&1.status == :unambiguous))
    entries = Enum.filter(snapshot.entries, &(&1.id in clean.entry_ids))

    snapshot = %{
      snapshot
      | entries: entries,
        storage_grants: [],
        classification: %{snapshot.classification | trees: [clean], orphan_ids: []},
        indexed: %{
          snapshot.indexed
          | documents: [],
            grants: [],
            document_count: 0,
            grant_count: 0
        }
    }

    assert {:ok, report} = Report.build(snapshot)
    refute report.warning?
    assert {:ok, run} = Run.record(report, skip_permissions: true)
    assert run.admin_report_id == nil
    assert Repo.aggregate(AdminReport, :count) == 0
  end

  test "producer rollback removes both run and intent; saved report replay does not rescan grants" do
    {:ok, report} = Report.build(snapshot())

    assert {:error, :producer_failed} =
             Repo.transaction(fn ->
               assert {:ok, _} = Run.record(report, skip_permissions: true)
               Repo.rollback(:producer_failed)
             end)

    assert Repo.aggregate(Run, :count) == 0
    assert Repo.aggregate(AdminReport, :count) == 0
    assert {:ok, run} = Run.record(report, skip_permissions: true)
    assert {:ok, saved} = Run.fetch(skip_permissions: true)
    assert saved.id == run.id
    assert saved.facts["counts"]["storage_grant_count"] == 1
    assert Repo.aggregate(ResourcePermission, :count) == 0
  end

  test "unresolved source evidence is never serialized as a successful report" do
    snapshot = snapshot()

    assert {:error, :unresolved_indexed_sources} =
             Report.build(%{
               snapshot
               | indexed: %{snapshot.indexed | unresolved: [%{document_id: 9}]}
             })
  end

  defp snapshot do
    root = %EntryCatalog{
      id: Ecto.UUID.generate(),
      volume: "docs",
      relative_path: ".",
      kind: "directory"
    }

    file = %EntryCatalog{
      id: Ecto.UUID.generate(),
      volume: "docs",
      relative_path: "deleted.md",
      kind: "file",
      parent_id: root.id,
      deleted_at: ~U[2026-01-01 00:00:00Z]
    }

    clean = %EntryCatalog{
      id: Ecto.UUID.generate(),
      volume: "clean",
      relative_path: ".",
      kind: "directory"
    }

    grant = %ResourcePermission{
      id: 1,
      resource_type: "storage_entry",
      resource_id: root.id,
      person_id: 42,
      access_rights: ["write", "read"],
      source_key: "manual"
    }

    clean_grant = %{grant | id: 2, resource_id: clean.id, source_key: "CLEAN-ONLY"}
    document_grant = %{grant | id: 3, resource_type: "document", resource_id: "7"}

    tree = %{
      volume: "docs",
      entry_ids: [file.id, root.id],
      status: :ambiguous,
      reason: :multiple_roots,
      root_path: nil,
      candidates: [],
      conflicts: []
    }

    clean_tree = %{
      tree
      | volume: "clean",
        entry_ids: [clean.id],
        status: :unambiguous,
        reason: :unique_root,
        root_path: "/roots/clean"
    }

    %{
      entries: [root, file, clean],
      mounts: [],
      paths: [],
      roots: [],
      configs: [
        %{
          id: 42,
          enabled: true,
          archived_at: nil,
          kind: "data_source",
          default_volume: "docs",
          volumes: [%{"name" => "docs", "path" => "one", "password" => "do not serialize"}]
        }
      ],
      classification: %{
        trees: [tree, clean_tree],
        bound_entry_ids: [],
        orphan_ids: [Ecto.UUID.generate()]
      },
      storage_grants: [grant, clean_grant],
      indexed: %{
        documents: [
          %{
            document_id: 7,
            source: "data_source/disk/42/#{file.id}",
            entry_ids: [file.id],
            references: [%{provider: "disk", config_id: "42", file_id: file.id}],
            reasons: [:multiple_roots],
            grant_ids: [3],
            grant_count: 1,
            content: "indexed content",
            materialization_handle: "secret-handle"
          }
        ],
        grants: [document_grant],
        unresolved: [],
        preserved_document_ids: [],
        document_count: 1,
        grant_count: 1,
        source_fingerprint: String.duplicate("a", 64)
      }
    }
  end
end
