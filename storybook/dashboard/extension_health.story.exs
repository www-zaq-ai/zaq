defmodule Storybook.Dashboard.ExtensionHealth do
  @moduledoc false
  use PhoenixStorybook.Story, :component

  alias Zaq.Engine.Extension.Health
  alias ZaqWeb.Components.ExtensionHealth

  def function, do: &ExtensionHealth.extension_health/1

  def variations do
    for {status, detailed_id} <- [
          unconfigured: :unconfigured_detailed,
          checking: :checking_detailed,
          healthy: :healthy_detailed,
          unreachable: :unreachable_detailed,
          error: :error_detailed
        ],
        {variant, id} <- [compact: status, detailed: detailed_id] do
      health = %Health{
        status: status,
        checked_at: if(status in [:healthy, :unreachable, :error], do: ~U[2026-11-14 08:00:00Z]),
        response_time_ms: if(status == :healthy, do: 42)
      }

      %Variation{
        id: id,
        attributes: %{id: "extension-health-#{id}", health: health, variant: variant}
      }
    end
  end
end
