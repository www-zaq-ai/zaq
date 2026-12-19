defmodule Zaq.Storage.MountUpgrade.ExecutorTest do
  use Zaq.DataCase, async: false

  alias Zaq.Accounts.People
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Engine.Notifications.{AdminReport, NotificationLog}
  alias Zaq.Ingestion.Document
  alias Zaq.Permissions
  alias Zaq.Permissions.ResourcePermission
  alias Zaq.Storage
  alias Zaq.Storage.{EntryCatalog, Mount, StorageEntry, VolumeConfig}
  alias Zaq.Storage.MountUpgrade.{Executor, Run, Snapshot}

  setup do
    root = Path.join(System.tmp_dir!(), "cutover-#{Ecto.UUID.generate()}")
    for path <- ["one/folder", "two", "clean"], do: File.mkdir_p!(Path.join(root, path))
    File.write!(Path.join(root, "one/folder/report.md"), "retained content")
    File.write!(Path.join(root, "clean/keep.md"), "clean content")
    on_exit(fn -> File.rm_rf!(root) end)
    ambiguous = "ambiguous-#{Ecto.UUID.generate()}"
    clean = "clean-#{Ecto.UUID.generate()}"

    first_config =
      config([%{"name" => ambiguous, "path" => "one"}, %{"name" => clean, "path" => "clean"}])

    config([%{"name" => ambiguous, "path" => "two"}])
    {:ok, source} = EntryCatalog.ensure(ambiguous, "folder/report.md", :file)
    {:ok, kept} = EntryCatalog.ensure(clean, "keep.md", :file)
    {:ok, person} = People.create_person(%{full_name: "Cutover reader"})

    source_grants =
      for entry <- Repo.all(from e in EntryCatalog, where: e.volume == ^ambiguous),
          do: grant(entry.id, person.id)

    clean_grant = grant(kept.id, person.id)

    {:ok, doc} =
      Document.insert_new(%{
        source: "data_source/disk/retired/#{source.id}",
        content: "retained indexed content"
      })

    document_grants = [
      grant(to_string(doc.id), person.id, "document", "manual"),
      grant(to_string(doc.id), person.id, "document", "provider:disk")
    ]

    opts = [
      skip_permissions: true,
      offline: true,
      writers_stopped: true,
      backup_confirmed: true,
      storage_config: [base_path: root],
      deliver: false
    ]

    %{
      root: root,
      ambiguous: ambiguous,
      clean: clean,
      source: source,
      kept: kept,
      source_grants: source_grants,
      clean_grant: clean_grant,
      doc: doc,
      document_grants: document_grants,
      person: person,
      opts: opts,
      first_config: first_config
    }
  end

  test "preview is read-only and apply atomically binds clean trees and removes every affected grant",
       context do
    assert {:ok, preview} = Executor.preview(context.opts)
    assert preview.counts["affected_entry_count"] == 3
    assert Repo.aggregate(Mount, :count) == 0
    assert Repo.aggregate(Run, :count) == 0
    assert {:ok, result} = Executor.execute(preview.fingerprint, context.opts)
    refute result.replayed?
    assert result.publication == {:error, :no_admin_recipients}
    assert result.run.snapshot_fingerprint == preview.fingerprint
    assert EntryCatalog.by_id(context.source.id).mount_id == nil
    kept = EntryCatalog.by_id(context.kept.id)
    assert kept.mount_id != nil

    assert File.stat!(Repo.get!(Mount, kept.mount_id).root_path).inode ==
             File.stat!(Path.join(context.root, "clean")).inode

    assert Enum.all?(
             Repo.all(from e in EntryCatalog, where: e.volume == ^context.clean),
             &(&1.mount_id == kept.mount_id)
           )

    for grant <- context.source_grants ++ context.document_grants,
        do: refute(Repo.get(ResourcePermission, grant.id))

    assert Repo.get!(ResourcePermission, context.clean_grant.id)
    assert Repo.get!(Document, context.doc.id).content == "retained indexed content"
    assert File.read!(Path.join(context.root, "one/folder/report.md")) == "retained content"
    assert Repo.get!(AdminReport, result.run.admin_report_id).body == preview.body
    assert Repo.aggregate(NotificationLog, :count) == 0
    assert {:error, :no_admin_recipients} = Executor.publish_saved(skip_permissions: true)
  end

  test "an embedding producer transaction defers all publication until its outer commit",
       context do
    {:ok, preview} = Executor.preview(context.opts)

    assert {:ok, run_id} =
             Repo.transaction(fn ->
               assert {:ok, result} = Executor.execute(preview.fingerprint, context.opts)
               assert result.publication == :deferred_until_commit

               assert {:error, :report_not_committed} =
                        Executor.publish_saved(skip_permissions: true)

               result.run.id
             end)

    assert Repo.get!(Run, run_id)
    assert Repo.aggregate(NotificationLog, :count) == 0
  end

  test "postcommit Engine publication persists complete BO receipts and exact retries do not duplicate them",
       context do
    admin = admin_fixture()
    {:ok, preview} = Executor.preview(context.opts)
    assert {:ok, result} = Executor.execute(preview.fingerprint, context.opts)
    assert {:ok, %{status: :published}} = result.publication

    [log] =
      Repo.all(from l in NotificationLog, where: l.admin_report_id == ^result.run.admin_report_id)

    assert log.recipient_ref_id == admin.id
    assert log.payload["body"] == preview.body
    assert {:ok, _} = Executor.publish_saved(skip_permissions: true, deliver: false)

    assert Repo.aggregate(
             from(l in NotificationLog, where: l.admin_report_id == ^result.run.admin_report_id),
             :count
           ) == 1
  end

  test "source roots and indexed access are revoked while fresh recovery requires deliberate grants",
       context do
    root =
      Repo.one!(
        from e in EntryCatalog, where: e.volume == ^context.ambiguous and e.relative_path == "."
      )

    {:ok, _} = Permissions.grant_public(%StorageEntry{id: root.id})
    {:ok, _} = Permissions.grant_public(context.doc)
    assert Permissions.can?(nil, :read, %StorageEntry{id: root.id})
    assert Permissions.can?(nil, :read, context.doc)
    assert Permissions.can?(context.person, :read, context.doc)
    {:ok, preview} = Executor.preview(context.opts)
    {:ok, _} = Executor.execute(preview.fingerprint, context.opts)
    refute Permissions.can?(nil, :read, %StorageEntry{id: root.id})
    refute Permissions.can?(nil, :read, context.doc)
    refute Permissions.can?(context.person, :read, context.doc)
    assert Permissions.can?(context.person, :read, %StorageEntry{id: context.kept.id})

    {:ok, runtime_opts} =
      VolumeConfig.opts_for_channel_config(context.first_config,
        storage_config: [base_path: context.root]
      )

    trusted = Keyword.put(runtime_opts, :skip_permissions, true)
    assert {:error, :not_found} = Storage.describe_document(context.source.id, trusted)

    assert {:ok, recovered} =
             Storage.describe_document("#{context.ambiguous}/folder/report.md", trusted)

    refute recovered.id == context.source.id
    assert EntryCatalog.by_id(context.source.id).mount_id == nil
    assert Permissions.list_direct(%StorageEntry{id: recovered.id}) == []
    assert {:error, :unauthorized} = Storage.describe_document(recovered.id, runtime_opts)
    {:ok, _} = Permissions.grant_public(%StorageEntry{id: recovered.id})
    assert {:ok, _} = Storage.describe_document(recovered.id, runtime_opts)
    assert {:error, :not_found} = Storage.describe_document(context.source.id, trusted)
  end

  test "clean tombstone UUIDs and parent links bind together without being revived", context do
    {:ok, removed} = EntryCatalog.ensure(context.clean, "removed.md", :file)
    removed |> change(deleted_at: ~U[2026-01-01 00:00:00Z]) |> Repo.update!()
    {:ok, preview} = Executor.preview(context.opts)
    {:ok, _} = Executor.execute(preview.fingerprint, context.opts)
    bound = Repo.get!(EntryCatalog, removed.id)
    assert bound.id == removed.id
    assert bound.parent_id == removed.parent_id
    assert bound.deleted_at == ~U[2026-01-01 00:00:00Z]
    assert bound.mount_id == EntryCatalog.by_id(context.kept.id).mount_id
  end

  test "exact retries use the saved run instead of reclassifying already-bound or revoked data",
       context do
    {:ok, preview} = Executor.preview(context.opts)
    {:ok, original} = Executor.execute(preview.fingerprint, context.opts)
    File.rm_rf!(Path.join(context.root, "one"))
    assert {:ok, saved_preview} = Executor.preview(context.opts)
    assert saved_preview.run_id == original.run.id
    assert saved_preview.fingerprint == preview.fingerprint
    assert {:ok, replay} = Executor.execute(preview.fingerprint, context.opts)
    assert replay.replayed?
    assert replay.run.id == original.run.id
    assert replay.run.facts == original.run.facts
    assert Repo.aggregate(Run, :count) == 1
    assert Repo.aggregate(AdminReport, :count) == 1
    assert {:error, :snapshot_changed} = Executor.execute(String.duplicate("0", 64), context.opts)
  end

  test "missing trusted context or explicit offline prerequisites refuses before mutation",
       context do
    for key <- [:skip_permissions, :offline, :writers_stopped, :backup_confirmed] do
      opts = Keyword.delete(context.opts, key)
      assert {:error, _reason} = Executor.preview(opts)
      assert {:error, _reason} = Executor.execute(String.duplicate("a", 64), opts)
    end

    assert {:error, :invalid_fingerprint} = Executor.execute("not reviewed", context.opts)
    assert Repo.aggregate(Mount, :count) == 0
    assert Repo.aggregate(Run, :count) == 0
    assert {:error, :unauthorized} = Executor.publish_saved()
  end

  test "changed grant or filesystem evidence aborts rather than applying an obsolete reviewed plan",
       context do
    {:ok, preview} = Executor.preview(context.opts)
    extra = grant(context.source.id, context.person.id, "storage_entry", "late-sync")
    assert {:error, :snapshot_changed} = Executor.execute(preview.fingerprint, context.opts)
    assert Repo.get!(ResourcePermission, extra.id)
    Repo.delete!(extra)
    File.rm!(Path.join(context.root, "clean/keep.md"))
    File.mkdir!(Path.join(context.root, "clean/keep.md"))

    assert {:error, {:unsafe_catalog_path, _id, :kind_changed}} =
             Executor.execute(preview.fingerprint, context.opts)

    assert Repo.aggregate(Mount, :count) == 0
    assert Repo.aggregate(Run, :count) == 0
  end

  test "binding refuses partial tree adoption and preserves all catalog identities", context do
    {:ok, snapshot} = Snapshot.collect(context.opts)
    tree = Enum.find(snapshot.classification.trees, &(&1.volume == context.clean))
    {:ok, mount} = Mount.ensure(tree.root_path)
    assert {:error, :transaction_required} = EntryCatalog.bind_legacy_tree(tree, mount)
    assert {:error, :incomplete_legacy_tree} = bind(%{tree | entry_ids: [context.kept.id]}, mount)
    assert EntryCatalog.by_id(context.kept.id).mount_id == nil
    assert {:ok, 2} = bind(tree, mount)
    assert EntryCatalog.by_id(context.kept.id).mount_id == mount.id
  end

  defp bind(tree, mount) do
    Repo.transaction(fn ->
      case EntryCatalog.bind_legacy_tree(tree, mount) do
        {:ok, count} -> count
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  test "database failure during binding, revocation, intent or run recording rolls back the complete cutover",
       context do
    for {table, operation} <- [
          {"storage_entries", "UPDATE"},
          {"resource_permissions", "DELETE"},
          {"notification_admin_reports", "INSERT"},
          {"storage_mount_upgrade_runs", "INSERT"}
        ] do
      trigger = "cutover_failure_#{String.replace(Ecto.UUID.generate(), "-", "")}"

      Repo.query!(
        "CREATE FUNCTION pg_temp.#{trigger}() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'cutover injection'; END $$"
      )

      Repo.query!(
        "CREATE TRIGGER #{trigger} BEFORE #{operation} ON #{table} FOR EACH ROW EXECUTE FUNCTION pg_temp.#{trigger}()"
      )

      try do
        {:ok, preview} = Executor.preview(context.opts)

        assert_raise Postgrex.Error, ~r/cutover injection/, fn ->
          Executor.execute(preview.fingerprint, context.opts)
        end

        assert Repo.aggregate(Mount, :count) == 0
        assert Repo.aggregate(Run, :count) == 0
        assert Repo.aggregate(AdminReport, :count) == 0
        assert EntryCatalog.by_id(context.kept.id).mount_id == nil

        for grant <- context.source_grants ++ context.document_grants,
            do: assert(Repo.get!(ResourcePermission, grant.id))
      after
        Repo.query!("DROP TRIGGER #{trigger} ON #{table}")
      end
    end
  end

  defp config(volumes) do
    %ChannelConfig{}
    |> ChannelConfig.changeset(%{
      provider: "disk",
      kind: "data_source",
      name: Ecto.UUID.generate(),
      settings: %{"volumes" => volumes}
    })
    |> Repo.insert!()
  end

  defp grant(id, person_id, type \\ "storage_entry", source \\ "manual") do
    %ResourcePermission{}
    |> ResourcePermission.changeset(%{
      resource_type: type,
      resource_id: id,
      person_id: person_id,
      access_rights: ["read"],
      source_key: source
    })
    |> Repo.insert!()
  end
end
