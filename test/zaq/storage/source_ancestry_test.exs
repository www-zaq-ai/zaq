defmodule Zaq.Storage.SourceAncestryTest do
  use Zaq.DataCase, async: true

  alias Zaq.Accounts.People
  alias Zaq.Channels.DataSourceBridge
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Event
  alias Zaq.NodeRouter
  alias Zaq.Permissions
  alias Zaq.Storage
  alias Zaq.Storage.{EntryCatalog, Mount, StorageEntry, VolumeConfig}

  setup do
    base = VolumeConfig.base_path()
    folder = "trusted-ancestry-#{Ecto.UUID.generate()}"
    root = Path.join(base, folder)

    for dir <- ["one/folder/sub", "one/destination", "two/folder/sub"],
        do: File.mkdir_p!(Path.join(root, dir))

    for dir <- ["one", "two"],
        do: File.write!(Path.join(root, "#{dir}/folder/sub/report.md"), "#{dir} bytes")

    File.ln_s!("one", Path.join(root, "alias"))
    on_exit(fn -> File.rm_rf!(root) end)

    configs =
      for volumes <- [
            [
              %{"name" => "docs", "path" => "#{folder}/one"},
              %{"name" => "alias", "path" => "#{folder}/alias"}
            ],
            [%{"name" => "docs", "path" => "#{folder}/two"}]
          ] do
        %ChannelConfig{}
        |> ChannelConfig.changeset(%{
          provider: "disk",
          kind: "data_source",
          name: Ecto.UUID.generate(),
          settings: %{"volumes" => volumes}
        })
        |> Repo.insert!()
      end

    [first, second] = configs
    {:ok, opts} = VolumeConfig.opts_for_channel_config(first)
    {:ok, other_opts} = VolumeConfig.opts_for_channel_config(second)
    trusted = Keyword.put(opts, :skip_permissions, true)
    {:ok, file} = Storage.file_info("docs", "folder/sub/report.md", trusted)

    {:ok, other} =
      Storage.file_info(
        "docs",
        "folder/sub/report.md",
        Keyword.put(other_opts, :skip_permissions, true)
      )

    %{
      ancestry: %{
        root: root,
        first: first,
        second: second,
        opts: opts,
        trusted: trusted,
        other_opts: Keyword.put(other_opts, :skip_permissions, true),
        file: file,
        other: other
      }
    }
  end

  test "read-only source proof uses the exact ACL UUID and complete nearest-parent-first chain",
       %{ancestry: context} do
    mounts_before = Repo.aggregate(Mount, :count)
    entries_before = Repo.aggregate(EntryCatalog, :count)
    assert {:ok, proof} = Storage.source_ancestry(context.file.id, context.trusted)
    assert proof.resource == {"storage_entry", context.file.id}
    assert proof.entry.id == context.file.id
    assert proof.entry.parent_revision == proof.parent_revision
    assert length(proof.ancestors) == 3
    assert hd(proof.ancestors) == {"storage_entry", context.file.parent_id}
    [{_, root_id}] = Enum.take(proof.ancestors, -1)
    assert EntryCatalog.by_id(root_id).relative_path == "."
    assert Repo.aggregate(Mount, :count) == mounts_before
    assert Repo.aggregate(EntryCatalog, :count) == entries_before
    assert {:ok, root} = Storage.source_ancestry(root_id, context.trusted)
    assert root.ancestors == []
    assert root.entry.type == :directory
    assert {:ok, folder} = Storage.source_ancestry(context.file.parent_id, context.trusted)
    assert length(folder.ancestors) == 2
  end

  test "display aliases of a verified root keep identity and revision without registering a namespace",
       %{ancestry: context} do
    {:ok, original} = Storage.source_ancestry(context.file.id, context.trusted)
    storage_config = context.trusted[:storage_config]

    aliases =
      Keyword.put(storage_config, :volumes, %{"renamed-label" => Path.join(context.root, "alias")})

    opts = Keyword.put(context.trusted, :storage_config, aliases)
    before_count = Repo.aggregate(Mount, :count)
    assert {:ok, aliased} = Storage.source_ancestry(context.file.id, opts)
    assert aliased.resource == original.resource
    assert aliased.parent_revision == original.parent_revision
    assert aliased.entry.volume == "renamed-label"
    assert Repo.aggregate(Mount, :count) == before_count
  end

  test "wrong-root, unbound, deleted, unknown and path identities cannot become source proof even with bypass",
       %{ancestry: context} do
    {:ok, legacy} = EntryCatalog.ensure("legacy-#{Ecto.UUID.generate()}", "report.md", :file)

    for id <- [context.file.id, legacy.id, Ecto.UUID.generate()] do
      assert {:error, :not_found} = Storage.source_ancestry(id, context.other_opts)
    end

    for path <- ["docs/folder/sub/report.md", "docs", "../escape"] do
      assert {:error, :invalid_source_identity} = Storage.source_ancestry(path, context.trusted)
    end

    Repo.get!(EntryCatalog, context.file.id)
    |> change(deleted_at: ~U[2026-01-01 00:00:00Z])
    |> Repo.update!()

    assert {:error, :not_found} = Storage.source_ancestry(context.file.id, context.trusted)
    assert Repo.get!(EntryCatalog, legacy.id).mount_id == nil
  end

  test "missing or canonically remapped filesystem paths refuse rather than repairing catalog identity",
       %{ancestry: context} do
    path = Path.join(context.root, "one/folder/sub/report.md")
    File.rm!(path)
    assert {:error, :not_found} = Storage.source_ancestry(context.file.id, context.trusted)
    File.write!(Path.join(context.root, "one/other.md"), "other identity")
    File.ln_s!("../../other.md", path)
    assert {:error, :not_found} = Storage.source_ancestry(context.file.id, context.trusted)
    assert EntryCatalog.by_id(context.file.id).relative_path == "folder/sub/report.md"
  end

  test "strict source reads reject catalog corruption without healing it through discovery", %{
    ancestry: context
  } do
    parent = Repo.get!(EntryCatalog, context.file.parent_id)
    parent |> change(kind: "file") |> Repo.update!()
    assert {:error, :invalid_ancestry} = Storage.source_ancestry(context.file.id, context.trusted)
    assert Repo.get!(EntryCatalog, parent.id).kind == "file"
    parent |> change(kind: "directory", parent_id: context.file.id) |> Repo.update!()
    assert {:error, :invalid_ancestry} = Storage.source_ancestry(context.file.id, context.trusted)
    assert Repo.get!(EntryCatalog, parent.id).parent_id == context.file.id
  end

  test "ordinary read ACLs remain independent of structural proof and nil identity is never elevated",
       %{ancestry: context} do
    assert {:error, :unauthorized} = Storage.source_ancestry(context.file.id, context.opts)
    {:ok, reader} = People.create_person(%{full_name: "Ancestry reader"})
    {:ok, grant} = Permissions.grant(%StorageEntry{id: context.file.id}, %{person_id: reader.id})
    actor_opts = Keyword.put(context.opts, :actor, %{person_id: reader.id})
    assert {:ok, proof} = Storage.source_ancestry(context.file.id, actor_opts)
    assert proof.resource == {grant.resource_type, grant.resource_id}
    assert {:error, :unauthorized} = Storage.source_ancestry(context.file.id, context.opts)
    {:ok, _} = Permissions.grant_public(%StorageEntry{id: context.file.parent_id})
    assert {:ok, _} = Storage.source_ancestry(context.file.id, context.opts)
  end

  test "same-parent rename keeps revision and moving an ancestor invalidates a descendant without changing its UUID",
       %{ancestry: context} do
    {:ok, original} = Storage.source_ancestry(context.file.id, context.trusted)

    assert :ok =
             Storage.rename_entry(
               "docs",
               "folder/sub/report.md",
               "folder/sub/renamed.md",
               context.trusted
             )

    assert {:ok, renamed} = Storage.source_ancestry(context.file.id, context.trusted)
    assert renamed.parent_revision == original.parent_revision
    {:ok, _} = Storage.file_info("docs", "destination", context.trusted)
    assert :ok = Storage.rename_entry("docs", "folder", "destination/folder", context.trusted)
    assert {:ok, moved} = Storage.source_ancestry(context.file.id, context.trusted)
    assert moved.entry.id == context.file.id
    assert moved.entry.parent_id == context.file.parent_id
    refute moved.parent_revision == original.parent_revision
  end

  test "routed source proof seals provider/config, direct parents and current revision while the handle stays opaque",
       %{ancestry: context} do
    Phoenix.PubSub.subscribe(Zaq.PubSub, "node_router:events")
    {:ok, _} = Permissions.grant_public(%StorageEntry{id: context.file.id})

    event =
      Event.new(
        %{
          provider: "disk",
          params: %{"config_id" => context.first.id, "file_id" => context.file.id}
        },
        :channels,
        opts: [action: :data_source_ancestry, confidential: true]
      )

    assert %Event{response: {:ok, proof}} = NodeRouter.dispatch(event)
    assert proof.resource == {"storage_entry", context.file.id}
    assert {:ok, source} = Provenance.verify_source(proof.record)
    assert source["provider"] == "disk"
    assert source["config_id"] == to_string(context.first.id)
    assert source["provider_record_id"] == context.file.id
    assert source["parent_ids"] == [context.file.parent_id]
    assert source["parent_revision"] == proof.parent_revision
    assert source["materialization_handle"] == proof.record.materialization_handle
    assert is_binary(proof.record.materialization_handle)
    id = context.file.id
    refute_received {:node_router_event, %Event{request: %{file_id: ^id}}}
    {:ok, _} = Storage.file_info("docs", "destination", context.trusted)
    assert :ok = Storage.rename_entry("docs", "folder", "destination/folder", context.trusted)

    assert {:ok, current} =
             DataSourceBridge.source_ancestry("disk", %{
               "config_id" => context.first.id,
               "file_id" => id
             })

    assert {:ok, still_signed_snapshot} = Provenance.verify_source(proof.record)
    assert still_signed_snapshot["parent_revision"] == proof.parent_revision
    refute current.parent_revision == proof.parent_revision
  end

  test "an external provider without the optional source capability returns unsupported" do
    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        provider: "sharepoint",
        kind: "data_source",
        name: Ecto.UUID.generate(),
        enabled: true
      })
      |> Repo.insert!()

    assert {:error, :unsupported} =
             DataSourceBridge.source_ancestry("sharepoint", %{
               "config_id" => config.id,
               "file_id" => "provider-native-id"
             })
  end

  test "source routing cannot smuggle permission bypass through provider params or cross configured roots",
       %{ancestry: context} do
    params = %{
      "config_id" => context.first.id,
      "file_id" => context.file.id,
      "skip_permissions" => true
    }

    assert {:error, :unauthorized} = DataSourceBridge.source_ancestry("disk", params)
    params = %{params | "config_id" => context.second.id}

    assert {:error, :not_found} =
             DataSourceBridge.source_ancestry("disk", params, %{skip_permissions: true})

    context.first |> ChannelConfig.changeset(%{enabled: false}) |> Repo.update!()

    assert {:error, {:channel_disabled, "disk"}} =
             DataSourceBridge.source_ancestry(
               "disk",
               %{params | "config_id" => context.first.id},
               %{skip_permissions: true}
             )
  end
end
