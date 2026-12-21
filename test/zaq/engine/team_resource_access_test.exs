defmodule Zaq.Engine.TeamResourceAccessTest do
  use Zaq.DataCase, async: true
  use ExUnitProperties

  import Zaq.AccountsFixtures

  alias Zaq.Accounts
  alias Zaq.Accounts.People
  alias Zaq.Engine.Api
  alias Zaq.Engine.Resources.{Query, Registry}
  alias Zaq.Event
  alias Zaq.Permissions
  alias Zaq.Permissions.ResourcePermission

  property "type-wide grants combine current memberships without crossing resource types" do
    people_team = team_fixture()
    accounts_team = team_fixture()
    person = person_fixture("Team Member")
    target_user = user_fixture()

    assert {:ok, true} = Permissions.grant_team_type("person", people_team.id)
    assert {:ok, true} = Permissions.grant_team_type("user", accounts_team.id)

    check all(read_people? <- boolean(), read_users? <- boolean(), max_runs: 12) do
      memberships =
        Enum.filter([{read_people?, people_team}, {read_users?, accounts_team}], &elem(&1, 0))

      {:ok, _person} =
        person.id
        |> People.get_person()
        |> People.update_person(%{team_ids: Enum.map(memberships, &elem(&1, 1).id)})

      context = %{
        actor: %{person: %{id: person.id, team_ids: [people_team.id, accounts_team.id]}}
      }

      request = %{mode: "query", resource_type: "person", fields: ["id"], id: person.id}
      assert match?({:ok, _}, Query.execute(request, context)) == read_people?

      request = %{request | resource_type: "user", id: target_user.id}
      assert match?({:ok, _}, Query.execute(request, context)) == read_users?
    end
  end

  test "type-wide access respects current membership and preserves exact read grants" do
    team = team_fixture()
    person = person_fixture("Team Member", [team.id])
    direct = person_fixture("Scoped Result Direct")
    broad = person_fixture("Scoped Result Broad")
    context = %{actor: %{person: %{id: person.id, team_ids: [team.id]}}}
    request = %{mode: "query", resource_type: "person", fields: ["id"], query: "Scoped Result"}

    assert {:ok, _grant} = Permissions.grant(direct, %{person_id: person.id})
    assert {:ok, true} = Permissions.grant_team_type("person", team.id)
    assert {:ok, false} = Permissions.grant_team_type("person", team.id)

    assert {:ok, %{total_count: 2, count: 1}} =
             Query.execute(Map.put(request, :limit, 1), context)

    assert {:ok, %{resource: %{id: id}}} = Query.execute(Map.put(request, :id, broad.id), context)
    assert id == broad.id
    assert {:ok, %{total_count: 0}} = Query.execute(request, %{actor: nil})

    assert {:ok, person} = People.update_person(person, %{team_ids: []})
    assert {:ok, %{resources: [%{id: id}]}} = Query.execute(request, context)
    assert id == direct.id
    assert {:error, :unauthorized} = Query.execute(Map.put(request, :id, broad.id), context)

    assert {:ok, _person} = People.update_person(person, %{team_ids: [team.id]})
    grant = Repo.get_by!(ResourcePermission, scope: :resource_type, team_id: team.id)
    assert {:ok, true} = Permissions.revoke_team_type("person", team.id, grant.id)
    assert {:ok, %{resources: [%{id: id}]}} = Query.execute(request, context)
    assert id == direct.id
  end

  test "type-wide BO user read does not expand notification authorization" do
    team = team_fixture()
    person = person_fixture("Team Member", [team.id])
    target = user_fixture()
    context = %{actor: %{person: %{id: person.id}}}
    request = %{mode: "query", resource_type: "user", fields: ["id"], id: target.id}

    assert {:ok, true} = Permissions.grant_team_type("user", team.id)
    assert {:ok, %{resource: %{id: id}}} = Query.execute(request, context)
    assert id == target.id

    assert {:error, :unauthorized} =
             Query.execute(%{request | resource_type: "person", id: person.id}, context)

    assert {:ok, descriptor} = Registry.get("user")
    assert {:ok, query} = Query.authorized_query(descriptor, context)
    refute Repo.exists?(from user in query, where: user.id == ^target.id)
  end

  test "only confidential, current super-admin requests can manage the matrix" do
    team = team_fixture()

    {:ok, super_admin} =
      Accounts.change_password(super_admin_fixture(), %{password: "StrongPass1!"})

    {:ok, admin} = Accounts.change_password(admin_fixture(), %{password: "StrongPass1!"})
    actor = %{user_id: super_admin.id}
    grant = %{op: :grant, resource_type: "person", team_id: team.id}
    everyone = People.everyone_team()

    assert {:error, :unauthorized} = dispatch(grant, %{user_id: admin.id, skip_permissions: true})
    assert {:error, :unauthorized} = dispatch(grant, actor, false)
    assert {:error, :unauthorized} = dispatch(grant, nil)
    assert {:error, :invalid_grant} = dispatch(%{grant | team_id: everyone.id}, actor)
    assert {:error, :invalid_grant} = dispatch(%{grant | resource_type: "mcp"}, actor)
    assert {:ok, true} = dispatch(grant, actor)
    assert {:ok, matrix} = dispatch(%{op: :list}, actor)
    assert %{grants: grants} = Enum.find(matrix.rows, &(&1.key == "person"))
    grant_id = Map.fetch!(grants, team.id)
    revoke = %{op: :revoke, resource_type: "person", team_id: team.id, grant_id: grant_id}
    assert {:ok, true} = dispatch(revoke, actor)
    assert {:ok, true} = dispatch(grant, actor)
    assert {:ok, false} = dispatch(revoke, actor)
    assert {:ok, _user} = Accounts.update_user(super_admin, %{role_id: admin.role_id})
    assert {:error, :unauthorized} = dispatch(%{op: :list}, actor)
  end

  defp dispatch(request, actor, confidential \\ true) do
    request
    |> Event.new(:engine, actor: actor, opts: [confidential: confidential])
    |> Api.handle_event(:team_resource_access, %{})
    |> Map.fetch!(:response)
  end

  defp team_fixture do
    {:ok, team} = People.create_team(%{name: "Team #{System.unique_integer([:positive])}"})
    team
  end

  defp person_fixture(name, team_ids \\ []) do
    {:ok, person} =
      People.create_person(%{
        full_name: name,
        email: "person#{System.unique_integer([:positive])}@example.com",
        team_ids: team_ids,
        status: "active"
      })

    person
  end
end
