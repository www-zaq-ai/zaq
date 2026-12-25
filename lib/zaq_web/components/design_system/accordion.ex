defmodule ZaqWeb.Components.DesignSystem.Accordion do
  @moduledoc "Native disclosure whose open state and keyboard interaction belong to the browser."

  use Phoenix.Component

  attr :id, :string, required: true
  attr :summary_id, :string, default: nil
  attr :label, :string, required: true
  attr :open, :boolean, default: false
  slot :inner_block, required: true

  def accordion(assigns) do
    ~H"""
    <details id={@id} open={@open}>
      <summary id={@summary_id} class="zaq-text-h3">{@label}</summary>
      <div class="zaq-layout-stack-tight">{render_slot(@inner_block)}</div>
    </details>
    """
  end
end
