defmodule Zaq.Storage.MountedEntryCatalogTest do
  use Zaq.DataCase, async: true
  use ExUnitProperties

  alias Ecto.Adapters.SQL.Sandbox
  alias Zaq.Accounts.People
  alias Zaq.Permissions
  alias Zaq.ResourcePolicies.ResourceRef
  alias Zaq.Storage.{EntryCatalog, Mount, StorageEntry}

  setup do
    root = Path.join(System.tmp_dir!(), "catalog-mount-#{Ecto.UUID.generate()}")
    {:ok, first} = Mount.ensure(Path.join(root, "first"))
    {:ok, second} = Mount.ensure(Path.join(root, "second"))
    %{first: first, second: second}
  end

  test "same label and relative path in distinct roots have separate UUIDs and parents", ctx do
    {:ok, first} = EntryCatalog.ensure(ctx.first, "docs", "folder/report.md", :file)
    {:ok, second} = EntryCatalog.ensure(ctx.second, "docs", "folder/report.md", :file)

    refute first.id == second.id
    refute first.parent_id == second.parent_id
    assert first.mount_id == ctx.first.id
    assert second.mount_id == ctx.second.id
    assert EntryCatalog.get_active(ctx.first, "folder/report.md").id == first.id
    assert EntryCatalog.get_active(ctx.second, "folder/report.md").id == second.id
    assert EntryCatalog.by_id(ctx.first, second.id) == nil
    assert EntryCatalog.by_id(ctx.second, first.id) == nil
  end

  test "display labels do not split the same mounted source identity", %{first: mount} do
    {:ok, first} = EntryCatalog.ensure(mount, "docs", "report.md", :file)
    {:ok, alias_entry} = EntryCatalog.ensure(mount, "archive", "report.md", :file)
    assert first.id == alias_entry.id
  end

  test "invalid mounted labels return validation errors rather than successful nil identities", %{
    first: mount
  } do
    assert {:error, changeset} = EntryCatalog.ensure(mount, "", "report.md", :file)
    assert "can't be blank" in errors_on(changeset).volume
    assert EntryCatalog.get_active(mount, "report.md") == nil
  end

  test "mounted lookup does not adopt an unresolved legacy UUID", %{first: mount} do
    {:ok, legacy} = EntryCatalog.ensure("docs", "report.md", :file)
    assert EntryCatalog.get_active(mount, "report.md") == nil
    assert EntryCatalog.by_id(mount, legacy.id) == nil
    {:ok, bound} = EntryCatalog.ensure(mount, "docs", "report.md", :file)

    refute legacy.id == bound.id
    assert Repo.get!(EntryCatalog, legacy.id).mount_id == nil
    assert EntryCatalog.get_active("docs", "report.md").id == legacy.id
    assert EntryCatalog.get_active("docs", "mounted-only.md") == nil
    {:ok, mounted_only} = EntryCatalog.ensure(mount, "docs", "mounted-only.md", :file)
    assert mounted_only.mount_id == mount.id
    assert EntryCatalog.get_active("docs", "mounted-only.md") == nil
  end

  test "source permissions keep the globally unique storage_entry UUID target", ctx do
    {:ok, person} = People.create_person(%{full_name: "Mounted source reader"})
    {:ok, first} = EntryCatalog.ensure(ctx.first, "docs", "report.md", :file)
    {:ok, second} = EntryCatalog.ensure(ctx.second, "docs", "report.md", :file)
    resource = %StorageEntry{id: first.id}

    assert ResourceRef.new(resource) == {:ok, {"storage_entry", first.id}}

    assert {:ok, grant} =
             Permissions.grant(resource, %{person_id: person.id, access_rights: ["read"]})

    assert grant.resource_id == first.id
    assert Permissions.can?(person, :read, resource)
    refute Permissions.can?(person, :read, %StorageEntry{id: second.id})
  end

  test "the database rejects parent links across mounts and to unbound parents", ctx do
    {:ok, parent} = EntryCatalog.ensure(ctx.second, "docs", "folder", :directory)
    {:ok, legacy} = EntryCatalog.ensure("legacy-docs", "folder", :directory)
    {:ok, child} = EntryCatalog.ensure(ctx.first, "docs", "report.md", :file)

    for invalid_parent <- [parent, legacy] do
      assert {:error, changeset} =
               child |> EntryCatalog.changeset(%{parent_id: invalid_parent.id}) |> Repo.update()

      assert "does not exist" in errors_on(changeset).parent_id
      assert Repo.get!(EntryCatalog, child.id).parent_id == child.parent_id
    end
  end

  test "active path uniqueness applies within a mount, not across roots", ctx do
    {:ok, entry} = EntryCatalog.ensure(ctx.first, "docs", "report.md", :file)

    changeset =
      %EntryCatalog{}
      |> EntryCatalog.changeset(%{
        volume: "another-label",
        relative_path: entry.relative_path,
        kind: "file"
      })
      |> put_change(:mount_id, ctx.first.id)

    assert {:error, duplicate} = Repo.insert(changeset)
    assert errors_on(duplicate).mount_id != []
    assert {:ok, _other} = EntryCatalog.ensure(ctx.second, "docs", entry.relative_path, :file)
  end

  test "mounted paths normalize root and dot segments but reject escapes", %{first: mount} do
    {:ok, root} = EntryCatalog.ensure(mount, "docs", "./", :directory)
    assert root.relative_path == "."
    assert root.parent_id == nil
    {:ok, entry} = EntryCatalog.ensure(mount, "docs", "././folder//report.md", :file)
    assert entry.relative_path == "folder/report.md"

    for path <- ["../outside", "folder/../../outside", "/absolute", "bad\0name"] do
      assert EntryCatalog.ensure(mount, "docs", path, :file) == {:error, :invalid_storage_path}

      assert EntryCatalog.rename(mount, entry.relative_path, path) ==
               {:error, :invalid_storage_path}

      assert EntryCatalog.tombstone(mount, path) == {:error, :invalid_storage_path}
    end

    assert EntryCatalog.by_id(mount, entry.id).relative_path == entry.relative_path
  end

  test "rename and deletion never change another mount's entries", ctx do
    {:ok, folder} = EntryCatalog.ensure(ctx.first, "docs", "old", :directory)
    {:ok, first} = EntryCatalog.ensure(ctx.first, "docs", "old/nested/report.md", :file)
    {:ok, second} = EntryCatalog.ensure(ctx.second, "docs", "old/nested/report.md", :file)
    {:ok, renamed} = EntryCatalog.rename(ctx.first, "old", "new")

    assert renamed.id == folder.id
    assert EntryCatalog.get_active(ctx.first, "new/nested/report.md").id == first.id
    assert EntryCatalog.get_active(ctx.second, "old/nested/report.md").id == second.id
    assert EntryCatalog.tombstone(ctx.first, "new") == :ok
    assert EntryCatalog.by_id(ctx.first, first.id) == nil
    assert EntryCatalog.by_id(ctx.second, second.id).id == second.id
  end

  test "root deletion tombstones the full mounted tree and preserves unresolved rows", ctx do
    {:ok, child} = EntryCatalog.ensure(ctx.first, "docs", "folder/report.md", :file)
    {:ok, other} = EntryCatalog.ensure(ctx.second, "docs", "folder/report.md", :file)
    {:ok, legacy} = EntryCatalog.ensure("docs", "folder/report.md", :file)

    assert EntryCatalog.tombstone(ctx.first, ".") == :ok
    assert EntryCatalog.by_id(ctx.first, child.id) == nil
    assert EntryCatalog.get_active(ctx.first, ".") == nil
    assert EntryCatalog.by_id(ctx.second, other.id).id == other.id
    assert EntryCatalog.by_id(legacy.id).id == legacy.id
    {:ok, replacement} = EntryCatalog.ensure(ctx.first, "docs", "folder/report.md", :file)
    refute replacement.id == child.id
  end

  test "renaming a mounted root or moving a directory beneath itself is rejected", %{first: mount} do
    {:ok, child} = EntryCatalog.ensure(mount, "docs", "folder/report.md", :file)
    count = Repo.aggregate(EntryCatalog, :count)

    for {source, destination} <- [{".", "moved"}, {"folder", "folder/nested/moved"}] do
      assert EntryCatalog.rename(mount, source, destination) == {:error, :invalid_storage_move}
    end

    assert Repo.aggregate(EntryCatalog, :count) == count
    assert EntryCatalog.by_id(mount, child.id).relative_path == child.relative_path
  end

  test "a destination conflict rolls back newly discovered parent rows", %{first: mount} do
    {:ok, source} = EntryCatalog.ensure(mount, "docs", "old", :directory)

    target =
      %EntryCatalog{}
      |> EntryCatalog.changeset(%{
        volume: "docs",
        relative_path: "missing/deep/target",
        kind: "directory",
        parent_id: EntryCatalog.get_active(mount, ".").id
      })
      |> put_change(:mount_id, mount.id)
      |> Repo.insert!()

    count = Repo.aggregate(EntryCatalog, :count)

    assert {:error, _changeset} = EntryCatalog.rename(mount, "old", "missing/deep/target")
    assert Repo.aggregate(EntryCatalog, :count) == count
    assert EntryCatalog.by_id(mount, source.id).relative_path == "old"
    assert EntryCatalog.by_id(mount, target.id).relative_path == "missing/deep/target"
  end

  test "concurrent discovery reuses one mounted entry and its parent chain", %{first: mount} do
    owner = self()

    tasks =
      for _ <- 1..4 do
        Task.async(fn ->
          receive do
            :discover -> EntryCatalog.ensure(mount, "docs", "folder/report.md", :file)
          end
        end)
      end

    for task <- tasks do
      Sandbox.allow(Repo, owner, task.pid)
      send(task.pid, :discover)
    end

    ids =
      Enum.map(tasks, fn task ->
        {:ok, entry} = Task.await(task)
        entry.id
      end)

    assert length(Enum.uniq(ids)) == 1
    assert Repo.aggregate(from(e in EntryCatalog, where: e.mount_id == ^mount.id), :count) == 3
  end

  test "wildcards and Unicode in directory names are literal descendant prefixes", %{first: mount} do
    for name <- ["folder%", "folder_", "folder\\", "資料"] do
      {:ok, child} = EntryCatalog.ensure(mount, "docs", "#{name}/report.md", :file)
      {:ok, unrelated} = EntryCatalog.ensure(mount, "docs", "#{name}other/report.md", :file)
      {:ok, _folder} = EntryCatalog.rename(mount, name, "moved-#{name}")

      assert EntryCatalog.get_active(mount, "moved-#{name}/report.md").id == child.id
      assert EntryCatalog.by_id(mount, unrelated.id).relative_path == "#{name}other/report.md"
      assert EntryCatalog.tombstone(mount, "moved-#{name}") == :ok
      assert EntryCatalog.by_id(mount, unrelated.id).id == unrelated.id
    end
  end

  property "repeated discovery preserves UUIDs while roots isolate arbitrary nested paths", ctx do
    check all(
            parts <-
              list_of(string(:alphanumeric, min_length: 1, max_length: 12),
                min_length: 1,
                max_length: 5
              ),
            max_runs: 30
          ) do
      path = Path.join(parts) <> ".md"
      assert {:ok, first} = EntryCatalog.ensure(ctx.first, "docs", path, :file)
      assert {:ok, repeated} = EntryCatalog.ensure(ctx.first, "alias", "./" <> path, :file)
      assert {:ok, other} = EntryCatalog.ensure(ctx.second, "docs", path, :file)
      assert first.id == repeated.id
      refute first.id == other.id
      assert EntryCatalog.by_id(ctx.first, other.id) == nil
    end
  end
end
