unless Code.ensure_loaded?(Zaq.Repo.Migrations.CreateStorageEntries) do
  Code.require_file(
    "../../../priv/repo/migrations/20260824000000_create_storage_entries.exs",
    __DIR__
  )
end

unless Code.ensure_loaded?(Zaq.Repo.Migrations.AddStorageMountIdentity) do
  Code.require_file(
    "../../../priv/repo/migrations/20261114124828_add_storage_mount_identity.exs",
    __DIR__
  )
end

defmodule Zaq.Storage.MountMigrationTest do
  use Zaq.DataCase, async: false

  alias Zaq.Accounts.People
  alias Zaq.Permissions
  alias Zaq.Permissions.ResourcePermission
  alias Zaq.Repo.Migrations.{AddStorageMountIdentity, CreateStorageEntries}
  alias Zaq.Storage.{EntryCatalog, Mount, StorageEntry}

  @prefix "storage_mount_migration"
  @version 20_261_114_124_828
  @opts [prefix: @prefix, log: false, migration_lock: false]

  setup do
    Repo.query!("CREATE SCHEMA #{@prefix}")
    :ok = Ecto.Migrator.up(Repo, 20_260_824_000_000, CreateStorageEntries, @opts)
    root_id = Ecto.UUID.generate()
    child_id = Ecto.UUID.generate()
    deleted_id = Ecto.UUID.generate()

    Repo.query!(
      """
      INSERT INTO #{@prefix}.storage_entries
        (id, volume, relative_path, parent_id, kind, deleted_at, inserted_at, updated_at)
      VALUES
        ($1::text::uuid, 'docs', '.', NULL, 'directory', NULL, now(), now()),
        ($2::text::uuid, 'docs', 'report.md', $1::text::uuid, 'file', NULL, now(), now()),
        ($3::text::uuid, 'docs', 'removed.md', $1::text::uuid, 'file', now(), now(), now())
      """,
      [root_id, child_id, deleted_id]
    )

    %{root_id: root_id, child_id: child_id, deleted_id: deleted_id}
  end

  test "upgrade retains legacy UUIDs, lifecycle, parents and existing permission keys", ctx do
    person = person_fixture_for_permission()

    {:ok, grant} =
      Permissions.grant(%StorageEntry{id: ctx.child_id}, %{
        person_id: person.id,
        access_rights: ["read"]
      })

    assert :ok = Ecto.Migrator.up(Repo, @version, AddStorageMountIdentity, @opts)
    assert :already_up = Ecto.Migrator.up(Repo, @version, AddStorageMountIdentity, @opts)
    assert Repo.aggregate(Mount, :count, prefix: @prefix) == 0

    root = Repo.get!(EntryCatalog, ctx.root_id, prefix: @prefix)
    child = Repo.get!(EntryCatalog, ctx.child_id, prefix: @prefix)
    deleted = Repo.get!(EntryCatalog, ctx.deleted_id, prefix: @prefix)
    assert root.mount_id == nil
    assert child.mount_id == nil
    assert child.parent_id == root.id
    assert deleted.parent_id == root.id
    assert deleted.deleted_at != nil
    assert Repo.get!(ResourcePermission, grant.id).resource_id == child.id
    assert Permissions.can?(person, :read, %StorageEntry{id: child.id})

    assert :ok = Ecto.Migrator.down(Repo, @version, AddStorageMountIdentity, @opts)

    assert [[id]] =
             Repo.query!(
               "SELECT id::text FROM #{@prefix}.storage_entries WHERE relative_path = 'report.md'"
             ).rows

    assert id == child.id
  end

  test "rollback refuses to discard populated mount ownership and leaves it intact", ctx do
    :ok = Ecto.Migrator.up(Repo, @version, AddStorageMountIdentity, @opts)

    mount =
      %Mount{} |> Mount.changeset(%{root_path: "/trusted/root"}) |> Repo.insert!(prefix: @prefix)

    Repo.query!("UPDATE #{@prefix}.storage_entries SET mount_id = $1::text::uuid", [mount.id])

    assert_raise Postgrex.Error, ~r/Cannot discard populated Storage mount ownership/, fn ->
      Ecto.Migrator.down(Repo, @version, AddStorageMountIdentity, @opts)
    end

    assert Repo.get!(EntryCatalog, ctx.child_id, prefix: @prefix).mount_id == mount.id
    assert Repo.get!(EntryCatalog, ctx.root_id, prefix: @prefix).mount_id == mount.id
    assert Repo.get!(Mount, mount.id, prefix: @prefix).root_path == mount.root_path
  end

  defp person_fixture_for_permission do
    {:ok, person} = People.create_person(%{full_name: "Legacy Storage reader"})
    person
  end
end
