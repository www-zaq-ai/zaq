defmodule Zaq.Storage.MountUpgrade.PathInventoryTest do
  use Zaq.DataCase, async: true
  use ExUnitProperties

  alias Zaq.Storage.{EntryCatalog, FileExplorer, Mount}
  alias Zaq.Storage.MountUpgrade.PathInventory

  setup do
    root = Path.join(System.tmp_dir!(), "upgrade-path-#{Ecto.UUID.generate()}")
    File.mkdir_p!(Path.join(root, "actual/folder"))
    File.mkdir_p!(Path.join(root, "outside"))
    File.write!(Path.join(root, "actual/folder/report.md"), "retained content")
    File.write!(Path.join(root, "outside/private.md"), "outside content")
    File.ln_s!("actual", Path.join(root, "alias"))
    on_exit(fn -> File.rm_rf!(root) end)

    volume = "paths-#{Ecto.UUID.generate()}"
    {:ok, file} = EntryCatalog.ensure(volume, "folder/report.md", :file)
    opts = [storage_config: [base_path: root, volumes: %{volume => Path.join(root, "alias")}]]
    {:ok, physical_root} = FileExplorer.resolve_root(volume, opts)
    entries = Repo.all(from e in EntryCatalog, where: e.volume == ^volume)

    snapshot = %{
      entries: entries,
      mounts: [],
      orphan_ids: [],
      roots: [
        %{volume: volume, config_id: 1, root_path: physical_root, error: nil}
      ]
    }

    %{root: root, volume: volume, catalog_file: file, opts: opts, snapshot: snapshot}
  end

  test "inventories every clean path through physical-root aliases without registering or binding",
       context do
    before_count = Repo.aggregate(Mount, :count)

    assert {:ok, %{classification: %{trees: [tree]}, paths: paths}} =
             PathInventory.inventory(context.snapshot)

    assert tree.status == :unambiguous

    assert Enum.map(paths, & &1.entry_id) ==
             Enum.sort(Enum.map(context.snapshot.entries, & &1.id))

    assert Enum.sort(Enum.map(paths, &{&1.relative_path, &1.kind})) ==
             [{".", :directory}, {"folder", :directory}, {"folder/report.md", :file}]

    assert Enum.all?(paths, &(&1.root_path == tree.root_path))
    assert Repo.aggregate(Mount, :count) == before_count

    assert Enum.all?(
             Repo.all(from e in EntryCatalog, where: e.volume == ^context.volume),
             &is_nil(&1.mount_id)
           )

    assert File.read!(Path.join(context.root, "actual/folder/report.md")) == "retained content"
  end

  test "missing paths including missing ancestors remain explicit, not inferred owners",
       context do
    File.rm!(Path.join(context.root, "actual/folder/report.md"))
    File.rmdir!(Path.join(context.root, "actual/folder"))
    assert {:ok, %{paths: paths}} = PathInventory.inventory(context.snapshot)

    assert Enum.sort(Enum.map(paths, &{&1.relative_path, &1.kind})) ==
             [{".", :directory}, {"folder", :missing}, {"folder/report.md", :missing}]
  end

  test "external symlink escape refuses the whole plan without changing persisted data",
       context do
    replace_file(context, Path.join(context.root, "outside/private.md"))

    assert {:error, {:unsafe_catalog_path, id, :path_traversal}} =
             PathInventory.inventory(context.snapshot)

    assert id == context.catalog_file.id
    assert Repo.aggregate(Mount, :count) == 0
    assert EntryCatalog.by_id(id).mount_id == nil
  end

  test "an in-root symlink is not silently bound under a different canonical path", context do
    File.write!(Path.join(context.root, "actual/other.md"), "another identity")
    replace_file(context, "../other.md")

    assert {:error, {:unsafe_catalog_path, id, :canonical_path_changed}} =
             PathInventory.inventory(context.snapshot)

    assert id == context.catalog_file.id
  end

  test "symlink loops refuse rather than returning partial evidence", context do
    replace_file(context, "report.md")

    assert {:error, {:unsafe_catalog_path, id, :eloop}} =
             PathInventory.inventory(context.snapshot)

    assert id == context.catalog_file.id
  end

  test "a changed verified root is rejected even if its old descriptor still resolves", context do
    old_root = hd(context.snapshot.roots).root_path
    File.rename!(old_root, old_root <> "-moved")
    File.ln_s!(Path.join(context.root, "outside"), old_root)

    assert {:error, {:unsafe_catalog_path, _id, :root_changed}} =
             PathInventory.inventory(context.snapshot)
  end

  test "live kind mismatches refuse, while a tombstone does not assert the current kind",
       context do
    path = Path.join(context.root, "actual/folder/report.md")
    File.rm!(path)
    File.mkdir!(path)

    assert {:error, {:unsafe_catalog_path, id, :kind_changed}} =
             PathInventory.inventory(context.snapshot)

    assert id == context.catalog_file.id

    entries =
      Enum.map(context.snapshot.entries, fn entry ->
        if entry.id == id, do: %{entry | deleted_at: ~U[2026-01-01 00:00:00Z]}, else: entry
      end)

    assert {:ok, %{paths: paths}} =
             PathInventory.inventory(%{context.snapshot | entries: entries})

    assert Enum.find(paths, &(&1.entry_id == id)).kind == :directory
  end

  test "ambiguous trees never produce binding evidence from individually readable paths",
       context do
    other = %{
      hd(context.snapshot.roots)
      | config_id: 2,
        root_path: Path.join(context.root, "outside")
    }

    replace_file(context, Path.join(context.root, "outside/private.md"))
    snapshot = %{context.snapshot | roots: [other | context.snapshot.roots]}

    assert {:ok, %{classification: %{trees: [tree]}, paths: []}} =
             PathInventory.inventory(snapshot)

    assert tree.status == :ambiguous
    assert tree.reason == :multiple_roots
  end

  test "malformed graphs are refused before path inventory", context do
    entries = Enum.reject(context.snapshot.entries, &(&1.relative_path == "."))

    assert {:error, {:invalid_catalog_graph, _id, :missing_parent}} =
             PathInventory.inventory(%{context.snapshot | entries: entries})
  end

  test "read-only root-path inspection reports canonical Unicode spelling and missing paths",
       context do
    decomposed = "re\u0301sume\u0301.md"
    File.write!(Path.join(context.root, "actual/#{decomposed}"), "Unicode")
    normalized = String.normalize(decomposed, :nfc)

    assert {:ok, %{relative_path: ^normalized, kind: :file}} =
             FileExplorer.inspect_root_path(context.volume, normalized, context.opts)

    {:ok, unicode_entry} = EntryCatalog.ensure(context.volume, normalized, :file)
    snapshot = %{context.snapshot | entries: [unicode_entry | context.snapshot.entries]}
    assert {:ok, %{paths: paths}} = PathInventory.inventory(snapshot)
    assert Enum.find(paths, &(&1.entry_id == unicode_entry.id)).relative_path == normalized

    assert {:ok, %{relative_path: "absent/child.md", kind: :missing}} =
             FileExplorer.inspect_root_path(context.volume, "absent/child.md", context.opts)

    for path <- ["../outside/private.md", "folder/../../outside/private.md"] do
      assert {:error, :path_traversal} =
               FileExplorer.inspect_root_path(context.volume, path, context.opts)
    end

    for path <- [nil, <<255>>, "bad\0path"] do
      assert {:error, :invalid_path} =
               FileExplorer.inspect_root_path(context.volume, path, context.opts)
    end

    assert Repo.aggregate(Mount, :count) == 0
  end

  test "path inspection does not mistake a non-directory ancestor for missing content", context do
    File.write!(Path.join(context.root, "actual/blocked"), "not a directory")

    assert {:error, :enotdir} =
             FileExplorer.inspect_root_path(context.volume, "blocked/child.md", context.opts)
  end

  test "tombstones still require safe canonical containment", context do
    replace_file(context, Path.join(context.root, "outside/private.md"))
    id = context.catalog_file.id

    entries =
      Enum.map(context.snapshot.entries, fn entry ->
        if entry.id == id, do: %{entry | deleted_at: ~U[2026-01-01 00:00:00Z]}, else: entry
      end)

    assert {:error, {:unsafe_catalog_path, ^id, :path_traversal}} =
             PathInventory.inventory(%{context.snapshot | entries: entries})
  end

  test "already-bound identities and orphan UUIDs never acquire new path evidence", context do
    {:ok, mount} = Mount.ensure(Path.join(context.root, "outside"))
    {:ok, bound} = EntryCatalog.ensure(mount, context.volume, ".", :directory)
    orphan = Ecto.UUID.generate()

    snapshot = %{
      context.snapshot
      | entries: [bound | context.snapshot.entries],
        mounts: [mount],
        orphan_ids: [orphan]
    }

    assert {:ok, %{classification: classification, paths: paths}} =
             PathInventory.inventory(snapshot)

    assert classification.bound_entry_ids == [bound.id]
    assert classification.orphan_ids == [orphan]
    refute Enum.any?(paths, &(&1.entry_id in [bound.id, orphan]))
    assert EntryCatalog.by_id(bound.id).mount_id == mount.id
  end

  property "complete path evidence is independent of catalog and root candidate order", context do
    roots = [hd(context.snapshot.roots), %{hd(context.snapshot.roots) | config_id: 2}]
    {:ok, expected} = PathInventory.inventory(%{context.snapshot | roots: roots})

    check all(
            entries <- shuffle(context.snapshot.entries),
            candidates <- shuffle(roots),
            max_runs: 20
          ) do
      assert {:ok, ^expected} =
               PathInventory.inventory(%{context.snapshot | entries: entries, roots: candidates})
    end
  end

  defp replace_file(context, target) do
    path = Path.join(context.root, "actual/folder/report.md")
    File.rm!(path)
    File.ln_s!(target, path)
  end
end
