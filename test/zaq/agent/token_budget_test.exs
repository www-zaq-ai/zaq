defmodule Zaq.Agent.TokenBudgetTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Agent.ConfiguredAgent
  alias Zaq.Agent.TokenBudget

  property "input capacity stays within the context and separate input limit" do
    check all(
            generation <- integer(1..100_000),
            spare_context <- integer(1..100_000),
            input_limit <- integer(1..100_000)
          ) do
      context = generation + spare_context

      assert {:ok, capacity} = TokenBudget.input_capacity(context, generation, input_limit)
      assert capacity == min(input_limit, max(1, floor(spare_context * 0.95)))
      assert capacity + generation <= context
    end
  end

  test "an unknown model permits explicit generation but offers no unverified reasoning controls" do
    agent = %ConfiguredAgent{model_max_context_tokens: 120_000, generation_max_tokens: 12_000}

    assert [] == TokenBudget.errors(agent, nil, :openai)

    assert %{status: :unknown, efforts: [], tokens: nil} =
             TokenBudget.reasoning_controls(nil, :openai)
  end

  test "validates the catalog output ceiling and room for input" do
    agent = %ConfiguredAgent{model_max_context_tokens: 5_000, generation_max_tokens: 5_000}
    model = %{limits: %{input: 4_000, output: 2_000}}

    assert {:generation_max_tokens, "must be at most 2000 tokens for this model"} in TokenBudget.errors(
             agent,
             model,
             :openai
           )

    assert {:error, :no_input_budget} = TokenBudget.input_capacity(5_000, 5_000, 4_000)
  end

  test "numeric reasoning cannot trigger an increase to the reserved generation limit" do
    model = %{
      capabilities: %{reasoning: %{enabled: true, token_budget: %{min: 1_024, max: 8_192}}}
    }

    agent = %ConfiguredAgent{model_max_context_tokens: 16_000, reasoning_budget_tokens: 4_096}

    assert [reasoning_budget_tokens: "requires at least 4097 generation tokens"] =
             TokenBudget.errors(agent, model, :anthropic)

    assert [] == TokenBudget.errors(%{agent | generation_max_tokens: 4_097}, model, :anthropic)
  end

  test "reasoning support alone does not imply numeric or effort support" do
    model = %{capabilities: %{reasoning: %{enabled: true}}}

    assert %{status: :automatic, efforts: [], tokens: nil} =
             TokenBudget.reasoning_controls(model, :openai)
  end
end
