defmodule Zaq.Storage.VerifiedAncestryTest do
  use Zaq.DataCase, async: true
  use ExUnitProperties

  alias Zaq.Repo
  alias Zaq.Storage.{EntryCatalog, Mount}

  setup do
    base = Path.join(System.tmp_dir!(), "verified-ancestry-#{Ecto.UUID.generate()}")
    {:ok, mount} = Mount.ensure(Path.join(base, "one"))
    {:ok, other_mount} = Mount.ensure(Path.join(base, "two"))
    %{mount: mount, other_mount: other_mount}
  end

  test "root, implicit parents and display aliases share one verified graph", %{mount: mount} do
    {:ok, root} = EntryCatalog.ensure(mount, "docs", ".", :directory)
    {:ok, child} = EntryCatalog.ensure(mount, "docs", "folder/report.md", :file)
    {:ok, alias_entry} = EntryCatalog.ensure(mount, "archive", "folder/report.md", :file)
    parent = EntryCatalog.get_active(mount, "folder")

    assert {:ok,
            %{entry_id: root_id, parent_id: nil, ancestor_ids: [], parent_revision: root_revision}} =
             EntryCatalog.verified_ancestry(mount, root.id)

    assert root_id == root.id
    assert is_binary(root_revision)

    assert {:ok,
            %{
              entry_id: child_id,
              parent_id: parent_id,
              ancestor_ids: [parent_id, ^root_id],
              parent_revision: revision
            }} =
             EntryCatalog.verified_ancestry(mount, child.id)

    assert child_id == alias_entry.id
    assert parent_id == parent.id
    assert is_binary(revision)

    assert EntryCatalog.verified_ancestry(mount, alias_entry.id) ==
             EntryCatalog.verified_ancestry(mount, child.id)
  end

  test "equal paths in distinct mounts have distinct revisions and reject replay", ctx do
    {:ok, first} = EntryCatalog.ensure(ctx.mount, "docs", "folder/file", :file)
    {:ok, second} = EntryCatalog.ensure(ctx.other_mount, "docs", "folder/file", :file)

    assert {:ok, %{parent_revision: first_revision}} =
             EntryCatalog.verified_ancestry(ctx.mount, first.id)

    assert {:ok, %{parent_revision: second_revision}} =
             EntryCatalog.verified_ancestry(ctx.other_mount, second.id)

    refute first_revision == second_revision
    assert {:error, :not_found} = EntryCatalog.verified_ancestry(ctx.mount, second.id)
    assert {:error, :not_found} = EntryCatalog.verified_ancestry(ctx.other_mount, first.id)
  end

  test "revision binds the target UUID and kind, not only the parent chain", %{mount: mount} do
    {:ok, first} = EntryCatalog.ensure(mount, "docs", "folder/one", :file)
    {:ok, sibling} = EntryCatalog.ensure(mount, "docs", "folder/two", :file)
    {:ok, %{parent_revision: original}} = EntryCatalog.verified_ancestry(mount, first.id)

    {:ok, %{parent_revision: sibling_revision}} =
      EntryCatalog.verified_ancestry(mount, sibling.id)

    refute original == sibling_revision

    Repo.query!("UPDATE storage_entries SET kind = 'directory' WHERE id = $1", [
      Ecto.UUID.dump!(first.id)
    ])

    assert {:ok, %{parent_revision: changed}} = EntryCatalog.verified_ancestry(mount, first.id)
    refute changed == original
  end

  test "same-parent rename preserves revision; moving an ancestor changes its descendants", %{
    mount: mount
  } do
    {:ok, child} = EntryCatalog.ensure(mount, "docs", "old/nested/file", :file)
    {:ok, %{parent_revision: original}} = EntryCatalog.verified_ancestry(mount, child.id)
    {:ok, _} = EntryCatalog.rename(mount, "old", "renamed")
    assert {:ok, %{parent_revision: ^original}} = EntryCatalog.verified_ancestry(mount, child.id)
    {:ok, _} = EntryCatalog.ensure(mount, "docs", "destination", :directory)
    {:ok, _} = EntryCatalog.rename(mount, "renamed", "destination/renamed")
    assert {:ok, %{parent_revision: moved}} = EntryCatalog.verified_ancestry(mount, child.id)
    refute moved == original
  end

  test "tombstones, replacement UUIDs, unbound and malformed IDs never resolve", %{mount: mount} do
    {:ok, legacy} = EntryCatalog.ensure("docs", "legacy", :file)
    {:ok, old} = EntryCatalog.ensure(mount, "docs", "folder/file", :file)
    assert {:error, :not_found} = EntryCatalog.verified_ancestry(mount, legacy.id)
    assert {:error, :not_found} = EntryCatalog.verified_ancestry(mount, Ecto.UUID.generate())
    assert {:error, :not_found} = EntryCatalog.verified_ancestry(mount, "not-a-uuid")
    assert :ok = EntryCatalog.tombstone(mount, "folder")
    {:ok, replacement} = EntryCatalog.ensure(mount, "docs", "folder/file", :file)
    refute old.id == replacement.id
    assert {:error, :not_found} = EntryCatalog.verified_ancestry(mount, old.id)
    assert {:ok, %{entry_id: id}} = EntryCatalog.verified_ancestry(mount, replacement.id)
    assert id == replacement.id
  end

  test "broken parent paths, kinds and deleted parent rows fail closed", %{mount: mount} do
    {:ok, child} = EntryCatalog.ensure(mount, "docs", "folder/file", :file)
    parent = EntryCatalog.get_active(mount, "folder")

    for {sql, params} <- [
          {"UPDATE storage_entries SET relative_path = 'different' WHERE id = $1",
           [Ecto.UUID.dump!(parent.id)]},
          {"UPDATE storage_entries SET kind = 'file' WHERE id = $1",
           [Ecto.UUID.dump!(parent.id)]},
          {"UPDATE storage_entries SET deleted_at = now() WHERE id = $1",
           [Ecto.UUID.dump!(parent.id)]}
        ] do
      Repo.query!(sql, params)
      assert {:error, :invalid_ancestry} = EntryCatalog.verified_ancestry(mount, child.id)

      Repo.query!(
        "UPDATE storage_entries SET relative_path = 'folder', kind = 'directory', deleted_at = NULL WHERE id = $1",
        [Ecto.UUID.dump!(parent.id)]
      )
    end
  end

  test "cross-mount and cyclic parent links fail closed", ctx do
    {:ok, child} = EntryCatalog.ensure(ctx.mount, "docs", "folder/file", :file)
    parent = EntryCatalog.get_active(ctx.mount, "folder")
    {:ok, foreign} = EntryCatalog.ensure(ctx.other_mount, "docs", "folder", :directory)
    Repo.query!("SET CONSTRAINTS storage_entries_parent_mount_fkey DEFERRED", [])

    for invalid_id <- [foreign.id, child.id] do
      Repo.query!("UPDATE storage_entries SET parent_id = $1 WHERE id = $2", [
        Ecto.UUID.dump!(invalid_id),
        Ecto.UUID.dump!(parent.id)
      ])

      assert {:error, :invalid_ancestry} = EntryCatalog.verified_ancestry(ctx.mount, child.id)
    end
  end

  test "non-root without a parent and non-directory root fail closed", %{mount: mount} do
    {:ok, child} = EntryCatalog.ensure(mount, "docs", "folder/file", :file)

    Repo.query!("UPDATE storage_entries SET parent_id = NULL WHERE id = $1", [
      Ecto.UUID.dump!(child.id)
    ])

    assert {:error, :invalid_ancestry} = EntryCatalog.verified_ancestry(mount, child.id)
    {:ok, root} = EntryCatalog.ensure(mount, "docs", ".", :directory)

    Repo.query!("UPDATE storage_entries SET kind = 'file' WHERE id = $1", [
      Ecto.UUID.dump!(root.id)
    ])

    assert {:error, :invalid_ancestry} = EntryCatalog.verified_ancestry(mount, root.id)
  end

  test "noncanonical stored paths fail closed", %{mount: mount} do
    {:ok, child} = EntryCatalog.ensure(mount, "docs", "folder/file", :file)

    Repo.query!("UPDATE storage_entries SET relative_path = 'folder/./file' WHERE id = $1", [
      Ecto.UUID.dump!(child.id)
    ])

    assert {:error, :invalid_ancestry} = EntryCatalog.verified_ancestry(mount, child.id)
  end

  test "overdepth parent chains return an explicit limit instead of a truncated success", %{
    mount: mount
  } do
    {:ok, target} = EntryCatalog.ensure(mount, "docs", "file", :file)

    ids =
      Enum.map(1..257, fn n ->
        {:ok, node} = EntryCatalog.ensure(mount, "docs", "n#{n}", :directory)
        node.id
      end)

    Repo.query!("SET CONSTRAINTS storage_entries_parent_mount_fkey DEFERRED", [])

    Enum.reduce(ids, target.id, fn id, previous_id ->
      Repo.query!("UPDATE storage_entries SET parent_id = $1 WHERE id = $2", [
        Ecto.UUID.dump!(id),
        Ecto.UUID.dump!(previous_id)
      ])

      id
    end)

    assert {:error, :ancestry_limit} = EntryCatalog.verified_ancestry(mount, target.id)
  end

  property "renaming a leaf within its parent never changes its revision", %{mount: mount} do
    check all(name <- string(:alphanumeric, min_length: 1, max_length: 12), max_runs: 12) do
      prefix = "#{name}-#{Ecto.UUID.generate()}"
      {:ok, entry} = EntryCatalog.ensure(mount, "docs", "folder/#{prefix}-before", :file)
      {:ok, %{parent_revision: revision}} = EntryCatalog.verified_ancestry(mount, entry.id)
      {:ok, _} = EntryCatalog.rename(mount, "folder/#{prefix}-before", "folder/#{prefix}-after")

      assert {:ok, %{parent_revision: ^revision}} =
               EntryCatalog.verified_ancestry(mount, entry.id)
    end
  end
end
