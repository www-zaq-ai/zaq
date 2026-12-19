defmodule Zaq.Storage.MountUpgrade.SnapshotTest do
  use Zaq.DataCase, async: true

  alias Zaq.Accounts.People
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Ingestion.Document
  alias Zaq.Permissions
  alias Zaq.Permissions.ResourcePermission
  alias Zaq.Storage.{EntryCatalog, Mount, StorageEntry}
  alias Zaq.Storage.MountUpgrade.{Report, Run, Snapshot}

  setup do
    root = Path.join(System.tmp_dir!(), "upgrade-snapshot-#{Ecto.UUID.generate()}")
    File.mkdir_p!(Path.join(root, "one/folder"))
    File.mkdir_p!(Path.join(root, "two"))
    File.write!(Path.join(root, "one/folder/report.md"), "retained bytes")
    File.ln_s!("one", Path.join(root, "alias"))
    on_exit(fn -> File.rm_rf!(root) end)
    volume = "snapshot-#{Ecto.UUID.generate()}"
    config = disk_config(volume, "one")
    {:ok, entry} = EntryCatalog.ensure(volume, "folder/report.md", :file)

    %{
      root: root,
      volume: volume,
      disk_config: config,
      entry: entry,
      opts: [storage_config: [base_path: root]]
    }
  end

  test "collects complete clean facts and exact historical source variants without content reads or grant mutation",
       context do
    source = "#{context.volume}/folder/report.md"

    docs = [
      document("data_source/disk/#{context.disk_config.id}/#{context.entry.id}"),
      document("data_source/disk/#{context.disk_config.id}/#{source}"),
      document(source)
    ]

    grant = grant(context.entry.id)
    assert {:ok, snapshot} = Snapshot.collect(context.opts)
    assert [%{status: :unambiguous}] = snapshot.classification.trees
    assert length(snapshot.entries) == 3
    assert length(snapshot.paths) == 3
    assert snapshot.indexed.preserved_document_ids == Enum.sort(Enum.map(docs, & &1.id))
    assert snapshot.indexed.documents == []
    assert Enum.map(snapshot.storage_grants, & &1.id) == [grant.id]
    assert Repo.get!(ResourcePermission, grant.id).access_rights == ["read"]
    assert EntryCatalog.by_id(context.entry.id).mount_id == nil
    assert Repo.aggregate(Mount, :count) == 0
    assert File.read!(Path.join(context.root, "one/folder/report.md")) == "retained bytes"
    assert {:ok, report} = Report.build(snapshot)
    assert {:ok, run} = Run.record(report, skip_permissions: true)
    assert run.admin_report_id == nil
    assert run.facts["indexed"]["preserved_document_ids"] == Enum.sort(Enum.map(docs, & &1.id))
    assert run.facts["counts"]["storage_grant_count"] == 0
  end

  test "includes disabled and archived config contradictions, zero-grant folders and every grant source",
       context do
    second = disk_config(context.volume, "two")

    second
    |> Ecto.Changeset.change(enabled: false, archived_at: ~U[2026-01-01 00:00:00Z])
    |> Repo.update!()

    person_grant = grant(context.entry.id)

    synced =
      grant(context.entry.id, person_id: person_grant.person_id, source_key: "provider-sync")

    doc = document("data_source/disk/absent/#{context.entry.id}")
    doc_grant = grant(to_string(doc.id), resource_type: "document")
    assert {:ok, snapshot} = Snapshot.collect(context.opts)

    assert [%{status: :ambiguous, reason: :multiple_roots, entry_ids: ids}] =
             snapshot.classification.trees

    assert length(ids) == 3
    assert snapshot.paths == []
    assert length(snapshot.configs) == 2
    assert Enum.map(snapshot.storage_grants, & &1.id) == Enum.sort([person_grant.id, synced.id])
    assert [%{document_id: id, grant_count: 1}] = snapshot.indexed.documents
    assert id == doc.id
    assert Enum.map(snapshot.indexed.grants, & &1.id) == [doc_grant.id]
    assert Repo.get!(ResourcePermission, doc_grant.id)
    assert {:ok, report} = Report.build(snapshot)
    assert {:ok, run} = Run.record(report, skip_permissions: true)
    assert is_integer(run.admin_report_id)
    assert run.facts["counts"]["storage_grant_count"] == 2
    assert run.facts["counts"]["document_grant_count"] == 1
    assert run.facts["counts"]["affected_entry_count"] == 3
  end

  test "same-root config aliases are clean and unavailable configured roots remain ambiguous",
       context do
    other = disk_config(context.volume, "alias")
    assert {:ok, snapshot} = Snapshot.collect(context.opts)
    assert [%{status: :unambiguous}] = snapshot.classification.trees

    other
    |> ChannelConfig.changeset(%{
      settings: %{"volumes" => [%{"name" => context.volume, "path" => "missing"}]}
    })
    |> Repo.update!()

    assert {:ok, snapshot} = Snapshot.collect(context.opts)
    assert [%{status: :ambiguous, reason: :unresolved_root}] = snapshot.classification.trees
  end

  test "tombstones, team and Everyone grants remain in the complete snapshot", context do
    {:ok, removed} = EntryCatalog.ensure(context.volume, "removed.md", :file)
    removed |> change(deleted_at: ~U[2026-01-01 00:00:00Z]) |> Repo.update!()
    {:ok, team} = People.create_team(%{name: "Snapshot team #{Ecto.UUID.generate()}"})

    {:ok, team_grant} =
      Permissions.grant(%StorageEntry{id: context.entry.id}, %{
        team_id: team.id,
        source_key: "inherited"
      })

    {:ok, everyone} = Permissions.grant_public(%StorageEntry{id: removed.id})
    assert {:ok, snapshot} = Snapshot.collect(context.opts)

    assert Enum.find(snapshot.entries, &(&1.id == removed.id)).deleted_at ==
             ~U[2026-01-01 00:00:00Z]

    assert Enum.map(snapshot.storage_grants, & &1.id) == Enum.sort([team_grant.id, everyone.id])
  end

  test "missing config evidence makes the complete legacy tree ambiguous without deleting grants",
       context do
    grant = grant(context.entry.id)
    Repo.delete!(context.disk_config)
    assert {:ok, snapshot} = Snapshot.collect(context.opts)
    assert snapshot.configs == []
    assert [%{status: :ambiguous, reason: :missing_root}] = snapshot.classification.trees
    assert Repo.get!(ResourcePermission, grant.id)
  end

  test "reads only volume fields, never encrypted tokens or arbitrary settings", context do
    Repo.query!(
      "UPDATE channel_configs SET token = $1, settings = settings || $2::jsonb WHERE id = $3",
      [
        "deliberately invalid encrypted value",
        %{"password" => "do not load", "arbitrary" => "omit me"},
        context.disk_config.id
      ]
    )

    assert {:ok, snapshot} = Snapshot.collect(context.opts)
    config = hd(snapshot.configs)

    assert Map.keys(config) |> Enum.sort() == [
             :archived_at,
             :default_volume,
             :enabled,
             :id,
             :kind,
             :volumes
           ]

    refute inspect(snapshot) =~ "do not load"
    refute inspect(snapshot) =~ "encrypted value"
    refute inspect(snapshot) =~ "omit me"
  end

  test "dangling storage grants and missing indexed UUIDs share explicit orphan classification",
       context do
    absent_grant_id = Ecto.UUID.generate()
    indexed_id = Ecto.UUID.generate()
    grant(absent_grant_id)
    doc = document("data_source/disk/removed/#{indexed_id}")
    assert {:ok, snapshot} = Snapshot.collect(context.opts)
    assert snapshot.classification.orphan_ids == Enum.sort([absent_grant_id, indexed_id])

    assert [%{document_id: id, reasons: [:orphan_identity], grant_count: 0}] =
             snapshot.indexed.documents

    assert id == doc.id
    assert snapshot.indexed.unresolved == []
  end

  test "an empty catalog still inventories orphan references and grants", context do
    for entry <-
          Enum.sort_by(
            Repo.all(EntryCatalog),
            &if(&1.relative_path == ".", do: 0, else: length(Path.split(&1.relative_path))),
            :desc
          ),
        do: Repo.delete!(entry)

    orphan = Ecto.UUID.generate()
    doc = document("data_source/disk/gone/#{orphan}")
    assert {:ok, snapshot} = Snapshot.collect(context.opts)
    assert snapshot.entries == []
    assert snapshot.classification.orphan_ids == [orphan]
    assert [%{document_id: id}] = snapshot.indexed.documents
    assert id == doc.id
  end

  test "unsupported path references and diagnostics attached to affected rows refuse a complete plan",
       context do
    doc = document("data_source/disk/#{context.disk_config.id}/report.md")
    assert {:error, {:unresolved_indexed_sources, [row]}} = Snapshot.collect(context.opts)
    assert row.document_id == doc.id
    Repo.delete!(doc)
    disk_config(context.volume, "two")

    doc =
      document("data_source/disk/#{context.disk_config.id}/#{context.entry.id}", %{
        "provider" => "disk"
      })

    assert {:error, {:unresolved_indexed_sources, [row]}} = Snapshot.collect(context.opts)
    assert row.document_id == doc.id
    assert :invalid_source_metadata in row.reasons
  end

  test "malformed persisted Disk config or non-UUID grant identity cannot look like clean success",
       context do
    Repo.query!("UPDATE channel_configs SET settings = $1::jsonb WHERE id = $2", [
      %{"volumes" => "damaged"},
      context.disk_config.id
    ])

    assert {:error, {:invalid_disk_config, id}} = Snapshot.collect(context.opts)
    assert id == context.disk_config.id
    Repo.delete!(context.disk_config)
    grant("legacy/path.md")

    assert {:error, {:invalid_catalog_snapshot, :invalid_orphan_identity}} =
             Snapshot.collect(context.opts)
  end

  test "bound IDs remain preserved but display labels do not certify old path references",
       context do
    {:ok, mount} = Mount.ensure(Path.join(context.root, "two"))
    {:ok, bound} = EntryCatalog.ensure(mount, "retired-label", "old.md", :file)
    document("data_source/disk/gone/#{bound.id}")
    assert {:ok, snapshot} = Snapshot.collect(context.opts)
    assert bound.id in snapshot.classification.bound_entry_ids
    document("retired-label/old.md")
    assert {:error, {:unresolved_indexed_sources, [_]}} = Snapshot.collect(context.opts)
  end

  defp disk_config(volume, path) do
    %ChannelConfig{}
    |> ChannelConfig.changeset(%{
      provider: "disk",
      kind: "data_source",
      name: Ecto.UUID.generate(),
      settings: %{"volumes" => [%{"name" => volume, "path" => path}]}
    })
    |> Repo.insert!()
  end

  defp document(source, metadata \\ %{}) do
    {:ok, doc} =
      Document.insert_new(%{source: source, metadata: metadata, content: "retained index"})

    doc
  end

  defp grant(id, attrs \\ []) do
    attrs = Map.new(attrs)

    person_id =
      Map.get_lazy(attrs, :person_id, fn ->
        {:ok, person} = People.create_person(%{full_name: "Snapshot reader"})
        person.id
      end)

    %ResourcePermission{}
    |> ResourcePermission.changeset(
      Map.merge(
        %{
          resource_type: "storage_entry",
          resource_id: id,
          person_id: person_id,
          access_rights: ["read"]
        },
        attrs
      )
    )
    |> Repo.insert!()
  end
end
