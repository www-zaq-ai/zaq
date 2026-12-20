defmodule Zaq.Engine.Actions.ResourcePolicies.GrantVisibility do
  @moduledoc "Grants read-only resource policy visibility under current Back Office authority."

  alias Zaq.Engine.Actions.ResourcePolicies.Contract
  alias Zaq.ResourcePolicies.VisibilityAdmin

  use Jido.Action,
    name: "grant_resource_policy_visibility",
    description: "Grant read-only policy visibility for one recipient and scope",
    schema:
      Zoi.object(
        %{scope: Contract.visibility_scope(), recipient: Contract.visibility_recipient()},
        unrecognized_keys: :error
      ),
    output_schema: Zoi.object(%{grant: Contract.visibility_grant()})

  @impl Jido.Action
  def run(%{scope: scope, recipient: recipient}, context) do
    case VisibilityAdmin.grant(context[:actor], scope, recipient) do
      {:ok, grant} -> {:ok, %{grant: Contract.to_visibility_grant(grant)}}
      {:error, reason} -> Contract.error(reason)
    end
  end
end
