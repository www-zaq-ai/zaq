defmodule Storybook.Components.Forms.TokenBudget do
  use PhoenixStorybook.Story, :component

  def function, do: &ZaqWeb.Components.DesignSystem.TokenBudget.token_budget/1

  def description,
    do: "Per-call context, generation reservation, and model-specific reasoning controls."

  def variations do
    [
      %Variation{
        id: :reasoning_effort,
        attributes: %{
          id: "effort-budget",
          form: form("effort"),
          provider: :openai,
          model: %{
            limits: %{context: 128_000, output: 16_384, input: 110_000},
            capabilities: %{
              reasoning: %{enabled: true, effort: %{supported: true, values: ~w(low medium high)}}
            }
          }
        }
      },
      %Variation{
        id: :numeric_reasoning,
        attributes: %{
          id: "numeric-budget",
          form: form("numeric"),
          provider: :anthropic,
          model: %{
            limits: %{context: 128_000, output: 16_384},
            capabilities: %{reasoning: %{enabled: true, token_budget: %{min: 1_024, max: 8_192}}}
          }
        }
      },
      %Variation{
        id: :unknown_model,
        attributes: %{id: "unknown-budget", form: form("unknown")}
      }
    ]
  end

  defp form(name) do
    Phoenix.Component.to_form(
      %{"model_max_context_tokens" => "128000", "generation_max_tokens" => "4096"},
      as: name
    )
  end
end
