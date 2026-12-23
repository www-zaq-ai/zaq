defmodule Storybook.Patterns.AddonUpsellCard do
  use PhoenixStorybook.Story, :page

  import ZaqWeb.Components.DesignSystem.AddonUpsellCard
  import ZaqWeb.Components.ExtensionHealth

  alias Zaq.Engine.Extension.Health

  def description, do: "Dashboard Add-ons card with Gateway health and a link to Settings → Add-ons."

  def render(assigns) do
    ~H"""
    <div class="p-6">
      <.addon_upsell_card
        title="No Add-ons"
        message="Running in basic mode"
        link_href="/bo/addons"
      >
        <:icon>
          <ZaqWeb.CoreComponents.icon name="hero-exclamation-triangle" class="zaq-icon-md" />
        </:icon>
        <:status>
          <.extension_health health={%Health{status: :unconfigured}} />
        </:status>
      </.addon_upsell_card>
    </div>
    """
  end
end
