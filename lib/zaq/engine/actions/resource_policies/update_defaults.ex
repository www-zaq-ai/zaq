defmodule Zaq.Engine.Actions.ResourcePolicies.UpdateDefaults do
  @moduledoc "Atomically replaces both confidentiality defaults under Back Office authority."

  alias Zaq.Engine.Actions.ResourcePolicies.Contract
  alias Zaq.System

  use Jido.Action,
    name: "update_confidentiality_defaults",
    description: "Save both defaults at the expected version",
    schema:
      Zoi.object(
        %{
          classification_level: Contract.level(),
          clearance_level: Contract.level(),
          expected_version: Contract.version(0)
        },
        unrecognized_keys: :error
      ),
    output_schema: Contract.defaults()

  @impl Jido.Action
  def run(%{expected_version: version} = params, context) do
    case System.update_confidentiality_defaults(
           context[:actor],
           version,
           Contract.overrides(params)
         ) do
      {:ok, _} = result -> result
      {:error, reason} -> Contract.error(reason)
    end
  end
end
