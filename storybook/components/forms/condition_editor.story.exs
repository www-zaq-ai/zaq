defmodule Storybook.Components.Forms.ConditionEditor do
  use PhoenixStorybook.Story, :component

  alias ZaqWeb.Components.DesignSystem.ConditionEditor

  def function, do: &ConditionEditor.editor/1

  def description do
    "Nested AND/OR groups with fields, operators and values supplied by the host form."
  end

  def variations do
    fields = %{
      "active" => %{label: "Active", type: :boolean, operators: ~w(eq neq)},
      "amount" => %{label: "Amount", type: :number, operators: ~w(gte lt)},
      "labels" => %{label: "Labels", type: :string_list, operators: ~w(contains empty)}
    }

    [
      %Variation{
        id: :empty,
        attributes: %{
          id: "condition-empty",
          group: %{"match" => "all", "conditions" => []},
          fields: fields,
          target: nil
        }
      },
      %Variation{
        id: :nested,
        attributes: %{
          id: "condition-nested",
          fields: fields,
          target: nil,
          group: %{
            "match" => "all",
            "conditions" => [
              %{"key" => "active", "op" => "eq", "value" => false},
              %{
                "match" => "any",
                "conditions" => [
                  %{"key" => "amount", "op" => "gte", "value" => 10},
                  %{"key" => "labels", "op" => "contains", "value" => "review"}
                ]
              }
            ]
          }
        }
      }
    ]
  end
end
