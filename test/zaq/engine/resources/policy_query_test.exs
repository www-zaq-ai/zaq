defmodule Zaq.Engine.Resources.PolicyQueryTest do
  use Zaq.DataCase, async: true

  alias Zaq.Accounts
  alias Zaq.Accounts.People
  alias Zaq.AccountsFixtures
  alias Zaq.Agent.Tools.Resources.QueryResources
  alias Zaq.Engine.Events
  alias Zaq.Engine.Resources.Query
  alias Zaq.Event
  alias Zaq.NodeRouter
  alias Zaq.Permissions.ResourcePolicy
  alias Zaq.ResourcePolicies.VisibilityGrant

  @params %{mode: "query", resource_type: "resource_policy"}

  setup do
    {:ok, team} = People.create_team(%{name: "Policy viewers"})
    {:ok, viewer} = People.create_person(%{full_name: "Viewer", team_ids: [team.id]})
    %{team: team, viewer: viewer, context: %{actor: %{person: %{id: viewer.id}}}}
  end

  test "scoped fields and exact totals are evaluated before pagination", ctx do
    first = policy(ctx.viewer)
    second = policy(fixture_person())
    hidden = policy(fixture_person())
    grant(first, %{person_id: ctx.viewer.id})
    grant(second, %{team_id: ctx.team.id})
    grant(first, %{team_id: ctx.team.id})

    params = Map.merge(@params, %{limit: 1, offset: 1, sort_by: "resource_id"})

    assert {:ok, %{total_count: 2, count: 1, resources: [visible]}} =
             Query.execute(params, ctx.context)

    assert Map.keys(visible) |> Enum.sort() == [
             :classification_level,
             :resource_id,
             :resource_type
           ]

    refute visible.resource_id == hidden.resource_id

    assert {:ok, %{total_count: 2, count: 0, resources: []}} =
             Query.execute(%{params | offset: 2}, ctx.context)

    for id <- [hidden.id, 9_223_372_036_854_775_807] do
      assert {:ok, %{found: false, count: 0, total_count: 0, resource: nil}} =
               Query.execute(Map.put(@params, :id, to_string(id)), ctx.context)
    end

    assert {:ok, %{resource: %{classification_level: 0}}} =
             Query.execute(Map.put(@params, :id, first.id), ctx.context)

    assert {:ok, _} = People.update_person(ctx.viewer, %{team_ids: []})
    assert {:ok, %{total_count: 1}} = Query.execute(@params, ctx.context)
  end

  test "a scoped viewer cannot project, filter or sort by protected fields", ctx do
    row = policy(ctx.viewer)
    grant(row, %{person_id: ctx.viewer.id})

    assert {:error, {:unsupported_field, ["clearance_level"]}} =
             Query.execute(Map.put(@params, :fields, ["clearance_level"]), ctx.context)

    assert {:error, {:unsupported_filter, ["clearance_level"]}} =
             Query.execute(Map.put(@params, :filters, %{"clearance_level" => 5}), ctx.context)

    assert {:error, {:unsupported_sort, ["lock_version"]}} =
             Query.execute(Map.put(@params, :sort_by, "lock_version"), ctx.context)
  end

  test "only the trusted BO path projects administrative fields without a Person grant", ctx do
    row = policy(ctx.viewer)
    role = AccountsFixtures.role_fixture(%{meta: %{"permissions" => ["view_resource_policies"]}})
    user = AccountsFixtures.user_fixture(%{role: role, must_change_password: false})
    actor = %{user_id: user.id}
    params = Map.put(@params, :id, row.id)

    assert {:error, :unauthorized} =
             Query.execute(params, %{actor: actor, skip_permissions: true})

    assert {:error, :unauthorized} = Query.execute(params, %{actor: nil, skip_permissions: true})

    assert {:ok, %{resource: %{clearance_level: 5, lock_version: 1, id: id}}} =
             Query.execute(params, %{policy_bo_actor: actor})

    assert id == row.id
    assert {:ok, _} = Accounts.update_role(role, %{meta: %{}})
    assert {:error, :unauthorized} = Query.execute(params, %{policy_bo_actor: actor})
  end

  test "team type-wide grants count all permitted matching rows or return a bounded error", ctx do
    grant_type(ctx.team.id, "person")
    fixture_rows = for _ <- 1..51, do: policy(fixture_person())

    assert {:error, :policy_query_scope_too_broad} =
             Query.execute(Map.put(@params, :limit, 1), ctx.context)

    row = hd(fixture_rows)

    assert {:ok, %{total_count: 1, resources: [%{resource_id: id}]}} =
             Query.execute(
               Map.put(@params, :filters, %{
                 "resource_type" => "person",
                 "resource_id" => row.resource_id
               }),
               ctx.context
             )

    assert id == row.resource_id
  end

  test "both routed policy query audiences stay inactive" do
    user = AccountsFixtures.super_admin_fixture(%{must_change_password: false})
    actor = %{user_id: user.id}

    assert {:error, :resource_policies_unavailable} =
             QueryResources.run(@params, %{actor: actor, skip_permissions: true})

    assert %Event{response: {:error, :resource_policies_unavailable}} =
             @params |> Events.build_resource_policy_query_event(actor) |> NodeRouter.dispatch()
  end

  defp policy(person) do
    %ResourcePolicy{}
    |> ResourcePolicy.changeset(%{
      resource_type: "person",
      resource_id: to_string(person.id),
      classification_level: 0,
      clearance_level: 5
    })
    |> Repo.insert!()
  end

  defp fixture_person do
    {:ok, person} = People.create_person(%{full_name: "Target #{Ecto.UUID.generate()}"})
    person
  end

  defp grant(row, recipient) do
    attrs =
      Map.merge(recipient, %{
        scope: :resource,
        resource_type: row.resource_type,
        resource_id: row.resource_id
      })

    %VisibilityGrant{} |> VisibilityGrant.changeset(attrs) |> Repo.insert!()
  end

  defp grant_type(team_id, type) do
    %VisibilityGrant{}
    |> VisibilityGrant.changeset(%{scope: :resource_type, resource_type: type, team_id: team_id})
    |> Repo.insert!()
  end
end
