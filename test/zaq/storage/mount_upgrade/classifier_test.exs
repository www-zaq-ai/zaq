defmodule Zaq.Storage.MountUpgrade.ClassifierTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Storage.{EntryCatalog, Mount}
  alias Zaq.Storage.MountUpgrade.Classifier

  test "one resolved root classifies the complete legacy tree without losing tombstones or grant-free folders" do
    entries = tree("docs")

    assert {:ok, %{trees: [classified], bound_entry_ids: [], orphan_ids: []}} =
             Classifier.classify(snapshot(entries, [candidate("docs", "/roots/one")]))

    assert classified.status == :unambiguous
    assert classified.reason == :unique_root
    assert classified.root_path == "/roots/one"
    assert classified.entry_ids == Enum.sort(Enum.map(entries, & &1.id))
    assert classified.conflicts == []
  end

  test "multiple configs resolving to one physical root are aliases, not competing owners" do
    roots = [candidate("docs", "/roots/one", 1), candidate("docs", "/roots/one", 2)]

    assert {:ok, %{trees: [classified]}} =
             Classifier.classify(snapshot(tree("docs"), roots ++ roots))

    assert classified.status == :unambiguous
    assert Enum.map(classified.candidates, & &1.config_id) == [1, 2]
  end

  test "multiple physical roots, unresolved roots and missing roots classify whole trees as ambiguous" do
    entries = tree("docs")

    cases = [
      {[candidate("docs", "/roots/one"), candidate("docs", "/roots/two", 2)], :multiple_roots},
      {[candidate("docs", "/roots/one"), %{candidate("docs", nil, 2) | error: :enoent}],
       :unresolved_root},
      {[], :missing_root}
    ]

    for {roots, reason} <- cases do
      assert {:ok, %{trees: [classified]}} = Classifier.classify(snapshot(entries, roots))
      assert classified.status == :ambiguous
      assert classified.reason == reason
      assert classified.root_path == nil
      assert classified.entry_ids == Enum.sort(Enum.map(entries, & &1.id))
    end
  end

  test "nested declared roots remain distinct namespaces rather than inferred aliases" do
    roots = [candidate("outer", "/roots/all"), candidate("inner", "/roots/all/nested", 2)]

    assert {:ok, %{trees: trees}} =
             Classifier.classify(snapshot(tree("outer") ++ tree("inner"), roots))

    assert length(trees) == 2
    assert Enum.all?(trees, &(&1.status == :unambiguous and &1.conflicts == []))
  end

  test "uncertain legacy ownership does not displace a separately known clean tree" do
    roots = [
      candidate("uncertain", "/roots/one"),
      candidate("uncertain", "/roots/two", 2),
      candidate("clean", "/roots/one", 3)
    ]

    assert {:ok, %{trees: trees}} =
             Classifier.classify(snapshot(tree("uncertain") ++ tree("clean"), roots))

    assert Enum.find(trees, &(&1.volume == "uncertain")).reason == :multiple_roots
    assert Enum.find(trees, &(&1.volume == "clean")).status == :unambiguous
  end

  test "legacy aliases with competing active UUIDs are not silently merged into one mounted identity" do
    first = tree("docs")
    second = tree("alias")
    roots = [candidate("docs", "/roots/one"), candidate("alias", "/roots/one", 2)]
    assert {:ok, %{trees: trees}} = Classifier.classify(snapshot(first ++ second, roots))
    assert length(trees) == 2

    for classified <- trees do
      assert classified.status == :ambiguous
      assert classified.reason == :catalog_path_conflict
      assert classified.root_path == nil
      assert classified.conflicts != []
      assert length(classified.entry_ids) == 4
    end
  end

  test "a mounted active path conflict affects the whole legacy tree, not the already-bound identity" do
    mount = %Mount{id: Ecto.UUID.generate(), root_path: "/roots/one"}
    mounted_root = entry("new-label", ".", "directory", nil, mount.id)

    input = %{
      snapshot(tree("docs") ++ [mounted_root], [candidate("docs", mount.root_path)])
      | mounts: [mount]
    }

    assert {:ok, %{trees: [classified], bound_entry_ids: [bound_id]}} = Classifier.classify(input)
    assert bound_id == mounted_root.id
    assert classified.status == :ambiguous
    assert classified.reason == :catalog_path_conflict
    assert Enum.any?(classified.conflicts, &(mounted_root.id in &1.mounted_entry_ids))
  end

  test "mounted parent/display aliases share mount scope without being reclassified by legacy labels" do
    mount = %Mount{id: Ecto.UUID.generate(), root_path: "/roots/one"}
    root = entry("docs", ".", "directory", nil, mount.id)
    file = entry("alias", "report.md", "file", root.id, mount.id)
    input = %{snapshot([root, file], []) | mounts: [mount]}
    assert {:ok, %{trees: [], bound_entry_ids: ids}} = Classifier.classify(input)
    assert ids == Enum.sort([root.id, file.id])
  end

  test "historical tombstones may bind alongside a current mounted identity without active-path conflict" do
    mount = %Mount{id: Ecto.UUID.generate(), root_path: "/roots/one"}
    mounted_root = entry("current", ".", "directory", nil, mount.id)
    historical = Enum.map(tree("docs"), &%{&1 | deleted_at: ~U[2026-01-01 00:00:00Z]})

    input = %{
      snapshot(historical ++ [mounted_root], [candidate("docs", mount.root_path)])
      | mounts: [mount]
    }

    assert {:ok, %{trees: [classified]}} = Classifier.classify(input)
    assert classified.status == :unambiguous
    assert length(classified.entry_ids) == 4
  end

  test "dangling UUIDs remain explicit diagnostics and cannot overlap known catalog identities" do
    id = Ecto.UUID.generate()
    input = %{snapshot([], []) | orphan_ids: [id, id]}
    assert {:ok, %{orphan_ids: [^id]}} = Classifier.classify(input)
    [root | _] = entries = tree("docs")
    input = %{snapshot(entries, []) | orphan_ids: [root.id]}

    assert {:error, {:invalid_catalog_snapshot, :orphan_catalog_conflict}} =
             Classifier.classify(input)

    assert {:error, {:invalid_catalog_snapshot, :invalid_orphan_identity}} =
             Classifier.classify(%{snapshot([], []) | orphan_ids: ["docs/report.md"]})
  end

  test "missing, non-directory, cross-scope and deleted parents refuse a complete plan" do
    [root, folder, file, removed] = tree("docs")

    cases = [
      [root, folder, %{file | parent_id: Ecto.UUID.generate()}, removed],
      [folder, file, removed],
      [root, %{folder | kind: "file"}, file, removed],
      [%{root | volume: "other"}, folder, file, removed],
      [%{root | deleted_at: ~U[2026-01-01 00:00:00Z]}, folder, file, removed]
    ]

    for entries <- cases do
      assert {:error, {:invalid_catalog_graph, _id, _reason}} =
               Classifier.classify(snapshot(entries, []))
    end
  end

  test "cycles and inconsistent parent paths refuse without traversal or a partial result" do
    first = entry("docs", "alpha", "directory", nil)
    second = entry("docs", "beta", "directory", first.id)
    first = %{first | parent_id: second.id}

    assert {:error, {:invalid_catalog_graph, _id, :parent_path_mismatch}} =
             Classifier.classify(snapshot([first, second], []))
  end

  test "noncanonical paths, excessive depth and oversized snapshots are refused" do
    root = entry("docs", ".", "directory", nil)

    for path <- [
          "../escape",
          "/absolute",
          "folder//file",
          "folder/./file",
          "folder/../file",
          "bad\0path"
        ] do
      invalid = entry("docs", path, "file", root.id)

      assert {:error, {:invalid_catalog_graph, _id, :invalid_relative_path}} =
               Classifier.classify(snapshot([root, invalid], []))
    end

    deep = entry("docs", Enum.join(List.duplicate("a", 257), "/"), "file", root.id)

    assert {:error, {:invalid_catalog_graph, _id, :depth_limit}} =
             Classifier.classify(snapshot([root, deep], []))

    oversized = [
      snapshot(List.duplicate(root, 100_001), []),
      snapshot([], List.duplicate(candidate("docs", "/roots/one"), 10_001)),
      %{
        snapshot([], [])
        | mounts:
            List.duplicate(%Mount{id: Ecto.UUID.generate(), root_path: "/roots/one"}, 100_001)
      },
      %{snapshot([], []) | orphan_ids: List.duplicate(Ecto.UUID.generate(), 100_001)}
    ]

    for input <- oversized do
      assert {:error, {:invalid_catalog_snapshot, :snapshot_limit}} = Classifier.classify(input)
    end
  end

  test "missing mount descriptors and malformed snapshots never look like clean upgrades" do
    root = entry("docs", ".", "directory", nil, Ecto.UUID.generate())

    assert {:error, {:invalid_catalog_snapshot, :unknown_mount}} =
             Classifier.classify(snapshot([root], []))

    for invalid <- [
          nil,
          %{},
          snapshot([root, root], []),
          snapshot([], [%{volume: "docs"}]),
          snapshot([], [%{candidate("docs", nil) | error: false}]),
          snapshot([], [%{candidate("docs", nil) | error: true}])
        ] do
      assert {:error, _} = Classifier.classify(invalid)
    end
  end

  test "invalid entry, tombstone, mount and root shapes refuse instead of classifying clean" do
    [root | _] = tree("docs")

    for invalid <- [
          snapshot([nil], []),
          snapshot([%{root | deleted_at: "not-a-tombstone"}], []),
          %{snapshot([], []) | mounts: [%{}]},
          snapshot([%{root | kind: "file"}], [candidate("docs", "/roots/one")])
        ] do
      assert {:error, _} = Classifier.classify(invalid)
    end

    assert {:ok, %{trees: [%{status: :unambiguous}]}} =
             Classifier.classify(snapshot(tree("docs"), [candidate("docs", "/roots/one", nil)]))
  end

  property "entry/root order and repeated alias evidence cannot change the complete classification" do
    entries = tree("docs")

    roots = [
      candidate("docs", "/roots/one", 1),
      candidate("docs", "/roots/one", 2),
      candidate("docs", "/roots/one", "1")
    ]

    {:ok, expected} = Classifier.classify(snapshot(entries, roots))

    check all(
            entry_order <- shuffle(entries),
            root_order <- shuffle(roots),
            copies <- integer(0..4),
            max_runs: 30
          ) do
      assert {:ok, ^expected} =
               Classifier.classify(
                 snapshot(entry_order, root_order ++ List.duplicate(hd(roots), copies))
               )
    end
  end

  defp snapshot(entries, roots), do: %{entries: entries, roots: roots, mounts: [], orphan_ids: []}

  defp candidate(volume, root, config_id \\ 1),
    do: %{volume: volume, root_path: root, config_id: config_id, error: nil}

  defp tree(volume) do
    root = entry(volume, ".", "directory", nil)
    folder = entry(volume, "folder", "directory", root.id)
    file = entry(volume, "folder/report.md", "file", folder.id)

    removed = %{
      entry(volume, "folder/deleted.md", "file", folder.id)
      | deleted_at: ~U[2026-01-01 00:00:00Z]
    }

    [root, folder, file, removed]
  end

  defp entry(volume, path, kind, parent_id, mount_id \\ nil) do
    %EntryCatalog{
      id: Ecto.UUID.generate(),
      volume: volume,
      relative_path: path,
      kind: kind,
      parent_id: parent_id,
      mount_id: mount_id
    }
  end
end
