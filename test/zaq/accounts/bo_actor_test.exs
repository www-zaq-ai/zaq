defmodule Zaq.Accounts.BOActorTest do
  use Zaq.DataCase, async: true

  alias Zaq.Accounts.BOActor

  test "routing administration and authenticated super-admin sessions authorize independently" do
    admin = admin_fixture(%{must_change_password: false})
    super_admin = super_admin_fixture(%{must_change_password: false})
    staff = staff_fixture(%{must_change_password: false})
    admin_actor = %{provider: "bo", user_id: admin.id, bo_session_nonce: admin.bo_session_nonce}
    super_actor = %{user_id: super_admin.id, bo_session_nonce: super_admin.bo_session_nonce}

    assert {:ok, _} = BOActor.current_admin(admin_actor)
    assert {:error, :action_not_authorized} = BOActor.authorize_super_admin(admin_actor)
    assert :ok = BOActor.authorize_super_admin(super_actor)
    assert {:error, :unauthorized} = BOActor.current_admin(super_actor)
    assert {:error, :unauthorized} = BOActor.current_admin(%{admin_actor | user_id: staff.id})

    stale_actor = %{super_actor | bo_session_nonce: Ecto.UUID.generate()}
    assert {:error, :action_not_authorized} = BOActor.current_session_user(stale_actor)
    assert {:error, :action_not_authorized} = BOActor.authorize_super_admin(stale_actor)
    assert {:error, :action_not_authorized} = BOActor.current_session_user(nil)
  end
end
