defmodule ZaqWeb.Components.DesignSystem.AddonUpsellCard do
  @moduledoc "Dashboard Add-ons card for installations without a visible active Gateway license."

  use Phoenix.Component

  attr :id, :string, default: nil
  attr :title, :string, required: true
  attr :message, :string, required: true
  attr :link_href, :string, default: nil
  attr :link_label, :string, default: "View Add-ons"
  attr :link_testid, :string, default: "addon-upsell-cta"

  slot :icon, required: true
  slot :status

  def addon_upsell_card(assigns) do
    ~H"""
    <div
      id={@id}
      class="zaq-card-default zaq-border-default flex flex-col items-center text-center max-w-md w-full gap-4"
      style="background: var(--zaq-surface-color-raised);"
    >
      <div
        class="w-10 h-10 rounded-lg grid place-items-center mx-auto"
        style="background: var(--zaq-surface-color-elevated);"
        aria-hidden="true"
      >
        {render_slot(@icon)}
      </div>
      <p class="zaq-text-h4">{@title}</p>
      <p class="zaq-text-body-sm" style="color: var(--zaq-text-color-body-secondary);">
        {@message}
      </p>
      {render_slot(@status)}
      <.link
        :if={@link_href}
        navigate={@link_href}
        class="zaq-btn zaq-btn-primary zaq-btn-text_label-default"
        data-testid={@link_testid}
      >
        {@link_label}
      </.link>
    </div>
    """
  end
end
