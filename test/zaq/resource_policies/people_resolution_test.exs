defmodule Zaq.ResourcePolicies.PeopleResolutionTest do
  use Zaq.DataCase, async: true
  use ExUnitProperties

  alias Zaq.Accounts.{People, Person}
  alias Zaq.Permissions.ResourcePolicy
  alias Zaq.ResourcePolicies.Resolver
  alias Zaq.System, as: SystemConfig

  test "a person without teams inherits independent current defaults" do
    person = person([])
    defaults(3, 7)

    assert {:ok, result} = Resolver.resolve(person)
    assert result == resolved(person, 3, 7, [ref(person)], [ref(person)])

    defaults(5, 2)
    assert {:ok, result} = Resolver.resolve(person)
    assert result == resolved(person, 5, 2, [ref(person)], [ref(person)])
  end

  test "each maximum preserves all tied contributors without disclosing names" do
    first = team(8, 1)
    second = team(8, 9)
    third = team(2, 9)
    person = person([third.id, first.id, second.id])
    policy(person, 4, 2)

    assert {:ok, result} = Resolver.resolve(person)

    assert result ==
             resolved(person, 8, 9, [ref(first), ref(second)], [ref(second), ref(third)])
  end

  test "explicit zero is not replaced by a global default floor" do
    team = team(0, nil)
    person = person([team.id])
    policy(person, 0, 0)
    defaults(6, 7)

    assert {:ok, result} = Resolver.resolve(person)
    assert result.classification_level == 0
    assert result.clearance_level == 7
    assert result.sources.classification_level == Enum.sort([ref(person), ref(team)])
    assert result.sources.clearance_level == [ref(team)]
  end

  test "membership is reloaded rather than trusted from a supplied Person" do
    low = team(1, 2)
    high = team(8, 9)
    stale = person([low.id])
    {:ok, current} = People.update_person(stale, %{team_ids: [high.id]})

    assert {:ok, result} = Resolver.resolve(stale)
    assert result == resolved(current, 8, 9, [ref(high)], [ref(high)])

    {:ok, _} = People.update_person(current, %{team_ids: [low.id]})
    assert {:ok, result} = Resolver.resolve(%{stale | team_ids: [high.id]})
    assert result == resolved(stale, 1, 2, [ref(low)], [ref(low)])
  end

  test "synthetic Everyone is not a confidentiality membership" do
    everyone = People.everyone_team()
    policy(everyone, 100, 100)
    person = person([])

    assert {:ok, result} = Resolver.resolve(person)
    assert result == resolved(person, 0, 0, [ref(person)], [ref(person)])
  end

  test "confirmed deleted membership teams are ignored, not read through orphaned policies" do
    deleted = team(100, 100)
    person = person([deleted.id])
    Repo.delete!(deleted)

    assert {:ok, result} = Resolver.resolve(person)
    assert result == resolved(person, 0, 0, [ref(person)], [ref(person)])
    assert Resolver.resolve(deleted) == {:error, :not_found}
  end

  test "teams resolve their own independent overrides without nested inheritance" do
    team = team(nil, 0)
    defaults(5, 8)

    assert {:ok, result} = Resolver.resolve(team)
    assert result == resolved(team, 5, 0, [ref(team)], [ref(team)])
  end

  test "merged person aliases use the survivor's current membership and policy" do
    retired = person([])
    survivor = person([])
    Repo.delete!(retired)

    survivor =
      survivor
      |> Person.merge_result_changeset(%{merged_person_ids: [retired.id]})
      |> Repo.update!()

    policy(survivor, 4, 6)

    assert {:ok, result} = Resolver.resolve(retired)
    assert result == resolved(survivor, 4, 6, [ref(survivor)], [ref(survivor)])

    assert {:ok, results} = Resolver.resolve_many([retired, survivor])
    assert results[ref(retired)] == result
    assert results[ref(survivor)] == result
  end

  test "invalid, unsupported and missing targets do not become default policy" do
    person = person([])
    Repo.delete!(person)

    assert Resolver.resolve(nil) == {:error, :invalid_resource}
    assert Resolver.resolve({"person", "01"}) == {:error, :invalid_resource}
    assert Resolver.resolve({"workflow", 1}) == {:error, :unsupported_resource}
    assert Resolver.resolve(person) == {:error, :not_found}
    assert Resolver.resolve_many([person, {"unknown", 1}]) == {:error, :invalid_resource}
    assert Resolver.resolve_many(nil) == {:error, :invalid_resource}
    assert Resolver.resolve_many([]) == {:ok, %{}}
  end

  test "malformed defaults are errors instead of permissive fallback values" do
    person = person([])
    SystemConfig.set_config("system.confidentiality.clearance_level", "invalid")

    assert Resolver.resolve(person) == {:error, :invalid_confidentiality_defaults}
  end

  test "repository lookup failures propagate instead of being treated as deleted membership" do
    person = person([])
    parent = self()

    {pid, monitor} =
      spawn_monitor(fn ->
        result =
          try do
            Resolver.resolve(person)
          rescue
            error -> {:raised, error.__struct__}
          end

        send(parent, {:resolution_result, result})
      end)

    assert_receive {:resolution_result, {:raised, DBConnection.OwnershipError}}, 5_000
    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}, 5_000
  end

  test "batch reads are shared across people and duplicate requested coordinates" do
    team = team(4, 6)
    people = Enum.map(1..5, fn _ -> person([team.id]) end)
    handler = {__MODULE__, make_ref()}
    owner = self()

    :ok =
      :telemetry.attach(
        handler,
        [:zaq, :repo, :query],
        fn _event, _measurements, metadata, pid ->
          if self() == pid, do: send(pid, {:resolution_query, metadata.source})
        end,
        owner
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:ok, results} = Resolver.resolve_many([team | people ++ people])
    assert map_size(results) == 6

    for person <- people do
      assert results[ref(person)] == resolved(person, 4, 6, [ref(team)], [ref(team)])
    end

    for source <- ["people", "teams", "resource_policies", "system_configs"] do
      assert_received {:resolution_query, ^source}
    end

    refute_received {:resolution_query, _source}
  end

  property "independent maxima ignore membership order, duplicates and lower-valued teams" do
    check all(
            personal <- tuple({integer(0..100), integer(0..100)}),
            levels <- list_of(tuple({integer(0..100), integer(0..100)}), max_length: 4)
          ) do
      teams =
        Enum.map(levels, fn {classification, clearance} -> team(classification, clearance) end)

      person = person(Enum.map(teams, & &1.id))
      policy(person, elem(personal, 0), elem(personal, 1))

      assert {:ok, original} = Resolver.resolve(person)

      assert original.classification_level ==
               Enum.max(Enum.map([personal | levels], &elem(&1, 0)))

      assert original.clearance_level == Enum.max(Enum.map([personal | levels], &elem(&1, 1)))

      duplicated = Enum.reverse(person.team_ids) ++ person.team_ids
      {:ok, _} = People.update_person(person, %{team_ids: duplicated})
      assert Resolver.resolve(person) == {:ok, original}

      lower = team(0, 0)
      {:ok, _} = People.update_person(person, %{team_ids: [lower.id | person.team_ids]})
      assert {:ok, extended} = Resolver.resolve(person)
      assert extended.classification_level == original.classification_level
      assert extended.clearance_level == original.clearance_level
    end
  end

  defp person(team_ids) do
    {:ok, person} = People.create_person(%{full_name: "Resolution subject", team_ids: team_ids})
    person
  end

  defp team(classification, clearance) do
    {:ok, team} = People.create_team(%{name: "Hidden team #{System.unique_integer([:positive])}"})
    policy(team, classification, clearance)
    team
  end

  defp policy(resource, classification, clearance) do
    {type, id} = ref(resource)

    %ResourcePolicy{}
    |> ResourcePolicy.changeset(%{
      resource_type: type,
      resource_id: id,
      classification_level: classification,
      clearance_level: clearance
    })
    |> Repo.insert!()
  end

  defp defaults(classification, clearance) do
    {:ok, _} =
      SystemConfig.set_config("system.confidentiality.classification_level", classification)

    {:ok, _} = SystemConfig.set_config("system.confidentiality.clearance_level", clearance)
  end

  defp ref(%Person{id: id}), do: {"person", to_string(id)}
  defp ref(%Zaq.Accounts.Team{id: id}), do: {"team", to_string(id)}

  defp resolved(resource, classification, clearance, classification_sources, clearance_sources) do
    %{
      resource: ref(resource),
      classification_level: classification,
      clearance_level: clearance,
      sources: %{
        classification_level: Enum.sort(classification_sources),
        clearance_level: Enum.sort(clearance_sources)
      }
    }
  end
end
