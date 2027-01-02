defmodule Zaq.Accounts.ExternalPeoplePermissionsTest do
  use Zaq.DataCase, async: true, group: :people_permission_grants
  use ExUnitProperties

  alias Zaq.Accounts.{People, PeoplePermissions}

  @read "gateway.database.read"
  @register "gateway.database.register"

  setup do
    {:ok, team} = People.create_team(%{name: "Database readers"})
    {:ok, person} = People.create_person(%{full_name: "Database user", team_ids: [team.id]})
    %{team: team, person: person}
  end

  test "requires a current active Person and combines all grants across Everyone and teams",
       ctx do
    %{team: team, person: person} = ctx
    assert {:ok, _} = replace([definition(@read), definition(@register)])
    refute PeoplePermissions.external_allowed?(person, [@read])

    assert {:ok, _} = PeoplePermissions.grant_external(:everyone, @read)
    assert PeoplePermissions.external_allowed?(person, [@read])
    refute PeoplePermissions.external_allowed?(person, [@read, @register])
    refute PeoplePermissions.external_allowed?(nil, [@read])
    refute PeoplePermissions.external_allowed?(person, [])

    scope = {:team, team.id}
    assert {:ok, grant} = PeoplePermissions.grant_external(scope, @register)
    assert {:ok, %{id: id}} = PeoplePermissions.grant_external(scope, @register)
    assert id == grant.id
    assert PeoplePermissions.external_allowed?(person, [@read, @register])

    assert {:ok, _} = People.update_person(person, %{team_ids: []})
    refute PeoplePermissions.external_allowed?(person, [@register])
    assert {:ok, _} = People.update_person(person, %{status: "inactive"})
    refute PeoplePermissions.external_allowed?(person, [@read])
  end

  test "presentation changes preserve grants, inactive definitions support revocation", ctx do
    %{person: person} = ctx
    read = definition(@read)
    assert {:ok, [original]} = replace([read])
    assert {:ok, grant} = PeoplePermissions.grant_external(:everyone, @read)

    assert {:ok, [inactive]} =
             replace([%{read | label: "Read database", available: false}])

    assert inactive.id == original.id
    assert inactive.label == "Read database"
    assert PeoplePermissions.list_external_grants() == [grant]
    refute PeoplePermissions.external_allowed?(person, [@read])

    assert {:error, :permission_unavailable} =
             PeoplePermissions.grant_external(:everyone, @read)

    assert {:ok, 1} = PeoplePermissions.revoke_external(:everyone, @read)
    assert {:ok, 0} = PeoplePermissions.revoke_external(:everyone, @read)

    assert {:ok, [_]} = replace([read])
    refute PeoplePermissions.external_allowed?(person, [@read])
  end

  test "snapshot replacement is atomic and only cascades grants of retired identities", ctx do
    %{person: person} = ctx
    read = definition(@read)
    assert {:ok, [original]} = replace([read])
    assert {:ok, grant} = PeoplePermissions.grant_external(:everyone, @read)
    assert {:ok, [current]} = replace([read])
    assert current.id == original.id
    assert PeoplePermissions.list_external_grants() == [grant]

    assert {:error, _} =
             replace([%{read | label: "New label"}, %{definition(@register) | label: ""}])

    assert PeoplePermissions.list_external_definitions() == [current]
    assert {:error, :duplicate_permission} = replace([read, read])

    assert {:ok, []} = replace([])
    assert PeoplePermissions.list_external_definitions() == []
    assert PeoplePermissions.list_external_grants() == []

    assert {:ok, [replacement]} = replace([read])
    assert replacement.id != original.id
    refute PeoplePermissions.external_allowed?(person, [@read])

    assert {:error, :permission_unavailable} =
             PeoplePermissions.grant_external(:everyone, {:definition, original.id})

    assert {:ok, _} =
             PeoplePermissions.grant_external(:everyone, {:definition, replacement.id})

    assert {:ok, 0} =
             PeoplePermissions.revoke_external(:everyone, {:definition, original.id})

    assert PeoplePermissions.external_allowed?(person, [@read])
  end

  test "deleting a team cascades its explicit external grants", ctx do
    %{team: team} = ctx
    assert {:ok, [_]} = replace([definition(@read)])
    assert {:ok, _} = PeoplePermissions.grant_external({:team, team.id}, @read)
    assert {:ok, _} = People.delete_team(team)
    assert PeoplePermissions.list_external_grants() == []
  end

  test "the grant decision distinguishes no grants, unavailable definitions and inactive identity",
       %{person: person, team: team} do
    assert {:ok, _} = replace([definition(@read), definition(@register)])
    keys = [@register, @read, @register]
    assert {:missing, [@register, @read]} = PeoplePermissions.external_access(person, keys)
    assert {:ok, _} = PeoplePermissions.grant_external(:everyone, @read)
    assert {:missing, [@register]} = PeoplePermissions.external_access(person, keys)
    assert {:ok, _} = PeoplePermissions.grant_external({:team, team.id}, @register)
    assert :ok = PeoplePermissions.external_access(person, keys)

    assert {:ok, _} = People.update_person(person, %{team_ids: []})
    assert {:missing, [@register]} = PeoplePermissions.external_access(person, keys)
    assert {:ok, _} = replace([definition(@read), %{definition(@register) | available: false}])
    assert {:error, :permission_unavailable} = PeoplePermissions.external_access(person, keys)
    assert {:ok, _} = replace([definition(@read)])
    assert {:error, :permission_unavailable} = PeoplePermissions.external_access(person, keys)
    assert {:ok, _} = People.update_person(person, %{status: "inactive"})
    assert {:error, :action_not_authorized} = PeoplePermissions.external_access(person, keys)
  end

  test "external grant details are never computed for a missing identity", %{person: person} do
    assert {:ok, _} = replace([definition(@read)])
    assert {:ok, _} = PeoplePermissions.grant_external(:everyone, @read)
    assert {:error, :action_not_authorized} = PeoplePermissions.external_access(nil, [@read])
    assert {:ok, _} = People.delete_person(person)
    assert {:error, :action_not_authorized} = PeoplePermissions.external_access(person, [@read])
  end

  test "Gateway replacements and grants cannot supply or remove native rights", ctx do
    %{person: person} = ctx
    assert {:ok, native} = PeoplePermissions.grant(:everyone, :access_profile)
    assert {:error, _} = replace([definition("access_profile")])
    assert {:ok, [_]} = replace([%{definition(@read) | label: "Access profile"}])

    assert {:error, :permission_unavailable} =
             PeoplePermissions.grant_external(:everyone, {:definition, native.permission_id})

    refute PeoplePermissions.external_allowed?(person, [@read])
    assert {:ok, external} = PeoplePermissions.grant_external(:everyone, @read)
    assert external.permission_id != native.permission_id
    assert PeoplePermissions.effective_permissions(person) == MapSet.new([:access_profile])
    assert PeoplePermissions.list_grants() == [native]
    assert PeoplePermissions.list_external_grants() == [external]

    assert {:ok, []} = replace([])
    assert PeoplePermissions.list_grants() == [native]
    assert PeoplePermissions.allowed?(person, :access_profile)
  end

  property "all nonempty requirements must be present in the effective grant set", ctx do
    %{person: person} = ctx
    keys = [@read, @register, "gateway.database.audit"]
    assert {:ok, _} = replace(Enum.map(keys, &definition/1))

    check all(
            grant_flags <- fixed_list([boolean(), boolean(), boolean()]),
            required <- list_of(member_of(keys), max_length: 5),
            max_runs: 25
          ) do
      granted = for {key, true} <- Enum.zip(keys, grant_flags), do: key

      for key <- keys do
        assert {:ok, _} = PeoplePermissions.revoke_external(:everyone, key)
      end

      for key <- granted do
        assert {:ok, _} = PeoplePermissions.grant_external(:everyone, key)
      end

      assert PeoplePermissions.external_allowed?(person, required) ==
               (required != [] and Enum.all?(required, &(&1 in granted)))

      if required != [] do
        expected = required |> Enum.uniq() |> Enum.reject(&(&1 in granted))

        assert PeoplePermissions.external_access(person, required) ==
                 if(expected == [], do: :ok, else: {:missing, expected})
      end
    end
  end

  defp replace(definitions), do: PeoplePermissions.replace_external_definitions(definitions)

  defp definition(key) do
    %{
      key: key,
      label: "Database schemas",
      description: "Access database schemas",
      category: "Database",
      display_order: 10,
      available: true
    }
  end
end
