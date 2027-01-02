defmodule Storybook.Components.Forms.RadioGroup do
  use PhoenixStorybook.Story, :component

  def function, do: &ZaqWeb.Components.DesignSystem.RadioGroup.radio_group/1
  def description, do: "Native single-choice inputs with plain and segmented presentation."

  def variations do
    [
      %Variation{id: :plain, attributes: attributes("plain")},
      %Variation{id: :segmented, attributes: Map.put(attributes("segmented"), :variant, :segmented)},
      %Variation{id: :disabled, attributes: Map.put(attributes("disabled"), :disabled, true)}
    ]
  end

  defp attributes(id) do
    %{
      id: "visibility-#{id}",
      name: "visibility-#{id}",
      label: "Visibility",
      options: [{"Internal", "internal"}, {"Public", "public"}],
      selected: "internal"
    }
  end
end
