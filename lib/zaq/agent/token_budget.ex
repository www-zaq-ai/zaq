defmodule Zaq.Agent.TokenBudget do
  @moduledoc """
  Validates configured-agent token budgets and calculates the input capacity available
  for one generation. Missing catalog limits do not impose an additional bound.
  """

  alias ReqLLM.ModelHelpers
  alias ReqLLM.Providers.Anthropic
  alias ReqLLM.RequestPlan

  @default_generation_tokens 4_096
  @safety_margin 0.05
  @efforts ~w(none minimal low medium high xhigh max)

  def default_generation_tokens, do: @default_generation_tokens
  def safety_margin, do: @safety_margin

  def generation_limit_supported?(provider), do: provider != :openai_codex

  def limits(model) do
    metadata = model || %{}
    limits = Map.get(metadata, :limits) || %{}
    Map.new([:context, :input, :output], &{&1, positive_limit(Map.get(limits, &1))})
  end

  def input_capacity(context, generation, input_limit, margin \\ @safety_margin)

  def input_capacity(context, generation, input_limit, margin)
      when is_integer(context) and is_integer(generation) and generation > 0 and
             context > generation do
    capacity = max(1, floor((context - generation) * (1.0 - margin)))
    {:ok, min(capacity, input_limit || capacity)}
  end

  def input_capacity(_context, _generation, _input_limit, _margin),
    do: {:error, :no_input_budget}

  def generation_ceiling(context, %{output: output}) when is_integer(context) and context > 0,
    do: min(context - 1, output || context - 1)

  def generation_ceiling(_context, %{output: output}), do: output

  def generation_minimum(%LLMDB.Model{provider: :openai} = model, :openai) do
    case RequestPlan.openai_surface(model) do
      {:ok, :openai_responses, _, _} -> 16
      _ -> 1
    end
  end

  def generation_minimum(_model, _provider), do: 1

  def reasoning_controls(model, provider) do
    reasoning = get_in(Map.get(model || %{}, :capabilities) || %{}, [:reasoning]) || %{}

    case {Map.get(reasoning, :enabled), provider} do
      {false, _} -> %{status: :unsupported, efforts: [], tokens: nil}
      {enabled, provider} -> supported_controls(model, provider, reasoning, enabled)
    end
  end

  defp supported_controls(model, provider, reasoning, enabled) do
    efforts = effort_values(provider, Map.get(reasoning, :effort))
    tokens = reasoning_token_limits(model, provider, reasoning)

    status =
      cond do
        efforts != [] or tokens -> :configurable
        enabled == true -> :automatic
        true -> :unknown
      end

    %{status: status, efforts: efforts, tokens: tokens}
  end

  defp effort_values(provider, %{supported: true, values: values})
       when provider in [:openai, :anthropic, :google] and is_list(values) do
    Enum.filter(values, &(&1 in @efforts))
  end

  defp effort_values(_provider, _effort), do: []

  defp reasoning_token_limits(model, :anthropic, reasoning) do
    if not ModelHelpers.adaptive_thinking_required?(model),
      do: numeric_limits(Map.get(reasoning, :token_budget), 1_024)
  end

  defp reasoning_token_limits(%LLMDB.Model{id: "gemini-2.5-flash-lite" <> _}, :google, reasoning),
    do: numeric_limits(Map.get(reasoning, :token_budget), 512, 24_576)

  defp reasoning_token_limits(%LLMDB.Model{id: "gemini-2.5-flash" <> _}, :google, reasoning),
    do: numeric_limits(Map.get(reasoning, :token_budget), 1, 24_576)

  defp reasoning_token_limits(%LLMDB.Model{id: "gemini-2.5-pro" <> _}, :google, reasoning),
    do: numeric_limits(Map.get(reasoning, :token_budget), 128, 32_768)

  defp reasoning_token_limits(_model, :google, reasoning),
    do: numeric_limits(Map.get(reasoning, :token_budget), 1)

  defp reasoning_token_limits(_model, _provider, _reasoning), do: nil

  defp numeric_limits(%{} = budget, minimum),
    do: %{
      min: max(positive_limit(Map.get(budget, :min)) || minimum, minimum),
      max: positive_limit(Map.get(budget, :max))
    }

  defp numeric_limits(budget, minimum) when is_integer(budget) and budget > 0,
    do: %{min: minimum, max: nil}

  defp numeric_limits(_budget, _minimum), do: nil

  defp numeric_limits(budget, provider_min, provider_max) do
    bounds = numeric_limits(budget, provider_min) || %{min: provider_min, max: nil}
    %{bounds | max: min(bounds.max || provider_max, provider_max)}
  end

  def errors(agent, model, provider) do
    limits = limits(model)
    generation = agent.generation_max_tokens
    context = agent.model_max_context_tokens
    controls = reasoning_controls(model, provider)

    []
    |> check_max(:model_max_context_tokens, context, limits.context)
    |> check_max(:generation_max_tokens, generation, limits.output)
    |> check_min_generation(
      :generation_max_tokens,
      generation,
      generation_minimum(model, provider)
    )
    |> check_generation_support(generation, provider)
    |> check_input_capacity(context, generation, limits.input)
    |> check_effort(agent, model, provider, controls.efforts)
    |> check_reasoning_tokens(agent, controls.tokens)
  end

  defp check_max(errors, field, value, maximum)
       when is_integer(value) and is_integer(maximum) and value > maximum,
       do: [{field, "must be at most #{maximum} tokens for this model"} | errors]

  defp check_max(errors, _field, _value, _maximum), do: errors

  defp check_generation_support(errors, generation, provider) do
    if generation_limit_supported?(provider) or generation == @default_generation_tokens,
      do: errors,
      else: [{:generation_max_tokens, "cannot be configured for this provider"} | errors]
  end

  defp check_input_capacity(errors, context, generation, input_limit)
       when is_integer(context) and is_integer(generation) and context > 0 and generation > 0 do
    case input_capacity(context, generation, input_limit) do
      {:ok, _} -> errors
      {:error, _} -> [{:generation_max_tokens, "must leave room for model input"} | errors]
    end
  end

  defp check_input_capacity(errors, _context, _generation, _input_limit), do: errors

  defp check_effort(errors, %{reasoning_effort: nil}, _model, _provider, _efforts), do: errors

  defp check_effort(errors, agent, model, provider, efforts) do
    effort = agent.reasoning_effort

    cond do
      effort not in efforts ->
        [{:reasoning_effort, "is not supported for this model and provider"} | errors]

      provider == :anthropic and effort != "none" and
          not ModelHelpers.adaptive_thinking_required?(model) ->
        minimum = Anthropic.map_reasoning_effort_to_budget(effort) + 1
        check_min_generation(errors, :reasoning_effort, agent.generation_max_tokens, minimum)

      true ->
        errors
    end
  end

  defp check_reasoning_tokens(errors, %{reasoning_budget_tokens: nil}, _range), do: errors

  defp check_reasoning_tokens(errors, _agent, nil),
    do: [{:reasoning_budget_tokens, "is not supported for this model and provider"} | errors]

  defp check_reasoning_tokens(errors, agent, range) do
    budget = agent.reasoning_budget_tokens

    cond do
      agent.reasoning_effort ->
        [{:reasoning_budget_tokens, "cannot be combined with reasoning effort"} | errors]

      budget < range.min ->
        [{:reasoning_budget_tokens, "must be at least #{range.min} tokens"} | errors]

      true ->
        errors
        |> check_max(:reasoning_budget_tokens, budget, range.max)
        |> check_min_generation(:reasoning_budget_tokens, agent.generation_max_tokens, budget + 1)
    end
  end

  defp check_min_generation(errors, field, generation, minimum)
       when is_integer(generation) and generation < minimum,
       do: [{field, "requires at least #{minimum} generation tokens"} | errors]

  defp check_min_generation(errors, _field, _generation, _minimum), do: errors

  defp positive_limit(value) when is_integer(value) and value > 0, do: value
  defp positive_limit(_value), do: nil
end
