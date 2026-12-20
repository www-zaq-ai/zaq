defmodule Zaq.ResourcePolicies.VisibilityAudit do
  @moduledoc "Persistent evidence of a committed policy visibility grant or revocation."

  use Ecto.Schema

  schema "policy_visibility_audits" do
    field :grant_id, :integer
    field :actor_id, :integer
    field :operation, Ecto.Enum, values: [:grant, :revoke]
    field :scope, Ecto.Enum, values: [:resource, :resource_type]
    field :resource_type, :string
    field :resource_id, :string
    field :person_id, :integer
    field :team_id, :integer
    timestamps(type: :utc_datetime, updated_at: false)
  end
end
