defmodule ZaqWeb.Live.BO.Communication.WhatsAppSettings do
  @moduledoc "WhatsApp session storage fields for channel configuration."
  use Phoenix.Component

  alias ZaqWeb.Components.DesignSystem.FeedbackBanner

  attr :id, :string, required: true

  def session_storage(assigns) do
    ~H"""
    <div class="zaq-layout-stack">
      <ZaqWeb.Select.select
        id={@id <> "-storage"}
        name="form[settings][storage_mode]"
        label="Session storage"
        value="ram"
        options={[{"RAM", "ram"}, {"Database", "db", "Coming soon", true}]}
      />
      <FeedbackBanner.feedback_banner
        id={@id <> "-warning"}
        kind={:warning}
        auto_dismiss={false}
        dismissible={false}
        message="Restarting ZAQ clears session data in RAM. Message delivery and decryption may be interrupted while WhatsApp rebuilds it. Your account credentials stay encrypted in the database."
      />
    </div>
    """
  end
end
