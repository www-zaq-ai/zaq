defmodule Storybook.Components.DesignSystem.KeyValueList do
  use PhoenixStorybook.Story, :component

  def function, do: &ZaqWeb.Components.DesignSystem.KeyValueList.key_value_list/1
  def description, do: "Ordered terms and values in inline, stacked, or justified layouts."

  def variations do
    [
      %Variation{
        id: :inline,
        attributes: %{id: "inline-delivery"},
        slots: ["<:entry label=\"Destination\">Warehouse A</:entry>"]
      },
      %Variation{
        id: :stacked,
        attributes: %{id: "stacked-delivery", variant: :stacked},
        slots: [
          "<:entry label=\"Reference\">dispatch-2026-00912734259083582</:entry>",
          "<:entry label=\"Updated\">2026-02-11 13:15:27</:entry>"
        ]
      },
      %Variation{
        id: :justified,
        attributes: %{id: "justified-delivery", variant: :justified},
        slots: [
          "<:entry label=\"Priority\"><code>false</code></:entry>",
          "<:entry label=\"Attempts\"><code>0</code></:entry>"
        ]
      }
    ]
  end
end
