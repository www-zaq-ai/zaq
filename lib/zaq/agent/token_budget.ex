defmodule Zaq.Agent.TokenBudget do
  @moduledoc """
  Validates configured-agent token budgets against model metadata and calculates
  input capacity. Missing catalog information does not impose a restriction.
  """

  @default_generation_tokens 4_096
  @safety_margin 0.05

  def default_generation_tokens, do: @default_generation_tokens
  def safety_margin, do: @safety_margin

  def limits(model) do
    limits = Map.get(model || %{}, :limits) || %{}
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

  def reasoning_controls(model) do
    reasoning = get_in(Map.get(model || %{}, :capabilities) || %{}, [:reasoning]) || %{}

    case reasoning do
      %{enabled: false} ->
        %{effort: %{status: :unsupported, values: []}, tokens: %{status: :unsupported}}

      _ ->
        %{
          effort: effort_control(Map.get(reasoning, :effort)),
          tokens: token_control(Map.get(reasoning, :token_budget))
        }
    end
  end

  defp effort_control(%{supported: false}), do: %{status: :unsupported, values: []}

  defp effort_control(%{supported: true, values: values}) when is_list(values) do
    values = Enum.filter(values, &(is_binary(&1) and String.trim(&1) != ""))
    %{status: if(values == [], do: :unknown, else: :supported), values: values}
  end

  defp effort_control(_), do: %{status: :unknown, values: []}

  defp token_control(%{} = budget) do
    minimum = token_bound(Map.get(budget, :min))
    maximum = token_bound(Map.get(budget, :max))

    if minimum || maximum || token_bound(Map.get(budget, :default)),
      do: %{status: :supported, min: minimum, max: maximum},
      else: %{status: :unknown}
  end

  defp token_control(_), do: %{status: :unknown}

  def errors(agent, model) do
    limits = limits(model)
    controls = reasoning_controls(model)

    []
    |> check_max(:model_max_context_tokens, agent.model_max_context_tokens, limits.context)
    |> check_max(:generation_max_tokens, agent.generation_max_tokens, limits.output)
    |> check_input_capacity(agent.model_max_context_tokens, agent.generation_max_tokens)
    |> check_effort(agent.reasoning_effort, controls.effort)
    |> check_reasoning_tokens(agent, controls.tokens)
  end

  defp check_max(errors, field, value, maximum)
       when is_integer(value) and is_integer(maximum) and value > maximum,
       do: [{field, "must be at most #{maximum} tokens for this model"} | errors]

  defp check_max(errors, _field, _value, _maximum), do: errors

  defp check_input_capacity(errors, context, generation)
       when is_integer(context) and is_integer(generation) and context > 0 and generation > 0 do
    case input_capacity(context, generation, nil) do
      {:ok, _} -> errors
      {:error, _} -> [{:generation_max_tokens, "must leave room for model input"} | errors]
    end
  end

  defp check_input_capacity(errors, _context, _generation), do: errors

  defp check_effort(errors, nil, _control), do: errors

  defp check_effort(errors, effort, %{status: :supported, values: values}) do
    if effort in values, do: errors, else: unsupported(errors, :reasoning_effort)
  end

  defp check_effort(errors, _effort, %{status: :unsupported}),
    do: unsupported(errors, :reasoning_effort)

  defp check_effort(errors, _effort, _control), do: errors

  defp check_reasoning_tokens(errors, %{reasoning_budget_tokens: nil}, _control), do: errors

  defp check_reasoning_tokens(errors, %{reasoning_effort: effort}, _control)
       when is_binary(effort),
       do: [{:reasoning_budget_tokens, "cannot be combined with reasoning effort"} | errors]

  defp check_reasoning_tokens(errors, _agent, %{status: :unsupported}),
    do: unsupported(errors, :reasoning_budget_tokens)

  defp check_reasoning_tokens(errors, %{reasoning_budget_tokens: budget}, %{min: min, max: max}) do
    if is_integer(min) and budget < min,
      do: [{:reasoning_budget_tokens, "must be at least #{min} tokens"} | errors],
      else: check_max(errors, :reasoning_budget_tokens, budget, max)
  end

  defp check_reasoning_tokens(errors, _agent, _control), do: errors

  defp unsupported(errors, field),
    do: [{field, "is not supported for this model and provider"} | errors]

  defp positive_limit(value) when is_integer(value) and value > 0, do: value
  defp positive_limit(_value), do: nil

  defp token_bound(value) when is_integer(value) and value >= 0, do: value
  defp token_bound(_value), do: nil
end
