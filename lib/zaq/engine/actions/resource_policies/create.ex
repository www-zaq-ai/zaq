defmodule Zaq.Engine.Actions.ResourcePolicies.Create do
  @moduledoc "Creates one policy under current Back Office add authority."

  alias Zaq.Engine.Actions.ResourcePolicies.Contract
  alias Zaq.ResourcePolicies

  use Jido.Action,
    name: "create_resource_policy",
    description: "Create an explicit policy on a verified target",
    schema:
      Zoi.object(Map.put(Contract.override_fields(), :target, Contract.target()),
        unrecognized_keys: :error
      ),
    output_schema: Zoi.object(%{target: Contract.coordinate(), policy: Contract.policy()})

  @impl Jido.Action
  def run(%{target: target} = params, context) do
    context[:actor]
    |> ResourcePolicies.create_for_target(target, Contract.overrides(params))
    |> Contract.mutation_result()
  end
end
