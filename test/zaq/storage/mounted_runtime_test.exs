defmodule Zaq.Storage.MountedRuntimeTest do
  use Zaq.DataCase, async: true

  alias Zaq.Accounts.People
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Permissions
  alias Zaq.Storage
  alias Zaq.Storage.{EntryCatalog, FileExplorer, Mount, StorageEntry, VolumeConfig}

  defmodule TestConfig do
    def get(:zaq, Zaq.Storage, _default, opts), do: [base_path: Keyword.fetch!(opts, :root)]
  end

  setup do
    root = Path.join(System.tmp_dir!(), "mounted-runtime-#{Ecto.UUID.generate()}")
    File.mkdir_p!(Path.join(root, "first/folder"))
    File.mkdir_p!(Path.join(root, "second/folder"))
    File.write!(Path.join(root, "first/folder/report.md"), "first-root")
    File.write!(Path.join(root, "second/folder/report.md"), "second-root")
    on_exit(fn -> File.rm_rf!(root) end)

    configs =
      for path <- ["first", "second"] do
        %ChannelConfig{}
        |> ChannelConfig.changeset(%{
          name: "#{path}-#{Ecto.UUID.generate()}",
          provider: "disk",
          kind: "data_source",
          enabled: true,
          settings: %{"volumes" => [%{"name" => "docs", "path" => path}]}
        })
        |> Repo.insert!()
      end

    [first_opts, second_opts] =
      Enum.map(configs, fn config ->
        {:ok, opts} =
          VolumeConfig.opts_for_channel_config(config, storage_config: [base_path: root])

        Keyword.merge(opts, config_id: config.id, skip_permissions: true)
      end)

    %{root: root, first_opts: first_opts, second_opts: second_opts}
  end

  test "distinct persisted configurations cannot alias live catalog identities", ctx do
    {:ok, first} = Storage.file_info("docs", "folder/report.md", ctx.first_opts)
    {:ok, second} = Storage.file_info("docs", "folder/report.md", ctx.second_opts)

    refute first.id == second.id
    refute first.parent_id == second.parent_id
    assert EntryCatalog.by_id(first.id).mount_id != nil
    assert EntryCatalog.by_id(second.id).mount_id != nil

    assert {:ok, %{content: "first-root"}} =
             Storage.materialize_document(%{"file_id" => first.id}, ctx.first_opts)

    assert {:ok, %{content: "second-root"}} =
             Storage.materialize_document(%{"file_id" => second.id}, ctx.second_opts)
  end

  test "entry paths and catalog lookups refuse malformed or foreign mounted selectors", ctx do
    {:ok, first} = Storage.file_info("docs", "folder/report.md", ctx.first_opts)
    mount = Repo.get!(Mount, first.mount_id)

    assert {:error, :not_found} = FileExplorer.resolve_entry_path(first, ctx.second_opts)

    assert {:error, :not_found} =
             FileExplorer.resolve_entry_path(
               first,
               Keyword.put(ctx.first_opts, :expected_mount_id, Ecto.UUID.generate())
             )

    assert EntryCatalog.get_active(mount, "../outside") == nil
    assert EntryCatalog.by_id(mount, "not-a-uuid") == nil
    assert {:error, :invalid_volume} = FileExplorer.resolve_mount(nil)
    assert {:error, :invalid_volume} = FileExplorer.resolve_root(nil)
    assert {:error, :invalid_path} = FileExplorer.inspect_root_path("docs", nil, ctx.first_opts)

    assert {:error, :enotdir} =
             FileExplorer.inspect_root_path("docs", "folder/report.md/child", ctx.first_opts)
  end

  test "cross-root UUID access fails before ACL bypass, grants, reads or mutations", ctx do
    {:ok, entry} = Storage.file_info("docs", "folder/report.md", ctx.first_opts)
    {:ok, person} = People.create_person(%{full_name: "Source reader"})
    grant = %{person_id: person.id, access_rights: ["read", "update", "delete", "manage"]}
    {:ok, _} = Storage.grant_document_access(entry.id, grant, ctx.first_opts)
    count = Repo.aggregate(Zaq.Permissions.ResourcePermission, :count)

    operations = [
      fn -> Storage.describe_document(entry.id, ctx.second_opts) end,
      fn -> Storage.materialize_document(%{"file_id" => entry.id}, ctx.second_opts) end,
      fn ->
        Storage.update_document(
          %{"file_id" => entry.id, "content" => "wrong-root"},
          ctx.second_opts
        )
      end,
      fn -> Storage.delete_document(%{"file_id" => entry.id}, ctx.second_opts) end,
      fn -> Storage.list_document_grants(entry.id, ctx.second_opts) end,
      fn -> Storage.grant_document_access(entry.id, grant, ctx.second_opts) end,
      fn -> Storage.replace_document_grants(entry.id, [], ctx.second_opts) end,
      fn -> Storage.update_document_grants(entry.id, [], [grant], ctx.second_opts) end
    ]

    for operation <- operations do
      assert {:error, :not_found} = operation.()
    end

    assert File.read!(Path.join(ctx.root, "first/folder/report.md")) == "first-root"
    assert File.read!(Path.join(ctx.root, "second/folder/report.md")) == "second-root"
    assert Repo.aggregate(Zaq.Permissions.ResourcePermission, :count) == count
  end

  test "unresolved, deleted and unknown UUIDs do not fall back to filesystem paths", ctx do
    {:ok, legacy} = EntryCatalog.ensure("docs", "folder/report.md", :file)
    unknown = Ecto.UUID.generate()
    File.write!(Path.join(ctx.root, unknown), "not-a-source")

    for id <- [legacy.id, unknown] do
      assert {:error, :not_found} = Storage.describe_document(id, ctx.first_opts)

      assert {:error, :not_found} =
               Storage.materialize_document(%{"file_id" => id}, ctx.first_opts)
    end

    {:ok, entry} = Storage.file_info("docs", "folder/report.md", ctx.first_opts)
    assert {:ok, _} = Storage.delete_document(%{"file_id" => entry.id}, ctx.first_opts)
    File.write!(Path.join(ctx.root, "first/folder/report.md"), "replacement")
    assert {:error, :not_found} = Storage.describe_document(entry.id, ctx.first_opts)
    {:ok, replacement} = Storage.file_info("docs", "folder/report.md", ctx.first_opts)
    refute replacement.id == entry.id
  end

  test "changing a root cannot transfer its old UUID or inherited grants", ctx do
    {:ok, folder} = Storage.file_info("docs", "folder", ctx.first_opts)
    {:ok, entry} = Storage.file_info("docs", "folder/report.md", ctx.first_opts)
    {:ok, _} = Permissions.grant_public(%StorageEntry{id: folder.id})

    assert {:ok, _} =
             Storage.describe_document(
               entry.id,
               Keyword.delete(ctx.first_opts, :skip_permissions)
             )

    assert {:error, :not_found} = Storage.describe_document(entry.id, ctx.second_opts)
    {:ok, other} = Storage.file_info("docs", "folder/report.md", ctx.second_opts)

    assert {:error, :unauthorized} =
             Storage.describe_document(
               other.id,
               Keyword.delete(ctx.second_opts, :skip_permissions)
             )

    assert {:ok, _} = Storage.describe_document(entry.id, ctx.first_opts)
  end

  test "root symlink and display aliases reuse one physical source namespace", ctx do
    alias_root = Path.join(ctx.root, "alias")
    File.ln_s!(Path.join(ctx.root, "first"), alias_root)

    opts = [
      storage_config: [base_path: ctx.root, volumes: %{"alias" => alias_root}],
      skip_permissions: true
    ]

    {:ok, first} = Storage.file_info("docs", "folder/report.md", ctx.first_opts)
    {:ok, alias_entry} = Storage.file_info("alias", "folder/report.md", opts)

    assert alias_entry.id == first.id
    assert {:ok, described} = Storage.describe_document(first.id, opts)
    assert described.volume == "alias"
  end

  test "a symlink cannot expose another mounted root as a descendant", ctx do
    File.ln_s!(Path.join(ctx.root, "second"), Path.join(ctx.root, "first/escape"))

    assert {:error, :path_traversal} =
             Storage.file_info("docs", "escape/folder/report.md", ctx.first_opts)

    assert {:error, :path_traversal} =
             Storage.persist_document(
               %{"path" => "docs/escape/folder", "name" => "new.md", "content" => "forged"},
               ctx.first_opts
             )

    refute File.exists?(Path.join(ctx.root, "second/folder/new.md"))
  end

  test "rename and deletion update only the selected mount and preserve UUIDs", ctx do
    {:ok, first} = Storage.file_info("docs", "folder/report.md", ctx.first_opts)
    {:ok, second} = Storage.file_info("docs", "folder/report.md", ctx.second_opts)
    assert :ok = FileExplorer.rename("docs", "folder", "moved", ctx.first_opts)
    assert {:ok, moved} = Storage.describe_document(first.id, ctx.first_opts)
    assert moved.id == first.id
    assert moved.relative_path == "moved/report.md"
    assert {:ok, _} = Storage.describe_document(second.id, ctx.second_opts)
    assert :ok = FileExplorer.delete_directory("docs", "moved", ctx.first_opts)
    assert EntryCatalog.by_id(first.id) == nil
    assert EntryCatalog.by_id(second.id).id == second.id
    assert File.read!(Path.join(ctx.root, "second/folder/report.md")) == "second-root"
  end

  test "a known rename conflict cannot partially overwrite the source content", ctx do
    File.write!(Path.join(ctx.root, "first/folder/occupied.md"), "occupied")
    {:ok, source} = Storage.file_info("docs", "folder/report.md", ctx.first_opts)
    {:ok, occupied} = Storage.file_info("docs", "folder/occupied.md", ctx.first_opts)

    assert {:error, :catalog_conflict} =
             Storage.update_document(
               %{"file_id" => source.id, "name" => "occupied.md", "content" => "changed"},
               ctx.first_opts
             )

    assert File.read!(Path.join(ctx.root, "first/folder/report.md")) == "first-root"
    assert File.read!(Path.join(ctx.root, "first/folder/occupied.md")) == "occupied"
    assert EntryCatalog.by_id(source.id).relative_path == "folder/report.md"
    assert EntryCatalog.by_id(occupied.id).relative_path == "folder/occupied.md"
  end

  test "an invalid content request cannot rename a valid source", ctx do
    {:ok, source} = Storage.file_info("docs", "folder/report.md", ctx.first_opts)

    assert {:error, :invalid_base64} =
             Storage.update_document(
               %{
                 "file_id" => source.id,
                 "name" => "new.md",
                 "content" => "%%%",
                 "encoding" => "base64"
               },
               ctx.first_opts
             )

    assert File.read!(Path.join(ctx.root, "first/folder/report.md")) == "first-root"
    refute File.exists?(Path.join(ctx.root, "first/folder/new.md"))
    assert EntryCatalog.by_id(source.id).relative_path == "folder/report.md"
  end

  test "an undiscovered destination file is not overwritten by a source rename", ctx do
    File.write!(Path.join(ctx.root, "first/folder/undiscovered.md"), "untouched")
    {:ok, source} = Storage.file_info("docs", "folder/report.md", ctx.first_opts)

    assert {:error, :catalog_conflict} =
             Storage.update_document(
               %{"file_id" => source.id, "name" => "undiscovered.md", "content" => "changed"},
               ctx.first_opts
             )

    assert File.read!(Path.join(ctx.root, "first/folder/undiscovered.md")) == "untouched"
    assert File.read!(Path.join(ctx.root, "first/folder/report.md")) == "first-root"
    assert EntryCatalog.by_id(source.id).relative_path == "folder/report.md"
  end

  test "wrong-root parent UUIDs cannot become guessed create, move or search paths", ctx do
    {:ok, foreign_folder} = Storage.file_info("docs", "folder", ctx.second_opts)
    {:ok, source} = Storage.file_info("docs", "folder/report.md", ctx.first_opts)

    assert {:error, :not_found} =
             Storage.persist_document(
               %{"path" => foreign_folder.id, "name" => "new.md", "content" => "wrong"},
               ctx.first_opts
             )

    assert {:error, :not_found} =
             Storage.update_document(
               %{"file_id" => source.id, "path" => foreign_folder.id},
               ctx.first_opts
             )

    assert {:error, :not_found} =
             Storage.search_documents(
               %{"path" => foreign_folder.id, "query" => "report"},
               ctx.first_opts
             )

    assert {:error, :not_found} =
             Storage.list_documents(
               %{"filters" => %{"parent" => foreign_folder.id}},
               ctx.first_opts
             )

    refute File.exists?(Path.join(ctx.root, "first/#{foreign_folder.id}"))
  end

  test "persisted connector disable and root edits are checked before UUID access", ctx do
    {:ok, source} = Storage.file_info("docs", "folder/report.md", ctx.first_opts)
    config_id = Keyword.fetch!(ctx.first_opts, :config_id)
    opts = [config: TestConfig, root: ctx.root, config_id: config_id, skip_permissions: true]
    config = Repo.get!(ChannelConfig, config_id)
    assert {:ok, _} = Storage.describe_document(source.id, opts)

    disabled = config |> ChannelConfig.changeset(%{enabled: false}) |> Repo.update!()
    assert {:error, :disk_channel_config_not_found} = Storage.describe_document(source.id, opts)

    enabled = disabled |> ChannelConfig.changeset(%{enabled: true}) |> Repo.update!()
    assert {:ok, unchanged} = Storage.describe_document(source.id, opts)
    assert unchanged.id == source.id

    enabled
    |> ChannelConfig.changeset(%{
      settings: %{"volumes" => [%{"name" => "docs", "path" => "second"}]}
    })
    |> Repo.update!()

    assert {:error, :not_found} = Storage.describe_document(source.id, opts)
    assert {:ok, replacement} = Storage.describe_document("docs/folder/report.md", opts)
    refute replacement.id == source.id
  end

  test "changing a file into a directory cannot reuse its granted source UUID", ctx do
    {:ok, source} = Storage.file_info("docs", "folder/report.md", ctx.first_opts)
    {:ok, _} = Permissions.grant_public(%StorageEntry{id: source.id})
    path = Path.join(ctx.root, "first/folder/report.md")
    File.rm!(path)
    File.mkdir!(path)
    File.write!(Path.join(path, "child.md"), "must not inherit file grants")

    assert {:error, :source_type_changed} =
             Storage.file_info("docs", "folder/report.md", ctx.first_opts)

    assert {:error, :source_type_changed} =
             Storage.file_info("docs", "folder/report.md/child.md", ctx.first_opts)

    assert EntryCatalog.by_id(source.id).kind == "file"
  end
end
