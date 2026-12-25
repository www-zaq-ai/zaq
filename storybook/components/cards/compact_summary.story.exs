defmodule Storybook.Components.Cards.CompactSummary do
  use PhoenixStorybook.Story, :component

  def function, do: &ZaqWeb.Components.DesignSystem.CompactSummary.compact_summary/1
  def description, do: "Compact metrics with an optional identifier, status, and action."

  def variations do
    [
      %Variation{
        id: :active,
        attributes: %{
          id: "active-dispatch",
          title: "Active dispatch",
          identifier: "dispatch-2026-00912734259083582"
        },
        slots: [
          "<:metric label=\"Parcels\">3</:metric>",
          "<:metric label=\"Days left\" tone={:warning}>8</:metric>",
          "<:status><p>Service reachable</p></:status>",
          "<:action><a href=\"#dispatches\">View dispatches</a></:action>"
        ]
      },
      %Variation{
        id: :pending,
        attributes: %{id: "pending-dispatch", title: "Dispatch awaiting assignment"},
        slots: ["<:metric label=\"Parcels\">0</:metric>"]
      }
    ]
  end
end
