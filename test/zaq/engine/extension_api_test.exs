defmodule Zaq.Engine.ExtensionApiTest do
  use Zaq.DataCase, async: true

  import Zaq.AccountsFixtures

  alias Zaq.Accounts
  alias Zaq.Accounts.User
  alias Zaq.Engine.Extension.Health
  alias Zaq.Event
  alias Zaq.NodeRouter
  alias Zaq.Repo

  test "authenticated confidential Engine Event returns only a connectivity snapshot" do
    user = user_fixture()
    {:ok, user} = Accounts.change_password(user, %{password: "StrongPass1!"})

    event =
      Event.new(%{}, :engine,
        actor: %{user_id: user.id},
        opts: [action: :extension_health, confidential: true]
      )

    assert %{response: {:ok, %Health{status: :unconfigured}}} = NodeRouter.dispatch(event)
  end

  test "missing actor, deleted actor and non-confidential reads cannot inspect health" do
    for actor <- [nil, %{}, %{person_id: nil}, %{user_id: -1}] do
      event =
        Event.new(%{}, :engine,
          actor: actor,
          opts: [action: :extension_health, confidential: true]
        )

      assert %{response: {:error, :unauthorized}} = NodeRouter.dispatch(event)
    end

    user = user_fixture()
    {:ok, user} = Accounts.change_password(user, %{password: "StrongPass1!"})
    event = Event.new(%{}, :engine, actor: %{user_id: user.id}, opts: [action: :extension_health])
    assert %{response: {:error, :unauthorized}} = NodeRouter.dispatch(event)
  end

  test "the pending bootstrap super admin can read only Connect health" do
    Repo.delete_all(User)
    role = Repo.get_by!(Accounts.Role, name: "super_admin")
    admin = Repo.insert!(%User{username: "admin", role_id: role.id, password_hash: "bootstrap"})

    read = fn request, action, actor, confidential ->
      request
      |> Event.new(:engine, actor: actor, opts: [action: action, confidential: confidential])
      |> NodeRouter.dispatch()
      |> Map.fetch!(:response)
    end

    actor = %{user_id: admin.id}
    request = %{purpose: :portal_connect}

    assert {:ok, %Health{}} = read.(request, :extension_health, actor, true)
    assert {:error, :unauthorized} = read.(request, :extension_health, actor, false)
    assert {:error, :unauthorized} = read.(request, :extension_health, %{user_id: -1}, true)
    assert {:error, :unauthorized} = read.(%{}, :extension_health, actor, true)

    for operation <- [:status, :prepare, :start] do
      assert {:error, :unauthorized} =
               read.(%{operation: operation}, :extension_enrollment, actor, true)
    end

    assert {:ok, _} = Accounts.change_password(admin, %{password: "StrongPass1!"})
    assert {:error, :unauthorized} = read.(request, :extension_health, actor, true)
  end

  test "license operations require a fresh super admin identity and a confidential event" do
    admin = super_admin_fixture(%{must_change_password: false})
    user = user_fixture(%{must_change_password: false})

    for {actor, confidential?} <- [
          {%{user_id: admin.id}, false},
          {%{user_id: user.id, skip_permissions: true}, true},
          {%{person_id: nil}, true}
        ],
        operation <- [:list, :inspect, :upload, :fetch] do
      event =
        Event.new(%{operation: operation}, :engine,
          actor: actor,
          opts: [action: :extension_licensing, confidential: confidential?]
        )

      assert %{response: {:error, :unauthorized}, request: nil} = NodeRouter.dispatch(event)
    end

    event =
      Event.new(%{operation: :activate}, :engine,
        actor: %{user_id: admin.id},
        opts: [action: :extension_licensing, confidential: true]
      )

    assert %{response: {:error, :invalid_argument}, request: nil} = NodeRouter.dispatch(event)
  end
end
