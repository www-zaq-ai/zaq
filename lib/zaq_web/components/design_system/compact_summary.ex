defmodule ZaqWeb.Components.DesignSystem.CompactSummary do
  @moduledoc """
  A compact card body with an identifier and labelled metrics.
  The caller owns the card shell, metric formatting, and status or action content.
  """

  use Phoenix.Component

  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :identifier, :string, default: nil
  slot :icon
  slot :status
  slot :action

  slot :metric, required: true do
    attr :label, :string, required: true
    attr :tone, :atom, values: [:accent, :success, :warning, :danger]
    attr :id, :string
  end

  def compact_summary(assigns) do
    ~H"""
    <div id={@id} class="space-y-4">
      <div class="flex items-center gap-3">
        <span
          :if={@icon != []}
          aria-hidden="true"
          class="grid size-9 shrink-0 place-items-center rounded-lg"
          style="background: var(--zaq-surface-color-success); color: var(--zaq-text-color-body-success);"
        >
          {render_slot(@icon)}
        </span>
        <div class="min-w-0">
          <p class="zaq-text-body-sm font-mono font-bold">{@title}</p>
          <p :if={@identifier} class="zaq-text-caption break-all font-mono">{@identifier}</p>
        </div>
      </div>
      <dl
        class="space-y-2 border-t pt-3 font-mono zaq-text-caption"
        style="border-color: var(--zaq-border-color-default);"
      >
        <div :for={metric <- @metric} id={metric[:id]} class="flex justify-between gap-2">
          <dt>{metric.label}</dt>
          <dd class={metric[:tone] && "font-bold"} style={metric_style(metric[:tone])}>
            {render_slot(metric)}
          </dd>
        </div>
      </dl>
      {render_slot(@status)}
      {render_slot(@action)}
    </div>
    """
  end

  defp metric_style(nil), do: nil
  defp metric_style(:accent), do: "color: var(--zaq-text-color-body-accent);"
  defp metric_style(:success), do: "color: var(--zaq-text-color-body-success);"
  defp metric_style(:warning), do: "color: var(--zaq-text-color-body-warning);"
  defp metric_style(:danger), do: "color: var(--zaq-text-color-body-danger);"
end
