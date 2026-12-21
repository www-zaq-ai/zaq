defmodule Zaq.Accounts.BOAuthorization do
  @moduledoc """
  Authorizes Back Office operations using the current persisted user's role.

  Callers supply an actor from an authenticated event or session. Role and
  permission bypass claims on the actor do not grant administrative authority.
  """

  alias Zaq.Accounts.BOActor

  @doc "Authorizes a named Back Office operation."
  def authorize(actor, :manage_resource_access) do
    case BOActor.current_user(actor) do
      {:ok, %{role: %{name: "super_admin"}} = user} -> {:ok, user}
      _ -> {:error, :unauthorized}
    end
  end

  def authorize(_actor, _operation), do: {:error, :unauthorized}
end
