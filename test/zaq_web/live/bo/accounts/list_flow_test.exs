defmodule ZaqWeb.Live.BO.Accounts.ListFlowTest do
  use ExUnit.Case, async: true

  alias Zaq.Accounts.Role
  alias ZaqWeb.Live.BO.Accounts.ListFlow

  test "reports a failed deletion and keeps the existing list" do
    role = %Role{id: 42, name: "reviewer"}
    socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, flash: %{}, roles: [role]}}

    opts = [
      fetch: fn "42" -> role end,
      delete: fn ^role -> {:error, :delete_failed} end,
      reload: fn -> flunk("reloaded roles after a failed deletion") end,
      assign_key: :roles,
      success_message: "Role deleted.",
      error_message: "Could not delete role. It may still have users."
    ]

    assert {:noreply, updated_socket} = ListFlow.handle_delete(socket, "42", opts)

    assert Phoenix.Flash.get(updated_socket.assigns.flash, :error) ==
             "Could not delete role. It may still have users."

    assert Phoenix.Flash.get(updated_socket.assigns.flash, :info) == nil
    assert updated_socket.assigns.roles == [role]
  end
end
