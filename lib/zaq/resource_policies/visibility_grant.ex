defmodule Zaq.ResourcePolicies.VisibilityGrant do
  @moduledoc """
  An explicit right for a Person or Team to view a policy's classification.

  A resource grant uses canonical owner coordinates. A resource-type grant is
  explicit and Team-only. Neither scope grants content access or administration.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias Zaq.Accounts.{Person, Team}
  alias Zaq.ResourcePolicies.ResourceRef

  schema "policy_visibility_grants" do
    field :scope, Ecto.Enum, values: [:resource, :resource_type]
    field :resource_type, :string
    field :resource_id, :string
    belongs_to :person, Person
    belongs_to :team, Team
    timestamps(type: :utc_datetime)
  end

  @doc "Validates scope and coordinates; callers must verify target and grantor authority."
  def changeset(grant, attrs) do
    grant
    |> cast(attrs, [:scope, :resource_type, :resource_id, :person_id, :team_id])
    |> validate_required([:scope, :resource_type])
    |> validate_scope()
    |> foreign_key_constraint(:person_id)
    |> foreign_key_constraint(:team_id)
    |> check_constraint(:scope, name: :policy_visibility_grants_scope_check)
    |> unique_constraint(:scope, name: :policy_visibility_grants_person_resource_unique)
    |> unique_constraint(:scope, name: :policy_visibility_grants_team_resource_unique)
    |> unique_constraint(:scope, name: :policy_visibility_grants_team_type_unique)
  end

  defp validate_scope(changeset) do
    case {get_field(changeset, :scope), get_field(changeset, :person_id),
          get_field(changeset, :team_id)} do
      {:resource, person, nil} when is_integer(person) -> validate_resource(changeset)
      {:resource, nil, team} when is_integer(team) -> validate_resource(changeset)
      {:resource_type, nil, team} when is_integer(team) -> validate_resource_type(changeset)
      _ -> add_error(changeset, :scope, "requires the appropriate Person or Team")
    end
  end

  defp validate_resource(changeset) do
    type = get_field(changeset, :resource_type)
    id = get_field(changeset, :resource_id)

    case ResourceRef.new({type, id}) do
      {:ok, {^type, ^id}} -> changeset
      _ -> add_error(changeset, :resource_id, "must be a canonical resource ID")
    end
  end

  defp validate_resource_type(changeset) do
    changeset
    |> validate_change(:resource_type, fn :resource_type, type ->
      if ResourceRef.visibility_type?(type), do: [], else: [resource_type: "is not supported"]
    end)
    |> require_no_resource_id()
  end

  defp require_no_resource_id(changeset) do
    if is_nil(get_field(changeset, :resource_id)),
      do: changeset,
      else: add_error(changeset, :resource_id, "must be absent for a resource type grant")
  end
end
