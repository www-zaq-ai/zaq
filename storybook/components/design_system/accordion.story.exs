defmodule Storybook.Components.DesignSystem.Accordion do
  use PhoenixStorybook.Story, :component

  def function, do: &ZaqWeb.Components.DesignSystem.Accordion.accordion/1
  def description, do: "Native disclosure with a keyboard-accessible summary."

  def variations do
    [
      %Variation{
        id: :collapsed,
        attributes: %{id: "collapsed-delivery", label: "Delivery details"},
        slots: ["<p>Shipment is awaiting collection.</p>"]
      },
      %Variation{
        id: :expanded,
        attributes: %{id: "expanded-delivery", label: "Delivery details", open: true},
        slots: ["<p>Shipment was received at the distribution center.</p>"]
      }
    ]
  end
end
