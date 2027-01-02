defmodule Storybook.Components.Feedback.OutcomeList do
  use PhoenixStorybook.Story, :component

  def function, do: &ZaqWeb.Components.DesignSystem.OutcomeList.outcome_list/1
  def description, do: "Status badges for ordered operation outcomes."

  def variations do
    [
      %Variation{
        id: :complete,
        attributes: %{
          id: "complete-import",
          outcomes: [%{identifier: "Result 1", status: "Applied", tone: :success}]
        }
      },
      %Variation{
        id: :partial,
        attributes: %{
          id: "partial-import",
          outcomes: [
            %{identifier: "Result 1", status: "Applied", tone: :success},
            %{identifier: "Result 2", status: "Invalid", tone: :danger}
          ]
        }
      }
    ]
  end
end
