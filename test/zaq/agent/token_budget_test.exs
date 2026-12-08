defmodule Zaq.Agent.TokenBudgetTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias ReqLLM.Providers.Azure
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

  test "OpenAI generation minimum follows the selected wire protocol" do
    responses = reasoning_model(:openai, "gpt-4.1-mini", %{enabled: true}, "openai_responses")
    chat = reasoning_model(:openai, "gpt-4.1-mini", %{enabled: true}, "openai_chat")

    assert TokenBudget.generation_minimum(responses, :openai) == 16
    assert TokenBudget.generation_minimum(chat, :openai) == 1

    assert [generation_max_tokens: "requires at least 16 generation tokens"] =
             TokenBudget.errors(%ConfiguredAgent{generation_max_tokens: 15}, responses, :openai)

    assert [] ==
             TokenBudget.errors(%ConfiguredAgent{generation_max_tokens: 16}, responses, :openai)

    assert [] == TokenBudget.errors(%ConfiguredAgent{generation_max_tokens: 1}, chat, :openai)
  end

  test "reasoning effort controls filter unknown values and reject unsupported controls" do
    model =
      reasoning_model(:openai, "gpt-4.1-mini", %{
        enabled: true,
        effort: %{supported: true, values: ["high", "future", "low"]}
      })

    assert %{status: :configurable, efforts: ["high", "low"], tokens: nil} =
             TokenBudget.reasoning_controls(model, :openai)

    assert [] ==
             TokenBudget.errors(
               %ConfiguredAgent{reasoning_effort: "low"},
               model,
               :openai
             )

    assert [reasoning_effort: "is not supported for this model and provider"] =
             TokenBudget.errors(
               %ConfiguredAgent{reasoning_effort: "future"},
               model,
               :openai
             )

    assert [reasoning_budget_tokens: "is not supported for this model and provider"] =
             TokenBudget.errors(
               %ConfiguredAgent{reasoning_budget_tokens: 1_024},
               model,
               :openai
             )
  end

  test "Anthropic legacy and adaptive thinking use different effort constraints" do
    legacy = anthropic_reasoning_model("claude-budget-legacy-fixture", ["enabled"])
    adaptive = anthropic_reasoning_model("claude-budget-adaptive-fixture", ["adaptive"])

    assert [reasoning_effort: "requires at least 1025 generation tokens"] =
             TokenBudget.errors(
               %ConfiguredAgent{generation_max_tokens: 1_024, reasoning_effort: "low"},
               legacy,
               :anthropic
             )

    assert [] ==
             TokenBudget.errors(
               %ConfiguredAgent{generation_max_tokens: 1_025, reasoning_effort: "low"},
               legacy,
               :anthropic
             )

    assert [] ==
             TokenBudget.errors(
               %ConfiguredAgent{generation_max_tokens: 1_024, reasoning_effort: "none"},
               legacy,
               :anthropic
             )

    assert %{status: :configurable, efforts: ["none", "low"], tokens: nil} =
             TokenBudget.reasoning_controls(adaptive, :anthropic)

    assert [] ==
             TokenBudget.errors(
               %ConfiguredAgent{generation_max_tokens: 1_024, reasoning_effort: "low"},
               adaptive,
               :anthropic
             )

    assert [reasoning_budget_tokens: "cannot be combined with reasoning effort"] =
             TokenBudget.errors(
               %ConfiguredAgent{reasoning_effort: "none", reasoning_budget_tokens: 1_024},
               legacy,
               :anthropic
             )
  end

  test "Gemini reasoning budget ranges follow model and catalog bounds" do
    for {model, minimum, maximum} <- gemini_reasoning_ranges() do
      assert %{status: :configurable, efforts: [], tokens: %{min: ^minimum, max: ^maximum}} =
               TokenBudget.reasoning_controls(model, :google)

      assert [] ==
               TokenBudget.errors(
                 budget_agent(%{reasoning_budget_tokens: minimum}),
                 model,
                 :google
               )

      assert [] ==
               TokenBudget.errors(
                 budget_agent(%{reasoning_budget_tokens: maximum}),
                 model,
                 :google
               )

      assert [
               reasoning_budget_tokens: "must be at least #{minimum} tokens"
             ] ==
               TokenBudget.errors(
                 budget_agent(%{reasoning_budget_tokens: minimum - 1}),
                 model,
                 :google
               )

      assert [
               reasoning_budget_tokens: "must be at most #{maximum} tokens for this model"
             ] ==
               TokenBudget.errors(
                 budget_agent(%{reasoning_budget_tokens: maximum + 1}),
                 model,
                 :google
               )
    end

    preview =
      reasoning_model(:google, "gemini-3-flash-preview", %{enabled: true, token_budget: 8_192})

    assert %{status: :configurable, efforts: [], tokens: %{min: 1, max: nil}} =
             TokenBudget.reasoning_controls(preview, :google)

    assert [] ==
             TokenBudget.errors(
               budget_agent(%{reasoning_budget_tokens: 8_193}),
               preview,
               :google
             )

    automatic = reasoning_model(:google, "gemini-3-flash-preview", %{enabled: true})

    assert %{status: :automatic, efforts: [], tokens: nil} =
             TokenBudget.reasoning_controls(automatic, :google)
  end

  test "an Azure Claude legacy effort cannot increase the generation reservation" do
    {:ok, model} = LLMDB.model(:azure, "claude-sonnet-4-6")
    agent = %ConfiguredAgent{reasoning_effort: "high", generation_max_tokens: 4_096}

    {translated, _warnings} =
      Azure.translate_options(:chat, model,
        max_tokens: 4_096,
        reasoning_effort: :high
      )

    assert translated[:max_tokens] > agent.generation_max_tokens

    assert [reasoning_effort: "requires at least 4097 generation tokens"] =
             TokenBudget.errors(agent, model, :azure)

    assert [] == TokenBudget.errors(%{agent | generation_max_tokens: 4_097}, model, :azure)
  end

  property "Gemini reasoning reservations require generation room" do
    for {model, minimum, maximum} <- gemini_reasoning_ranges() do
      check all(budget <- integer(minimum..maximum), max_runs: 30) do
        assert [
                 reasoning_budget_tokens: "requires at least #{budget + 1} generation tokens"
               ] ==
                 TokenBudget.errors(
                   budget_agent(%{
                     generation_max_tokens: budget,
                     reasoning_budget_tokens: budget
                   }),
                   model,
                   :google
                 )

        assert [] ==
                 TokenBudget.errors(
                   budget_agent(%{
                     generation_max_tokens: budget + 1,
                     reasoning_budget_tokens: budget
                   }),
                   model,
                   :google
                 )
      end
    end
  end

  test "partial generation input validates only the catalog output ceiling" do
    agent = %ConfiguredAgent{model_max_context_tokens: nil, generation_max_tokens: 2_001}
    model = %{limits: %{output: 2_000}}

    assert [generation_max_tokens: "must be at most 2000 tokens for this model"] =
             TokenBudget.errors(agent, model, :openai)
  end

  defp reasoning_model(provider, id, reasoning, protocol \\ nil) do
    extra =
      if protocol do
        %{wire: %{protocol: protocol}}
      else
        %{}
      end

    LLMDB.Model.new!(%{
      provider: provider,
      id: id,
      capabilities: %{reasoning: reasoning},
      extra: extra
    })
  end

  defp anthropic_reasoning_model(id, thinking_types) do
    reasoning_model(:anthropic, id, %{
      enabled: true,
      effort: %{supported: true, values: ["none", "low"]},
      thinking: %{supported: true, types: thinking_types},
      token_budget: %{min: 1_024, max: 8_192}
    })
  end

  defp gemini_reasoning_ranges do
    [
      {reasoning_model(:google, "gemini-2.5-flash-lite", %{enabled: true}), 512, 24_576},
      {reasoning_model(:google, "gemini-2.5-flash", %{enabled: true}), 1, 24_576},
      {reasoning_model(:google, "gemini-2.5-pro", %{enabled: true}), 128, 32_768},
      {reasoning_model(:google, "gemini-2.5-flash", %{
         enabled: true,
         token_budget: %{min: 256, max: 8_192}
       }), 256, 8_192},
      {reasoning_model(:google, "gemini-2.5-pro", %{
         enabled: true,
         token_budget: %{min: 1, max: 65_536}
       }), 128, 32_768}
    ]
  end

  defp budget_agent(overrides) do
    struct(
      %ConfiguredAgent{model_max_context_tokens: 100_000, generation_max_tokens: 60_000},
      overrides
    )
  end
end
