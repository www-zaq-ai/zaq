defmodule Zaq.Engine.PolicyVisibilityActionsTest do
  use Zaq.DataCase, async: true

  alias Zaq.Accounts
  alias Zaq.Accounts.People
  alias Zaq.AccountsFixtures

  alias Zaq.Engine.Actions.ResourcePolicies.{
    Contract,
    GrantVisibility,
    ListVisibilityGrants,
    RevokeVisibility
  }

  alias Zaq.Engine.Events
  alias Zaq.Event
  alias Zaq.NodeRouter
  alias Zaq.Permissions
  alias Zaq.ResourcePolicies.{Visibility, VisibilityAudit, VisibilityGrant}

  setup do
    role =
      AccountsFixtures.role_fixture(%{
        meta: %{"permissions" => ["manage_resource_policy_visibility"]}
      })

    user = AccountsFixtures.user_fixture(%{role: role, must_change_password: false})
    {:ok, team} = People.create_team(%{name: "Policy viewers"})
    {:ok, viewer} = People.create_person(%{full_name: "Viewer", team_ids: [team.id]})
    {:ok, owner} = People.create_person(%{full_name: "Policy target"})
    ref = %{resource_type: "person", resource_id: to_string(owner.id)}
    %{execution: %{actor: %{user_id: user.id}}, role: role, viewer: viewer, team: team, ref: ref}
  end

  test "exact grants and revocations are retriable and stale revocation cannot delete a new grant",
       ctx do
    grant_request = exact_request(ctx)
    target = {{ctx.ref.resource_type, ctx.ref.resource_id}, "person"}

    assert {:ok, %{grant: first}} = Jido.Exec.run(GrantVisibility, grant_request, ctx.execution)
    assert {:ok, %{grant: ^first}} = Jido.Exec.run(GrantVisibility, grant_request, ctx.execution)
    assert Visibility.allowed?(ctx.viewer.id, target)

    revoke = Map.put(grant_request, :grant_id, first.id)
    assert {:ok, %{revoked: true}} = Jido.Exec.run(RevokeVisibility, revoke, ctx.execution)
    assert {:ok, %{revoked: false}} = Jido.Exec.run(RevokeVisibility, revoke, ctx.execution)
    refute Visibility.allowed?(ctx.viewer.id, target)

    assert {:ok, %{grant: replacement}} =
             Jido.Exec.run(GrantVisibility, grant_request, ctx.execution)

    assert replacement.id != first.id
    assert {:error, stale} = Jido.Exec.run(RevokeVisibility, revoke, ctx.execution)
    assert {:error, :conflict} = Contract.error(stale)
    assert Visibility.allowed?(ctx.viewer.id, target)

    actor_id = ctx.execution.actor.user_id

    assert [{:grant, ^actor_id}, {:revoke, ^actor_id}] =
             Repo.all(
               from audit in VisibilityAudit,
                 where: audit.grant_id == ^first.id,
                 order_by: audit.id,
                 select: {audit.operation, audit.actor_id}
             )
  end

  test "type-wide grants are Team-only, cannot target Everyone, and list one addressed scope",
       ctx do
    scope = %{kind: "resource_type", resource_type: "person"}
    request = %{scope: scope, recipient: %{kind: "team", id: ctx.team.id}}
    everyone = Permissions.everyone_team_id()

    assert {:error, error} =
             Jido.Exec.run(GrantVisibility, put_in(request.recipient.id, everyone), ctx.execution)

    assert {:error, :not_found} = Contract.error(error)

    assert {:error, error} =
             Jido.Exec.run(
               GrantVisibility,
               %{request | recipient: %{kind: "person", id: ctx.viewer.id}},
               ctx.execution
             )

    assert {:error, :invalid_request} = Contract.error(error)
    assert {:ok, %{grant: team_grant}} = Jido.Exec.run(GrantVisibility, request, ctx.execution)

    assert {:ok, %{grant: exact_grant}} =
             Jido.Exec.run(GrantVisibility, exact_request(ctx), ctx.execution)

    assert {:ok, %{grants: [^team_grant], next_after_id: nil}} =
             Jido.Exec.run(ListVisibilityGrants, %{scope: scope}, ctx.execution)

    exact_team = %{request | scope: exact_request(ctx).scope}

    assert {:ok, %{grant: exact_team_grant}} =
             Jido.Exec.run(GrantVisibility, exact_team, ctx.execution)

    assert {:ok, %{grants: [^exact_grant], next_after_id: next_id}} =
             Jido.Exec.run(
               ListVisibilityGrants,
               %{scope: exact_team.scope, limit: 1},
               ctx.execution
             )

    assert next_id == exact_grant.id

    assert {:ok, %{grants: [^exact_team_grant], next_after_id: nil}} =
             Jido.Exec.run(
               ListVisibilityGrants,
               %{scope: exact_team.scope, limit: 1, after_id: next_id},
               ctx.execution
             )
  end

  test "revoked BO roles, caller flags and request actors cannot grant or enumerate visibility",
       ctx do
    assert {:ok, _} =
             Accounts.update_role(ctx.role, %{
               meta: %{"permissions" => ["view_resource_policies", "edit_resource_policies"]}
             })

    execution = %{
      actor:
        Map.merge(ctx.execution.actor, %{role: %{name: "super_admin"}, skip_permissions: true})
    }

    request = exact_request(ctx)

    assert {:error, denied} = Jido.Exec.run(GrantVisibility, request, execution)
    assert {:error, :unauthorized} = Contract.error(denied)

    assert {:error, denied} =
             Jido.Exec.run(ListVisibilityGrants, %{scope: request.scope}, execution)

    assert {:error, :unauthorized} = Contract.error(denied)

    assert {:error, _} =
             Jido.Exec.run(GrantVisibility, Map.put(request, :actor, execution.actor), %{})

    refute Repo.exists?(VisibilityGrant)
  end

  test "a failed grant audit rolls back the visibility change", ctx do
    Repo.query!(
      "ALTER TABLE policy_visibility_audits ADD CONSTRAINT test_reject_visibility_audit CHECK (operation <> 'grant') NOT VALID"
    )

    assert {:error, _} =
             Jido.Exec.run(GrantVisibility, exact_request(ctx), ctx.execution, timeout: 0)

    refute Repo.exists?(VisibilityGrant)
  end

  test "the routed Actions remain closed while readiness is false", ctx do
    for action <- [
          :list_resource_policy_visibility,
          :grant_resource_policy_visibility,
          :revoke_resource_policy_visibility
        ] do
      event = Events.build_resource_policy_event(action, exact_request(ctx), ctx.execution.actor)

      assert %Event{request: nil, response: {:error, :resource_policies_unavailable}} =
               NodeRouter.dispatch(event)
    end
  end

  defp exact_request(ctx) do
    %{
      scope: %{kind: "resource", target: ctx.ref},
      recipient: %{kind: "person", id: ctx.viewer.id}
    }
  end
end
