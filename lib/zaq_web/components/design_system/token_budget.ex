defmodule ZaqWeb.Components.DesignSystem.TokenBudget do
  @moduledoc """
  Presents a configured agent's per-call token capacity and model-specific generation controls.
  """

  use Phoenix.Component

  alias Zaq.Agent.TokenBudget
  alias ZaqWeb.Components.DesignSystem.{FieldHint, Input}

  attr :id, :string, required: true
  attr :form, Phoenix.HTML.Form, required: true
  attr :model, :map, default: nil
  attr :errors, :map, default: %{}
  slot :context_action

  def token_budget(assigns) do
    limits = TokenBudget.limits(assigns.model)
    context = tokens(assigns.form[:model_max_context_tokens].value)
    generation = tokens(assigns.form[:generation_max_tokens].value)
    reasoning = TokenBudget.reasoning_controls(assigns.model)

    assigns =
      assign(assigns,
        limits: limits,
        generation_ceiling: TokenBudget.generation_ceiling(context, limits),
        segments: capacity_segments(context, generation, limits.input),
        reasoning: reasoning,
        effort_options:
          effort_options(reasoning.effort.values, assigns.form[:reasoning_effort].value)
      )

    ~H"""
    <fieldset id={@id} class="min-w-0 space-y-3">
      <legend class="zaq-text-h5 mb-2">Token budget</legend>
      <div class="grid grid-cols-1 gap-3 md:grid-cols-2">
        <div class="min-w-0">
          <Input.input
            id={@form[:model_max_context_tokens].id}
            name={@form[:model_max_context_tokens].name}
            value={@form[:model_max_context_tokens].value || ""}
            label="Model context window (tokens)"
            type="number"
            min="1"
            max={@limits.context}
            errors={Map.get(@errors, :model_max_context_tokens, [])}
            placeholder="Populated from selected model"
          />
          {render_slot(@context_action)}
          <.note :if={!@limits.context}>
            The model catalog does not specify a context limit. Enter the limit for your endpoint.
          </.note>
        </div>
        <div class="min-w-0">
          <.token_control
            field={@form[:generation_max_tokens]}
            label="Generation reservation (tokens)"
            minimum={1}
            maximum={@generation_ceiling}
            errors={Map.get(@errors, :generation_max_tokens, [])}
          />
          <.note :if={!@limits.output}>
            The model catalog does not specify an output limit.
          </.note>
        </div>
      </div>

      <div :if={@segments != []} id={"#{@id}-capacity"} aria-live="polite">
        <div aria-hidden="true" class="mb-1 flex h-2 overflow-hidden rounded-full">
          <div
            :for={{_label, count, color} <- @segments}
            style={"flex: #{count} 0 0; background-color: var(#{color})"}
          >
          </div>
        </div>
        <p class="zaq-text-caption flex flex-wrap gap-x-3 gap-y-1">
          <span :for={{label, count, _color} <- @segments}>{format_tokens(count)} {label}</span>
        </p>
      </div>
      <.note>
        Estimated capacity per model call. Generation limit enforcement depends on the provider.
      </.note>

      <div :if={@reasoning.effort.status == :unknown}>
        <Input.input
          id={@form[:reasoning_effort].id}
          name={@form[:reasoning_effort].name}
          value={@form[:reasoning_effort].value || ""}
          label="Reasoning effort"
          placeholder="Provider default"
          errors={Map.get(@errors, :reasoning_effort, [])}
        />
        <.note>Not verified by model metadata. The provider may reject this setting.</.note>
      </div>
      <div
        :if={@effort_options != [] and @reasoning.effort.status != :unknown}
        class="zaq-field-row-block"
      >
        <label for={@form[:reasoning_effort].id} class="zaq-field-label-uppercase zaq-text-caption">
          Reasoning effort
        </label>
        <select
          id={@form[:reasoning_effort].id}
          name={@form[:reasoning_effort].name}
          class="w-full zaq-control-select"
        >
          <option value="">Provider default</option>
          <option
            :for={{label, value} <- @effort_options}
            value={value}
            selected={@form[:reasoning_effort].value == value}
          >
            {label}
          </option>
        </select>
        <FieldHint.field_messages errors={Map.get(@errors, :reasoning_effort, [])} />
      </div>
      <div :if={
        @reasoning.tokens.status != :unsupported || present?(@form[:reasoning_budget_tokens].value)
      }>
        <.token_control
          field={@form[:reasoning_budget_tokens]}
          label="Reasoning budget (tokens)"
          minimum={max(Map.get(@reasoning.tokens, :min) || 1, 1)}
          maximum={Map.get(@reasoning.tokens, :max)}
          placeholder="Provider default"
          errors={Map.get(@errors, :reasoning_budget_tokens, [])}
        />
        <.note>
          Leave blank to use the provider default. A reasoning budget does not guarantee room for a final answer.
        </.note>
        <.note :if={@reasoning.tokens.status == :unknown}>
          Not verified by model metadata. The provider may reject this setting.
        </.note>
      </div>
      <.note :if={
        @reasoning.tokens.status != :unsupported && @reasoning.effort.status != :unsupported
      }>
        Set either a reasoning budget or an effort level.
      </.note>
      <.note :if={
        @reasoning.tokens.status == :unsupported && @reasoning.effort.status == :unsupported
      }>
        The model catalog reports no reasoning support.
      </.note>
    </fieldset>
    """
  end

  attr :field, Phoenix.HTML.FormField, required: true
  attr :label, :string, required: true
  attr :minimum, :integer, required: true
  attr :maximum, :integer, default: nil
  attr :readonly, :boolean, default: false
  attr :placeholder, :string, default: nil
  attr :errors, :list, default: []

  defp token_control(assigns) do
    ~H"""
    <div id={"#{@field.id}-control"} phx-hook=".PairedRange">
      <Input.input
        id={@field.id}
        name={@field.name}
        value={@field.value || ""}
        label={@label}
        type="number"
        min={@minimum}
        max={@maximum}
        readonly={@readonly}
        placeholder={@placeholder}
        errors={@errors}
      />
      <input
        :if={!@readonly && is_integer(@maximum) && @maximum > @minimum}
        id={"#{@field.id}-slider"}
        type="range"
        aria-label={"#{@label} slider"}
        min={@minimum}
        max={@maximum}
        value={@field.value || @minimum}
        class="mt-1 w-full"
        style="accent-color: var(--zaq-text-color-body-accent)"
      />
      <script :type={Phoenix.LiveView.ColocatedHook} name=".PairedRange">
        export default {
          mounted() {
            this.onInput = (event) => {
              const { target } = event
              const number = this.el.querySelector('input[type="number"]')
              const slider = this.el.querySelector('input[type="range"]')
              if (!number || !slider) return
              if (target === slider) {
                event.stopPropagation()
                number.value = slider.value
              } else if (target === number) {
                slider.value = number.value
              }
            }
            this.onChange = (event) => {
              if (event.target.type !== "range") return
              event.stopPropagation()
              const number = this.el.querySelector('input[type="number"]')
              number.value = event.target.value
              number.dispatchEvent(new Event("input", { bubbles: true }))
            }
            this.el.addEventListener("input", this.onInput)
            this.el.addEventListener("change", this.onChange)
          },
          destroyed() {
            this.el.removeEventListener("input", this.onInput)
            this.el.removeEventListener("change", this.onChange)
          }
        }
      </script>
    </div>
    """
  end

  slot :inner_block, required: true

  defp note(assigns) do
    ~H"""
    <p class="zaq-text-caption" style="color: var(--zaq-text-color-body-tertiary)">
      {render_slot(@inner_block)}
    </p>
    """
  end

  defp effort_options(efforts, selected) do
    options = Enum.map(efforts, &{String.capitalize(&1), &1})

    if present?(selected) && selected not in efforts,
      do: [{selected <> " (unavailable)", selected} | options],
      else: options
  end

  defp capacity_segments(context, generation, input_limit) do
    with {:ok, available} <- TokenBudget.input_capacity(context, generation, input_limit),
         {:ok, without_model_cap} <- TokenBudget.input_capacity(context, generation, nil) do
      [
        {"input capacity", available, "--zaq-text-color-body-accent"},
        {"generation", generation, "--zaq-text-color-body-warning"},
        {"safety margin", context - generation - without_model_cap, "--zaq-border-color-default"},
        {"outside the model input limit", without_model_cap - available,
         "--zaq-surface-color-elevated"}
      ]
      |> Enum.reject(fn {_label, count, _color} -> count == 0 end)
    else
      _ -> []
    end
  end

  defp tokens(value) when is_integer(value), do: value

  defp tokens(value) when is_binary(value) do
    case Integer.parse(value) do
      {tokens, ""} -> tokens
      _ -> nil
    end
  end

  defp tokens(_value), do: nil
  defp present?(value), do: value not in [nil, ""]

  defp format_tokens(count) do
    count
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end
end
