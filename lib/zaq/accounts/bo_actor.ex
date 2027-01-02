defmodule Zaq.Accounts.BOActor do
  @moduledoc "Validates a trusted BO actor against the current user record."

  alias Zaq.Accounts

  @doc "Returns the current enabled BO user and rejects missing, deleted, or password-blocked actors."
  def current_user(actor, opts \\ [])

  def current_user(actor, opts) when is_map(actor) and is_list(opts) do
    user_id = Map.get(actor, :user_id) || Map.get(actor, "user_id")
    allow_password_change? = Keyword.get(opts, :allow_password_change, false)

    case user_id && Accounts.get_user(user_id) do
      %{must_change_password: value} = user when not value or allow_password_change? ->
        {:ok, user}

      _ ->
        {:error, :unauthorized}
    end
  end

  def current_user(_actor, _opts), do: {:error, :unauthorized}

  @doc "Checks that the actor still represents the authenticated BO session."
  def current_session_user(%{user_id: id, bo_session_nonce: nonce} = actor)
      when id in 1..9_223_372_036_854_775_807 do
    case current_user(actor) do
      {:ok, %{bo_session_nonce: ^nonce} = user} -> {:ok, user}
      _ -> {:error, :action_not_authorized}
    end
  end

  def current_session_user(_actor), do: {:error, :action_not_authorized}

  @doc "Checks the current super administrator and the session that supplied the actor."
  def authorize_super_admin(actor) do
    case current_session_user(actor) do
      {:ok, %{role: %{name: "super_admin"}}} -> :ok
      _ -> {:error, :action_not_authorized}
    end
  end

  @doc "Returns the current administrator for an actor issued by Back Office."
  def current_admin(%{provider: "bo"} = actor) do
    case current_user(actor) do
      {:ok, %{role: %{name: role}}} = result when role in ["admin", "super_admin"] -> result
      _ -> {:error, :unauthorized}
    end
  end

  def current_admin(_actor), do: {:error, :unauthorized}
end
