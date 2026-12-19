defmodule Zaq.Engine.Actions.ResourcePolicies.ReadDefaults do
  @moduledoc "Reads versioned confidentiality defaults under Back Office view authority."

  alias Zaq.Engine.Actions.ResourcePolicies.Contract
  alias Zaq.System

  use Jido.Action,
    name: "read_confidentiality_defaults",
    description: "Read the current confidentiality defaults and version",
    schema: Zoi.object(%{}, unrecognized_keys: :error),
    output_schema: Contract.defaults()

  @impl Jido.Action
  def run(_params, context) do
    case System.read_confidentiality_defaults(context[:actor]) do
      {:ok, _} = result -> result
      {:error, reason} -> Contract.error(reason)
    end
  end
end
