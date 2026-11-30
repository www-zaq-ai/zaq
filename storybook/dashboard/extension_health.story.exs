defmodule Storybook.Dashboard.ExtensionHealth do
  @moduledoc false
  use PhoenixStorybook.Story, :component

  alias Zaq.Engine.Extension.Health
  alias ZaqWeb.Components.ExtensionHealth

  def function, do: &ExtensionHealth.extension_health/1

  def variations do
    for {status, compact_id, detailed_id, response_time_us} <- [
          {:unconfigured, :unconfigured, :unconfigured_detailed, nil},
          {:checking, :checking, :checking_detailed, nil},
          {:healthy, :healthy, :healthy_detailed, 42_000},
          {:healthy, :sub_millisecond, :sub_millisecond_detailed, 350},
          {:unreachable, :unreachable, :unreachable_detailed, nil},
          {:error, :error, :error_detailed, nil}
        ],
        {variant, id} <- [compact: compact_id, detailed: detailed_id] do
      health = %Health{
        status: status,
        checked_at: if(status in [:healthy, :unreachable, :error], do: ~U[2026-11-14 08:00:00Z]),
        response_time_us: response_time_us
      }

      %Variation{
        id: id,
        attributes: %{id: "extension-health-#{id}", health: health, variant: variant}
      }
    end
  end
end
