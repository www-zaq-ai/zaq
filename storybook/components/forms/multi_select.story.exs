defmodule Storybook.Components.Forms.MultiSelect do
  use PhoenixStorybook.Story, :component

  def function, do: &ZaqWeb.Components.DesignSystem.MultiSelect.multi_select/1
  def description, do: "Native multiple selection with hints and validation."

  def variations do
    [
      %Variation{
        id: :selected,
        attributes: Map.merge(attributes("selected"), %{selected: ["email"], hint: "Select one or more channels."})
      },
      %Variation{
        id: :invalid,
        attributes: Map.put(attributes("invalid"), :errors, ["Select a channel."])
      },
      %Variation{id: :disabled, attributes: Map.put(attributes("disabled"), :disabled, true)}
    ]
  end

  defp attributes(id) do
    %{
      id: "channels-#{id}",
      name: "channels-#{id}[]",
      label: "Notification channels",
      options: [{"Email", "email"}, {"Chat", "chat"}, {"SMS", "sms"}]
    }
  end
end
