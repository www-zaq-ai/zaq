defmodule Zaq.Engine.ResourcePolicyActionsTest do
  use Zaq.DataCase, async: true

  alias Zaq.Accounts
  alias Zaq.Accounts.People
  alias Zaq.AccountsFixtures
  alias Zaq.Engine.Actions.ResourcePolicies.{Contract, Create, Read, Update}
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Engine.Events
  alias Zaq.Event
  alias Zaq.NodeRouter
  alias Zaq.Permissions.ResourcePolicy
  alias Zaq.ResourcePolicies

  setup do
    user = AccountsFixtures.super_admin_fixture(%{must_change_password: false})
    {:ok, person} = People.create_person(%{full_name: "Policy target"})
    target = %{resource_type: "person", resource_id: to_string(person.id)}
    %{actor: %{user_id: user.id}, target: target}
  end

  test "validated Actions preserve explicit zero, reset and optimistic versions", ctx do
    execution = %{actor: ctx.actor}
    create = %{target: ctx.target, classification_level: 5, clearance_level: 0}
    assert {:ok, %{policy: created}} = Jido.Exec.run(Create, create, execution)
    assert %{classification_level: 5, clearance_level: 0, lock_version: 1} = created
    assert {:error, duplicate} = Jido.Exec.run(Create, create, execution)
    assert {:error, :already_exists} = Contract.error(duplicate)

    edit = %{target: ctx.target, expected_version: 1, classification_level: nil}
    assert {:ok, %{policy: edited}} = Jido.Exec.run(Update, edit, execution)
    assert %{classification_level: nil, clearance_level: 0, lock_version: 2} = edited
    assert {:error, stale} = Jido.Exec.run(Update, edit, execution)
    assert {:error, :conflict} = Contract.error(stale)

    assert {:ok, %{policies: [%{target: target, policy: ^edited}]}} =
             Jido.Exec.run(Read, %{targets: [ctx.target]}, execution)

    assert target == ctx.target

    assert {:error, _} =
             Jido.Exec.run(Read, %{targets: List.duplicate(ctx.target, 51)}, execution)

    missing = %{ctx.target | resource_id: "9223372036854775807"}
    assert {:error, _} = Jido.Exec.run(Read, %{targets: [ctx.target, missing]}, execution)
  end

  test "authority comes from the user's current persisted role", ctx do
    role = AccountsFixtures.role_fixture(%{meta: %{"permissions" => ["view_resource_policies"]}})
    user = AccountsFixtures.user_fixture(%{role: role, must_change_password: false})
    actor = %{user_id: user.id, role: %{name: "super_admin"}, skip_permissions: true}

    assert {:ok, %{policies: [%{policy: nil}]}} =
             Jido.Exec.run(Read, %{targets: [ctx.target]}, %{actor: actor})

    create = %{target: ctx.target, clearance_level: 2}
    assert {:error, _} = Jido.Exec.run(Create, create, %{actor: actor, skip_permissions: true})
    assert {:error, _} = Jido.Exec.run(Create, Map.put(create, :actor, ctx.actor), %{})

    assert {:ok, _} = Accounts.update_role(role, %{meta: %{}})
    assert {:error, _} = Jido.Exec.run(Read, %{targets: [ctx.target]}, %{actor: actor})
  end

  test "tool policies require the exact registered key", ctx do
    execution = %{actor: ctx.actor}
    target = %{resource_type: "agent_tool", resource_id: "resources.query"}
    unknown = %{target | resource_id: "resources.query.retired"}

    assert {:error, error} =
             Jido.Exec.run(Create, %{target: unknown, clearance_level: 0}, execution)

    assert {:error, :not_found} = Contract.error(error)

    assert {:ok, %{target: ^target, policy: %{clearance_level: 0, lock_version: 1}}} =
             Jido.Exec.run(Create, %{target: target, clearance_level: 0}, execution)

    assert {:ok, %{target: ^target, policy: %{clearance_level: nil, lock_version: 2}}} =
             Jido.Exec.run(
               Update,
               %{target: target, expected_version: 1, clearance_level: nil},
               execution
             )

    assert {:ok, %{policies: [%{target: ^target, policy: %{lock_version: 2}}]}} =
             Jido.Exec.run(Read, %{targets: [target]}, execution)
  end

  test "an Agent does not accept a clearance override, including zero and reset", ctx do
    target = %{resource_type: "configured_agent", resource_id: "default"}
    execution = %{actor: ctx.actor}

    assert {:error, error} =
             Jido.Exec.run(Create, %{target: target, clearance_level: 0}, execution)

    assert {:error, :unsupported_clearance} = Contract.error(error)

    assert {:ok, %{policy: %{lock_version: 1, clearance_level: nil}}} =
             Jido.Exec.run(Create, %{target: target, classification_level: 2}, execution)

    assert {:error, error} =
             Jido.Exec.run(
               Update,
               %{target: target, expected_version: 1, clearance_level: nil},
               execution
             )

    assert {:error, :unsupported_clearance} = Contract.error(error)
  end

  test "classification edits leave a retained ineligible clearance untouched", ctx do
    target = %{resource_type: "configured_agent", resource_id: "default"}

    %ResourcePolicy{}
    |> ResourcePolicy.changeset(Map.put(target, :clearance_level, 4))
    |> Repo.insert!()

    assert {:ok, %{policy: %{classification_level: 2, clearance_level: 4, lock_version: 2}}} =
             Jido.Exec.run(
               Update,
               %{target: target, expected_version: 1, classification_level: 2},
               %{actor: ctx.actor}
             )
  end

  test "channel clearance is independent per config and uses current BO authority", ctx do
    first = config_target("Disk one")
    second = config_target("Disk two")
    execution = %{actor: ctx.actor}
    request = %{target: first, classification_level: 3, clearance_level: 0}

    assert {:error, rejected} = Jido.Exec.run(Create, request, %{skip_permissions: true})
    assert {:error, :unauthorized} = Contract.error(rejected)

    missing = %{first | resource_id: "9223372036854775807"}

    assert {:error, missing_error} =
             Jido.Exec.run(Create, %{request | target: missing}, execution)

    assert {:error, :not_found} = Contract.error(missing_error)

    assert {:ok, %{policy: %{clearance_level: 0}}} = Jido.Exec.run(Create, request, execution)

    assert {:ok, %{policy: %{clearance_level: 5}}} =
             Jido.Exec.run(Create, %{target: second, clearance_level: 5}, execution)

    assert {:ok, %{policy: %{classification_level: 3, clearance_level: nil, lock_version: 2}}} =
             Jido.Exec.run(
               Update,
               %{target: first, expected_version: 1, clearance_level: nil},
               execution
             )

    assert {:ok,
            %{policies: [%{target: ^second, policy: %{clearance_level: 5, lock_version: 1}}]}} =
             Jido.Exec.run(Read, %{targets: [second]}, execution)
  end

  test "confidential Engine routes stay closed until deployment readiness", ctx do
    refute ResourcePolicies.ready?()

    for action <- [:read_resource_policies, :create_resource_policy, :update_resource_policy] do
      event = Events.build_resource_policy_event(action, %{target: ctx.target}, ctx.actor)

      assert %Event{request: nil, response: {:error, :resource_policies_unavailable}} =
               NodeRouter.dispatch(event)
    end
  end

  defp config_target(name) do
    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        name: name,
        provider: "disk",
        kind: "data_source",
        settings: %{"volumes" => [%{"name" => "docs", "path" => "docs"}]}
      })
      |> Repo.insert!()

    %{resource_type: "channel_config", resource_id: to_string(config.id)}
  end
end
