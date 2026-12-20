defmodule Zaq.ResourcePolicies.Visibility do
  @moduledoc """
  Read-only policy access for an authenticated Person.

  Derives recipients from current persisted membership, independently of content
  ACLs. The caller supplies the authenticated identity and owner-verified targets;
  neither caller-supplied teams nor implicit public grants participate.
  """

  import Ecto.Query

  alias Zaq.Accounts.Person
  alias Zaq.Repo
  alias Zaq.ResourcePolicies.VisibilityGrant

  @doc "Builds the recipient scope shared by single, batched and listing reads."
  def grants_query(person_id)
      when is_integer(person_id) and person_id in 1..9_223_372_036_854_775_807 do
    from grant in VisibilityGrant,
      join: person in Person,
      on: person.id == ^person_id and person.status == "active",
      left_join: team in assoc(grant, :team),
      where:
        grant.person_id == person.id or
          (not is_nil(team.id) and (is_nil(team.system_key) or team.system_key != "everyone") and
             fragment("? = ANY(?)", team.id, person.team_ids))
  end

  def grants_query(_), do: from(grant in VisibilityGrant, where: false)

  @doc "Checks one target returned by the owning policy target verifier."
  def allowed?(person_id, target),
    do: MapSet.member?(allowed_targets(person_id, [target]), target)

  @doc "Returns the permitted subset of up to 50 owner-verified targets."
  def allowed_targets(person_id, targets) when is_list(targets) and length(targets) in 1..50 do
    scope = Enum.reduce(targets, dynamic(false), &target_scope/2)

    grants =
      person_id
      |> grants_query()
      |> where(^scope)
      |> select([grant], {grant.scope, grant.resource_type, grant.resource_id})
      |> Repo.all()
      |> MapSet.new()

    targets
    |> Enum.filter(&permitted_target?(&1, grants))
    |> MapSet.new()
  end

  def allowed_targets(_person_id, _targets), do: MapSet.new()

  defp target_scope({{type, id}, governed_type}, scope) do
    dynamic(
      [grant],
      ^scope or
        (grant.scope == :resource and grant.resource_type == ^type and grant.resource_id == ^id) or
        (grant.scope == :resource_type and grant.resource_type == ^governed_type)
    )
  end

  defp permitted_target?({{type, id}, governed_type}, grants) do
    MapSet.member?(grants, {:resource, type, id}) or
      MapSet.member?(grants, {:resource_type, governed_type, nil})
  end
end
