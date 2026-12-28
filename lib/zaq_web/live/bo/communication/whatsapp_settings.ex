defmodule ZaqWeb.Live.BO.Communication.WhatsAppSettings do
  @moduledoc "WhatsApp session storage fields for channel configuration."
  use Phoenix.Component

  alias ZaqWeb.Components.DesignSystem.{FeedbackBanner, Switch}

  attr :id, :string, required: true

  def session_storage(assigns) do
    ~H"""
    <fieldset id={@id <> "-storage"} class="zaq-layout-stack">
      <legend class="zaq-field-label-uppercase zaq-text-caption">Session storage</legend>
      <input type="hidden" name="form[settings][storage_mode]" value="ram" />
      <div class="zaq-layout-inline">
        <strong class="zaq-text-body">RAM</strong>
        <Switch.switch
          id={@id <> "-storage-switch"}
          mode={:enum}
          value="ram"
          off_value="ram"
          on_value="db"
          off_label="Database storage"
          form_hidden={false}
          disabled
        />
        <span class="zaq-text-body" style="color: var(--zaq-text-color-body-tertiary)">
          DB <span class="zaq-text-body-sm">(Coming soon)</span>
        </span>
      </div>
      <FeedbackBanner.feedback_banner
        id={@id <> "-warning"}
        kind={:warning}
        auto_dismiss={false}
        dismissible={false}
        message="Restarting ZAQ clears session data in RAM. You’ll need to scan a new QR code to link your account again."
      />
    </fieldset>
    """
  end
end
