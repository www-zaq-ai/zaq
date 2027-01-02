defmodule Zaq.Engine.Extension.ProviderPermissions do
  @moduledoc """
  Checks current People grants for a protected Gateway Action before dispatch.

  Permission authority comes from the authenticated stream and trusted ZAQ
  execution context. Neither the wire context nor Action arguments grant access.
  """

  alias Zaq.Accounts.{BOActor, PeoplePermissions}
  alias Zaq.Engine.Extension.{ProviderAccessFailure, ProviderContracts}
  alias Zaq.Engine.Extension.UI.Access

  def check(target, keys, definitions, publication) do
    with :ok <- authorize_source(target) do
      target
      |> check_grants(keys, definitions, publication)
      |> verify_disclosure(target, publication)
    end
  rescue
    _ in [DBConnection.ConnectionError, DBConnection.OwnershipError, Postgrex.Error] ->
      ProviderAccessFailure.failure(:authorization_unavailable)
  end

  defp verify_disclosure(
         {:error, {:provider_access, :permission_denied, _}} = denial,
         target,
         publication
       ) do
    # An agent's configured grant can be revoked while the People query runs.
    with :ok <- authorize_source(target),
         :ok <- verify_publication(publication),
         do: denial
  end

  defp verify_disclosure(result, _target, _publication), do: result

  @doc "Checks the People gate for a caller whose source authorization has already succeeded."
  def check_grants(_target, [], _definitions, _publication), do: :ok

  def check_grants(%{ui_authorization: {actor, owner, _, _}}, keys, definitions, publication) do
    with true <- Enum.all?(keys, &match?(%{available: true}, definitions[&1])),
         true <- Access.authorized?(actor, owner),
         true <- ProviderContracts.current_publication?(publication) do
      :ok
    else
      _ -> {:error, :action_not_authorized}
    end
  rescue
    _ in [DBConnection.ConnectionError, DBConnection.OwnershipError, Postgrex.Error] ->
      {:error, :action_not_authorized}
  end

  def check_grants(target, keys, definitions, publication) do
    with :ok <- verify_publication(publication) do
      decision = check_actor(target, keys)

      with :ok <- verify_publication(publication) do
        grant_result(decision, keys, definitions)
      end
    end
  rescue
    _ in [DBConnection.ConnectionError, DBConnection.OwnershipError, Postgrex.Error] ->
      ProviderAccessFailure.failure(:authorization_unavailable)
  end

  defp verify_publication(publication) do
    if ProviderContracts.current_publication?(publication),
      do: :ok,
      else: ProviderAccessFailure.failure(:authorization_unavailable)
  end

  defp check_availability(keys, definitions) do
    cond do
      Enum.all?(keys, &match?(%{available: true}, definitions[&1])) ->
        :ok

      Enum.all?(keys, &Map.has_key?(definitions, &1)) ->
        ProviderAccessFailure.failure(:permission_unavailable)

      true ->
        ProviderAccessFailure.failure(:authorization_unavailable)
    end
  end

  defp grant_result({:error, :action_not_authorized}, _keys, _definitions),
    do: ProviderAccessFailure.failure(:action_not_authorized)

  defp grant_result(decision, keys, definitions) do
    with :ok <- check_availability(keys, definitions), do: project_decision(decision, definitions)
  end

  defp project_decision({:missing, keys}, definitions) do
    missing = Enum.map(keys, fn key -> %{key: key, label: Map.fetch!(definitions, key).label} end)
    ProviderAccessFailure.failure(:permission_denied, missing)
  end

  defp project_decision({:error, code}, _definitions), do: ProviderAccessFailure.failure(code)
  defp project_decision(:ok, _definitions), do: :ok

  defp authorize_source(%{ui_authorization: {_, _, _, _}}), do: :ok
  defp authorize_source(%{authorize: authorize}) when is_function(authorize, 0), do: authorize.()
  defp authorize_source(_target), do: {:error, :action_not_authorized}

  defp check_actor(%{permission_actor: {%{kind: :system}, true}}, _keys), do: :ok

  defp check_actor(%{permission_actor: {actor, skip?}}, keys) do
    if skip? and super_admin?(actor) do
      :ok
    else
      PeoplePermissions.external_access(get_in(actor, [:person, :id]), keys)
    end
  end

  defp check_actor(_target, _keys), do: {:error, :action_not_authorized}

  defp super_admin?(%{user_id: id} = actor) when is_integer(id) and id > 0,
    do: match?({:ok, %{role: %{name: "super_admin"}}}, BOActor.current_user(actor))

  defp super_admin?(_actor), do: false
end
