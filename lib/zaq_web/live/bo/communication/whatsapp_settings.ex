defmodule ZaqWeb.Live.BO.Communication.WhatsAppSettings do
  @moduledoc "WhatsApp session storage fields for channel configuration."
  use Phoenix.Component

  attr :id, :string, required: true

  def session_storage(assigns) do
    ~H"""
    <fieldset id={@id <> "-storage"} class="zaq-layout-stack">
      <legend class="zaq-field-label-uppercase zaq-text-caption">Session storage</legend>
      <p class="zaq-text-body-sm">
        ZAQ encrypts the linked device credentials in the database.
        Other session data stays in local files. Keep those files on persistent storage
        to retain them when replacing a container.
      </p>
    </fieldset>
    """
  end
end
