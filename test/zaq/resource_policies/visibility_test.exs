defmodule Zaq.ResourcePolicies.VisibilityTest do
  use Zaq.DataCase, async: true
  use ExUnitProperties

  alias Zaq.Accounts.People
  alias Zaq.Permissions
  alias Zaq.ResourcePolicies.{Visibility, VisibilityGrant}

  setup do
    {:ok, team} = People.create_team(%{name: "Policy viewers"})
    {:ok, viewer} = People.create_person(%{full_name: "Viewer", team_ids: [team.id]})
    {:ok, other} = People.create_person(%{full_name: "Other"})
    %{team: team, viewer: viewer, other: other}
  end

  test "an exact grant matches only its canonical target and grants no content access", ctx do
    ref = {"person", to_string(ctx.other.id)}
    target = {ref, "person"}
    adjacent = {{"person", to_string(ctx.viewer.id)}, "person"}

    grant(%{
      person_id: ctx.viewer.id,
      scope: :resource,
      resource_type: elem(ref, 0),
      resource_id: elem(ref, 1)
    })

    assert Visibility.allowed?(ctx.viewer.id, target)
    refute Visibility.allowed?(ctx.viewer.id, adjacent)
    refute Visibility.allowed?(ctx.other.id, target)
    refute Permissions.can?(ctx.viewer, :read, ref)
    refute Visibility.allowed?(%{person_id: ctx.viewer.id, skip_permissions: true}, target)
    refute Visibility.allowed?(nil, target)
  end

  test "type-wide access is Team-only, uses governed type, and rechecks membership", ctx do
    file = {{"storage_entry", "00000000-0000-4000-8000-000000000042"}, "source_file"}
    folder = {{"storage_entry", "00000000-0000-4000-8000-000000000043"}, "source_folder"}
    direct = {{"person", to_string(ctx.other.id)}, "person"}

    grant(%{team_id: ctx.team.id, scope: :resource_type, resource_type: "source_file"})

    grant(%{
      person_id: ctx.viewer.id,
      scope: :resource,
      resource_type: "person",
      resource_id: to_string(ctx.other.id)
    })

    assert Visibility.allowed_targets(ctx.viewer.id, [file, folder, direct]) ==
             MapSet.new([file, direct])

    assert {:ok, _} = People.update_person(ctx.viewer, %{team_ids: []})

    assert Visibility.allowed_targets(ctx.viewer.id, [file, folder, direct]) ==
             MapSet.new([direct])

    Repo.delete!(ctx.viewer)
    assert Visibility.allowed_targets(ctx.viewer.id, [file, folder, direct]) == MapSet.new()
  end

  test "content grants and even an explicit Everyone row cannot authorize policy visibility",
       ctx do
    ref = {"person", to_string(ctx.other.id)}
    target = {ref, "person"}

    assert {:ok, _} =
             Permissions.grant(ref, %{person_id: ctx.viewer.id, access_rights: ["read"]}, [])

    assert Permissions.can?(ctx.viewer, :read, ref)
    refute Visibility.allowed?(ctx.viewer.id, target)

    everyone = Permissions.everyone_team_id()
    grant(%{team_id: everyone, scope: :resource_type, resource_type: "person"})
    assert {:ok, _} = People.update_person(ctx.viewer, %{team_ids: [everyone]})
    refute Visibility.allowed?(ctx.viewer.id, target)
  end

  test "scope constraints reject implicit broad grants and ambiguous principals", ctx do
    for attrs <- [
          %{scope: :resource, person_id: ctx.viewer.id, resource_type: "person"},
          %{scope: :resource_type, person_id: ctx.viewer.id, resource_type: "person"},
          %{scope: :resource_type, team_id: ctx.team.id, resource_type: "storage_entry"},
          %{
            scope: :resource_type,
            team_id: ctx.team.id,
            resource_type: "person",
            resource_id: "1"
          },
          %{
            scope: :resource,
            person_id: ctx.viewer.id,
            team_id: ctx.team.id,
            resource_type: "person",
            resource_id: "1"
          }
        ] do
      assert {:error, _} = %VisibilityGrant{} |> VisibilityGrant.changeset(attrs) |> Repo.insert()
    end
  end

  property "single and bounded batched checks agree and do not duplicate alternate grants", ctx do
    target = {{"person", to_string(ctx.other.id)}, "person"}
    grant(%{team_id: ctx.team.id, scope: :resource_type, resource_type: "person"})

    grant(%{
      person_id: ctx.viewer.id,
      scope: :resource,
      resource_type: "person",
      resource_id: to_string(ctx.other.id)
    })

    check all(ids <- list_of(positive_integer(), min_length: 1, max_length: 8), max_runs: 20) do
      targets = [target | Enum.map(ids, &{{"team", to_string(&1)}, "team"})]
      assert Visibility.allowed_targets(ctx.viewer.id, targets) == MapSet.new([target])

      for candidate <- targets do
        assert Visibility.allowed?(ctx.viewer.id, candidate) == (candidate == target)
      end
    end
  end

  defp grant(attrs), do: %VisibilityGrant{} |> VisibilityGrant.changeset(attrs) |> Repo.insert!()
end
