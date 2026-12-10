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

  test "validates the catalog output ceiling and room for input" do
    agent = %ConfiguredAgent{model_max_context_tokens: 5_000, generation_max_tokens: 5_000}
    model = %{limits: %{input: 4_000, output: 2_000}}

    assert {:generation_max_tokens, "must be at most 2000 tokens for this model"} in TokenBudget.errors(
             agent,
             model
           )

    assert {:error, :no_input_budget} = TokenBudget.input_capacity(5_000, 5_000, 4_000)
  end

  test "partial generation input validates the explicit catalog output ceiling" do
    agent = %ConfiguredAgent{model_max_context_tokens: nil, generation_max_tokens: 2_001}
    model = %{limits: %{output: 2_000}}

    assert TokenBudget.errors(agent, model) ==
             [generation_max_tokens: "must be at most 2000 tokens for this model"]
  end

  test "missing and incomplete metadata permit explicit settings without inferring support" do
    effort = %ConfiguredAgent{generation_max_tokens: 15, reasoning_effort: "future"}
    budget = %ConfiguredAgent{generation_max_tokens: 15, reasoning_budget_tokens: 1_024}

    for model <- [
          nil,
          model_with_reasoning(%{enabled: true}),
          model_with_reasoning(%{effort: %{supported: true, values: []}, token_budget: 512})
        ] do
      assert %{effort: %{status: :unknown, values: []}, tokens: %{status: :unknown}} =
               TokenBudget.reasoning_controls(model)

      assert TokenBudget.errors(effort, model) == []
      assert TokenBudget.errors(budget, model) == []
    end
  end

  test "effort follows explicit capability metadata rather than a hardcoded vocabulary" do
    model =
      model_with_reasoning(%{effort: %{supported: true, values: ["future", "low"]}})

    assert %{
             effort: %{status: :supported, values: ["future", "low"]},
             tokens: %{status: :unknown}
           } =
             TokenBudget.reasoning_controls(model)

    assert TokenBudget.errors(%ConfiguredAgent{reasoning_effort: "future"}, model) == []

    assert TokenBudget.errors(%ConfiguredAgent{reasoning_effort: "high"}, model) ==
             [reasoning_effort: "is not supported for this model and provider"]
  end

  test "explicit unsupported reasoning is rejected but can be left unset" do
    model = model_with_reasoning(%{enabled: false})
    assert TokenBudget.errors(%ConfiguredAgent{}, model) == []

    assert TokenBudget.errors(%ConfiguredAgent{reasoning_effort: "high"}, model) ==
             [reasoning_effort: "is not supported for this model and provider"]

    assert TokenBudget.errors(%ConfiguredAgent{reasoning_budget_tokens: 1_024}, model) ==
             [reasoning_budget_tokens: "is not supported for this model and provider"]

    effort_disabled = model_with_reasoning(%{effort: %{supported: false}})

    assert TokenBudget.errors(%ConfiguredAgent{reasoning_budget_tokens: 1_024}, effort_disabled) ==
             []

    assert TokenBudget.errors(%ConfiguredAgent{reasoning_effort: "high"}, effort_disabled) ==
             [reasoning_effort: "is not supported for this model and provider"]
  end

  test "a numeric range applies independently of effort and generation limits" do
    model = model_with_reasoning(%{token_budget: %{max: 8_192}})
    agent = %ConfiguredAgent{reasoning_budget_tokens: 6_000}

    assert %{tokens: %{status: :supported, min: nil, max: 8_192}} =
             TokenBudget.reasoning_controls(model)

    assert TokenBudget.errors(agent, model) == []

    assert TokenBudget.errors(%{agent | reasoning_effort: "none"}, model) ==
             [reasoning_budget_tokens: "cannot be combined with reasoning effort"]
  end

  property "explicit reasoning bounds accept their endpoints and reject values beyond them" do
    check all(minimum <- integer(2..2_000), width <- integer(0..10_000)) do
      maximum = minimum + width
      model = model_with_reasoning(%{token_budget: %{min: minimum, max: maximum}})

      for budget <- [minimum, maximum] do
        assert TokenBudget.errors(%ConfiguredAgent{reasoning_budget_tokens: budget}, model) == []
      end

      assert TokenBudget.errors(%ConfiguredAgent{reasoning_budget_tokens: minimum - 1}, model) ==
               [reasoning_budget_tokens: "must be at least #{minimum} tokens"]

      assert TokenBudget.errors(%ConfiguredAgent{reasoning_budget_tokens: maximum + 1}, model) ==
               [reasoning_budget_tokens: "must be at most #{maximum} tokens for this model"]
    end
  end

  defp model_with_reasoning(reasoning), do: %{capabilities: %{reasoning: reasoning}}
end
