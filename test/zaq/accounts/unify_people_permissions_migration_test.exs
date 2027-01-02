defmodule Zaq.Accounts.UnifyPeoplePermissionsMigrationTest do
  use Zaq.DataCase, async: false

  alias Zaq.Accounts.{People, PeoplePermission, PeoplePermissionGrant, PeoplePermissions}
  alias Zaq.TestSupport.PeoplePermissionMigration

  setup do
    Repo.delete_all(PeoplePermissionGrant)
    :ok
  end

  test "backfills native definitions and preserves exact assignments across a round trip" do
    everyone_id = People.everyone_team().id
    {:ok, first} = People.create_team(%{name: "Migration readers"})
    {:ok, second} = People.create_team(%{name: "Migration editors"})
    {:ok, person} = People.create_person(%{full_name: "Migrated Person", team_ids: [second.id]})

    assert :ok = PeoplePermissionMigration.migrate(:down)

    original = [
      PeoplePermissionMigration.legacy_grant(everyone_id, "access_profile"),
      PeoplePermissionMigration.legacy_grant(first.id, "access_message_history"),
      PeoplePermissionMigration.legacy_grant(second.id, "edit_profile")
    ]

    assert :ok = PeoplePermissionMigration.migrate(:up)
    assert Repo.aggregate(PeoplePermission, :count) == 5
    assert PeoplePermissions.allowed?(person, [:access_profile, :edit_profile])
    refute PeoplePermissions.allowed?(person, :access_message_history)

    grants = PeoplePermissions.list_grants()
    assert Enum.map(grants, & &1.id) == Enum.map(original, &hd/1)
    assert {:ok, :ok} = PeoplePermission.sync_native()
    assert PeoplePermissions.list_grants() == grants

    assert :ok = PeoplePermissionMigration.migrate(:down)
    assert PeoplePermissionMigration.legacy_grants() == original
    assert :ok = PeoplePermissionMigration.migrate(:up)
  end

  test "rollback refuses to discard Gateway definitions and their grants" do
    key = "gateway.database.read"

    assert {:ok, [_]} =
             PeoplePermissions.replace_external_definitions([
               %{
                 key: key,
                 label: "Read",
                 description: "Read data",
                 category: "Database",
                 display_order: 0,
                 available: true
               }
             ])

    assert {:ok, grant} = PeoplePermissions.grant_external(:everyone, key)

    assert_raise Ecto.MigrationError, ~r/legacy schema cannot represent/, fn ->
      PeoplePermissionMigration.migrate(:down)
    end

    assert PeoplePermissions.list_external_grants() == [grant]
  end
end
