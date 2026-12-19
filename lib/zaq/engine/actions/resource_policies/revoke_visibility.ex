defmodule Zaq.Engine.Actions.ResourcePolicies.RevokeVisibility do
  @moduledoc "Revokes one addressed read-only policy visibility grant."

  alias Zaq.Engine.Actions.ResourcePolicies.Contract
  alias Zaq.ResourcePolicies.VisibilityAdmin

  use Jido.Action,
    name: "revoke_resource_policy_visibility",
    description: "Revoke the identified grant for one recipient and scope",
    schema:
      Zoi.object(
        %{
          scope: Contract.visibility_scope(),
          recipient: Contract.visibility_recipient(),
          grant_id: Contract.version(1)
        },
        unrecognized_keys: :error
      ),
    output_schema: Zoi.object(%{revoked: Zoi.boolean()})

  @impl Jido.Action
  def run(%{scope: scope, recipient: recipient, grant_id: grant_id}, context) do
    case VisibilityAdmin.revoke(context[:actor], scope, recipient, grant_id) do
      {:ok, _} = result -> result
      {:error, reason} -> Contract.error(reason)
    end
  end
end
