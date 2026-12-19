defmodule Zaq.Engine.Actions.ResourcePolicies.Update do
  @moduledoc "Edits one policy under current Back Office edit authority and optimistic locking."

  alias Zaq.Engine.Actions.ResourcePolicies.Contract
  alias Zaq.ResourcePolicies

  use Jido.Action,
    name: "update_resource_policy",
    description: "Set or reset explicit overrides on a verified target",
    schema:
      Zoi.object(
        Map.merge(Contract.override_fields(), %{
          target: Contract.target(),
          expected_version: Contract.version(1)
        }),
        unrecognized_keys: :error
      ),
    output_schema: Zoi.object(%{target: Contract.coordinate(), policy: Contract.policy()})

  @impl Jido.Action
  def run(%{target: target, expected_version: version} = params, context) do
    context[:actor]
    |> ResourcePolicies.update_for_target(target, version, Contract.overrides(params))
    |> Contract.mutation_result()
  end
end
