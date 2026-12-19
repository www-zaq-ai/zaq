defmodule Zaq.Engine.ConfidentialityDefaultsActionsTest do
  use Zaq.DataCase, async: true

  alias Zaq.AccountsFixtures
  alias Zaq.Engine.Actions.ResourcePolicies.{ReadDefaults, UpdateDefaults}
  alias Zaq.Engine.Events
  alias Zaq.Event
  alias Zaq.NodeRouter
  alias Zaq.System, as: SystemConfig

  test "defaults updates are versioned, atomic, and audited once for the winning write" do
    user = AccountsFixtures.super_admin_fixture(%{must_change_password: false})
    context = %{actor: %{user_id: user.id}}
    params = %{classification_level: 5, clearance_level: 0, expected_version: 0}

    assert {:ok, %{classification_level: 0, clearance_level: 0, version: 0}} =
             Jido.Exec.run(ReadDefaults, %{}, context)

    assert {:ok, %{classification_level: 5, clearance_level: 0, version: 1}} =
             Jido.Exec.run(UpdateDefaults, params, context)

    assert {:error, _} =
             Jido.Exec.run(UpdateDefaults, %{params | classification_level: 8}, context)

    assert {:error, _} = Jido.Exec.run(UpdateDefaults, %{params | clearance_level: -1}, context)

    assert %{
             "actor_id" => actor_id,
             "target" => "system.confidentiality",
             "before" => %{"classification_level" => 0, "clearance_level" => 0, "version" => 0},
             "after" => %{"classification_level" => 5, "clearance_level" => 0, "version" => 1}
           } = SystemConfig.get_config("system.confidentiality.audit.1") |> Jason.decode!()

    assert actor_id == user.id
    assert is_nil(SystemConfig.get_config("system.confidentiality.audit.2"))

    assert {:ok, %{classification_level: 5, clearance_level: 0}} =
             SystemConfig.get_confidentiality_defaults()
  end

  test "an audit insert failure rolls back both defaults and the version" do
    user = AccountsFixtures.super_admin_fixture(%{must_change_password: false})
    context = %{actor: %{user_id: user.id}}
    SystemConfig.set_config("system.confidentiality.audit.1", "existing audit")

    params = %{classification_level: 5, clearance_level: 6, expected_version: 0}
    assert {:error, _} = Jido.Exec.run(UpdateDefaults, params, context)

    assert {:ok, %{classification_level: 0, clearance_level: 0, version: 0}} =
             Jido.Exec.run(ReadDefaults, %{}, context)

    assert SystemConfig.get_config("system.confidentiality.audit.1") == "existing audit"
  end

  test "view authority cannot update defaults and caller flags cannot grant it" do
    role = AccountsFixtures.role_fixture(%{meta: %{"permissions" => ["view_resource_policies"]}})
    user = AccountsFixtures.user_fixture(%{role: role, must_change_password: false})
    actor = %{user_id: user.id, skip_permissions: true}

    assert {:ok, _} = Jido.Exec.run(ReadDefaults, %{}, %{actor: actor})
    params = %{classification_level: 3, clearance_level: 1, expected_version: 0}
    assert {:error, _} = Jido.Exec.run(UpdateDefaults, params, %{actor: actor})
    assert {:error, _} = Jido.Exec.run(ReadDefaults, %{}, %{skip_permissions: true})
  end

  test "a malformed stored default cannot be edited or treated as zero" do
    user = AccountsFixtures.super_admin_fixture(%{must_change_password: false})
    context = %{actor: %{user_id: user.id}}
    SystemConfig.set_config("system.confidentiality.clearance_level", "invalid")

    assert {:error, _} = Jido.Exec.run(ReadDefaults, %{}, context)
    params = %{classification_level: 3, clearance_level: 1, expected_version: 0}
    assert {:error, _} = Jido.Exec.run(UpdateDefaults, params, context)
    assert SystemConfig.get_config("system.confidentiality.clearance_level") == "invalid"
    assert is_nil(SystemConfig.get_config("system.confidentiality.classification_level"))
  end

  test "routed defaults stay disabled even for a super administrator" do
    user = AccountsFixtures.super_admin_fixture(%{must_change_password: false})

    for action <- [:read_confidentiality_defaults, :update_confidentiality_defaults] do
      event = Events.build_resource_policy_event(action, %{}, %{user_id: user.id})

      assert %Event{response: {:error, :resource_policies_unavailable}} =
               NodeRouter.dispatch(event)
    end
  end
end
