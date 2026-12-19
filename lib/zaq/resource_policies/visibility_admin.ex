defmodule Zaq.ResourcePolicies.VisibilityAdmin do
  @moduledoc """
  Back Office listing and mutation of read-only policy grants on a single scope.

  A grant is immutable. Revocation checks the addressed grant ID so a stale
  dialog cannot remove a new grant for the same recipient and scope.
  """

  import Ecto.Query

  alias Zaq.Accounts.{BOAuthorization, Person, Team}
  alias Zaq.Repo
  alias Zaq.ResourcePolicies
  alias Zaq.ResourcePolicies.{ResourceRef, VisibilityAudit, VisibilityGrant}

  @doc "Lists grants for the addressed scope, starting after the supplied grant ID."
  def list(actor, scope, limit, after_id)
      when limit in 1..50 and is_integer(after_id) and after_id in 0..9_223_372_036_854_775_807 do
    with {:ok, _user} <- authorize(actor),
         {:ok, scope} <- verify_scope(scope) do
      grants =
        scope
        |> scoped_grants()
        |> where([grant], grant.id > ^after_id)
        |> order_by([grant], asc: grant.id)
        |> limit(^(limit + 1))
        |> Repo.all()

      {page, remaining} = Enum.split(grants, limit)
      next_after_id = if remaining != [], do: List.last(page).id
      {:ok, %{grants: page, next_after_id: next_after_id}}
    end
  end

  def list(_, _, _, _), do: {:error, :invalid_request}

  @doc "Adds an addressed grant once, with audit evidence for the committed write."
  def grant(actor, scope, recipient) do
    with {:ok, user} <- authorize(actor),
         {:ok, scope} <- verify_scope(scope),
         {:ok, recipient} <- normalize_recipient(scope, recipient) do
      Repo.transact(fn -> insert_grant(user.id, scope, recipient) end)
    end
  end

  @doc "Removes the addressed grant without revoking other scopes or a concurrent re-grant."
  def revoke(actor, scope, recipient, grant_id)
      when is_integer(grant_id) and grant_id in 1..9_223_372_036_854_775_807 do
    with {:ok, user} <- authorize(actor),
         {:ok, scope} <- verify_scope(scope),
         {:ok, recipient} <- normalize_recipient(scope, recipient) do
      Repo.transact(fn -> delete_grant(user.id, scope, recipient, grant_id) end)
    end
  end

  def revoke(_, _, _, _), do: {:error, :invalid_request}

  defp authorize(actor), do: BOAuthorization.authorize(actor, :manage_resource_policy_visibility)

  defp verify_scope(%{kind: "resource", target: target}) do
    with {:ok, {{type, id}, _kind}} <- ResourcePolicies.verify_visibility_target(target) do
      {:ok, %{scope: :resource, resource_type: type, resource_id: id}}
    end
  end

  defp verify_scope(%{kind: "resource_type", resource_type: type}) do
    if ResourceRef.visibility_type?(type),
      do: {:ok, %{scope: :resource_type, resource_type: type}},
      else: {:error, :invalid_resource}
  end

  defp verify_scope(_), do: {:error, :invalid_request}

  defp normalize_recipient(%{scope: :resource}, %{kind: "person", id: id})
       when is_integer(id) and id in 1..9_223_372_036_854_775_807,
       do: {:ok, %{person_id: id}}

  defp normalize_recipient(_scope, %{kind: "team", id: id})
       when is_integer(id) and id in 1..9_223_372_036_854_775_807,
       do: {:ok, %{team_id: id}}

  defp normalize_recipient(_, _), do: {:error, :invalid_request}

  defp lock_recipient(%{person_id: id}) do
    from(person in Person, where: person.id == ^id and person.status == "active")
    |> lock_existing()
  end

  defp lock_recipient(%{team_id: id}) do
    from(team in Team,
      where: team.id == ^id and (is_nil(team.system_key) or team.system_key != "everyone")
    )
    |> lock_existing()
  end

  defp lock_existing(query) do
    if Repo.one(from row in query, select: true, lock: "FOR SHARE"),
      do: :ok,
      else: {:error, :not_found}
  end

  defp insert_grant(actor_id, scope, recipient) do
    with :ok <- lock_recipient(recipient) do
      persist_grant(actor_id, scope, recipient)
    end
  end

  defp persist_grant(actor_id, scope, recipient) do
    %VisibilityGrant{}
    |> VisibilityGrant.changeset(Map.merge(scope, recipient))
    |> Repo.insert(on_conflict: :nothing)
    |> case do
      {:ok, %{id: nil}} -> existing_grant(scope, recipient)
      {:ok, grant} -> audit(actor_id, grant, :grant, grant)
      error -> error
    end
  end

  defp existing_grant(scope, recipient) do
    case scope |> addressed_grant(recipient) |> Repo.one() do
      nil -> {:error, :conflict}
      grant -> {:ok, grant}
    end
  end

  defp delete_grant(actor_id, scope, recipient, grant_id) do
    query = addressed_grant(scope, recipient)

    case query
         |> where([grant], grant.id == ^grant_id)
         |> select([grant], grant)
         |> Repo.delete_all() do
      {1, [grant]} -> audit(actor_id, grant, :revoke, %{revoked: true})
      {0, []} -> if Repo.exists?(query), do: {:error, :conflict}, else: {:ok, %{revoked: false}}
    end
  end

  defp audit(actor_id, grant, operation, result) do
    audit =
      grant
      |> Map.take([:scope, :resource_type, :resource_id, :person_id, :team_id])
      |> Map.merge(%{grant_id: grant.id, actor_id: actor_id, operation: operation})

    with {:ok, _} <- Repo.insert(struct!(VisibilityAudit, audit)), do: {:ok, result}
  end

  defp addressed_grant(scope, recipient),
    do: scope |> scoped_grants() |> where(^Map.to_list(recipient))

  defp scoped_grants(%{scope: :resource, resource_type: type, resource_id: id}) do
    from grant in VisibilityGrant,
      where:
        grant.scope == :resource and grant.resource_type == ^type and grant.resource_id == ^id
  end

  defp scoped_grants(%{scope: :resource_type, resource_type: type}) do
    from grant in VisibilityGrant,
      where: grant.scope == :resource_type and grant.resource_type == ^type
  end
end
