defmodule Storybook.Components.WhatsAppSetup do
  use PhoenixStorybook.Story, :page
  use Phoenix.Component

  alias Jido.Chat.WhatsApp.Pairing
  alias Phoenix.LiveView.JS
  alias ZaqWeb.Components.DesignSystem.{Button, DeviceSignIn}
  alias ZaqWeb.Live.BO.Communication.WhatsAppSettings

  def description, do: "WhatsApp channel setup with a sample QR code. No account is linked."

  def render(assigns) do
    challenge =
      Pairing.authentication_presentation(
        %{phase: :pairing, qr: "ZAQ preview only", summary: "Scan the QR code to connect"},
        nil
      )

    expired =
      Pairing.authentication_presentation(
        %{phase: :expired, summary: "Pairing code expired. Request a new code."},
        nil
      )

    authenticated =
      Pairing.authentication_presentation(
        %{phase: :confirm, identity: %{display_name: "Support", phone_number: "+15550100123"}},
        nil
      )

    steps = [
      {%{phase: :ready}, :challenge},
      {challenge, nil},
      {expired, :challenge},
      {authenticated, :connected},
      {%{phase: :connected, summary: "Linked device connected"}, :disconnected},
      {%{phase: :disconnected, summary: "Linked device disconnected"}, :connected}
    ]

    assigns = assign(assigns, :steps, steps)

    ~H"""
    <div class="zaq-layout-stack mx-auto max-w-lg">
      <p class="zaq-text-caption">Preview only. This QR code cannot link a phone.</p>
      <WhatsAppSettings.session_storage id="whatsapp-preview" />
      <div
        :for={{view, next} <- @steps}
        id={"preview-#{view.phase}"}
        class={view.phase != :ready && "hidden"}
        data-whatsapp-preview
      >
        <%= if view.phase in [:connected, :disconnected] do %>
          <div class="zaq-layout-stack zaq-text-body" aria-live="polite">
            <p>{view.summary}</p>
            <div class="flex flex-wrap justify-end gap-2">
              <Button.button variant={:secondary} phx-click={show_step(:ready)}>Close</Button.button>
              <Button.button phx-click={show_step(next)} danger={view.phase == :connected}>
                {if view.phase == :connected, do: "Disconnect", else: "Reconnect"}
              </Button.button>
            </div>
          </div>
        <% else %>
          <DeviceSignIn.device_sign_in
            id={"setup-#{view.phase}"}
            attempt={view}
            on_action={next && show_step(next)}
            on_cancel={show_step(:ready)}
          >
            <:instructions :if={view.phase == :ready}>
              <p>
                Open WhatsApp on your phone. Under <strong>Linked devices</strong>, choose
                <strong>Link a device</strong> and scan the QR code.
              </p>
            </:instructions>
          </DeviceSignIn.device_sign_in>
        <% end %>
        <div :if={view.phase == :challenge} class="mt-4 flex flex-wrap gap-2">
          <Button.button variant={:secondary} phx-click={show_step(:authenticated)}>
            Simulate scan
          </Button.button>
          <Button.button variant={:secondary} phx-click={show_step(:failed)}>
            Simulate expiry
          </Button.button>
        </div>
      </div>
    </div>
    """
  end

  defp show_step(phase) do
    JS.hide(to: "[data-whatsapp-preview]:not(#preview-#{phase})")
    |> JS.show(to: "#preview-#{phase}")
  end
end
