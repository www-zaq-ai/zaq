defmodule Zaq.Engine.Actions.ResourcePolicies.Read do
  @moduledoc "Reads explicit resource policies under current Back Office view authority."

  alias Zaq.Engine.Actions.ResourcePolicies.Contract
  alias Zaq.ResourcePolicies

  use Jido.Action,
    name: "read_resource_policies",
    description: "Read policy overrides for verified resource targets",
    schema: Zoi.object(%{targets: Contract.targets()}, unrecognized_keys: :error),
    output_schema:
      Zoi.object(%{
        policies:
          Zoi.array(
            Zoi.object(%{
              target: Contract.coordinate(),
              policy: Contract.policy() |> Zoi.nullable()
            })
          )
      })

  @impl Jido.Action
  def run(%{targets: targets}, context) do
    case ResourcePolicies.read_targets(context[:actor], targets) do
      {:ok, entries} -> {:ok, %{policies: Enum.map(entries, &Contract.to_entry/1)}}
      {:error, reason} -> Contract.error(reason)
    end
  end
end
