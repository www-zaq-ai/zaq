defmodule Zaq.Engine.Actions.ResourcePolicies.ListVisibilityGrants do
  @moduledoc "Lists read-only policy grants for an addressed resource or resource type."

  alias Zaq.Engine.Actions.ResourcePolicies.Contract
  alias Zaq.ResourcePolicies.VisibilityAdmin

  use Jido.Action,
    name: "list_resource_policy_visibility",
    description: "List read-only policy visibility grants for one scope",
    schema:
      Zoi.object(
        %{
          scope: Contract.visibility_scope(),
          limit: Zoi.integer() |> Zoi.min(1) |> Zoi.max(50) |> Zoi.default(20),
          after_id: Contract.version(0) |> Zoi.default(0)
        },
        unrecognized_keys: :error
      ),
    output_schema:
      Zoi.object(%{
        grants: Zoi.array(Contract.visibility_grant()),
        next_after_id: Contract.version(1) |> Zoi.nullable()
      })

  @impl Jido.Action
  def run(%{scope: scope, limit: limit, after_id: after_id}, context) do
    case VisibilityAdmin.list(context[:actor], scope, limit, after_id) do
      {:ok, %{grants: grants} = page} ->
        {:ok, %{page | grants: Enum.map(grants, &Contract.to_visibility_grant/1)}}

      {:error, reason} ->
        Contract.error(reason)
    end
  end
end
