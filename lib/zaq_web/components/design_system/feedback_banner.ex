defmodule ZaqWeb.Components.DesignSystem.FeedbackBanner do
  @moduledoc """
  Inline information and action feedback, with optional titles and links.

  The banner supports LiveView flash dismissal and optional automatic dismissal.
  """

  use Phoenix.Component

  attr :kind, :atom, required: true, values: [:neutral, :notice, :info, :warning, :error]
  attr :message, :string, default: nil
  attr :title, :string, default: nil
  attr :id, :string, default: nil
  attr :auto_dismiss, :boolean, default: true
  attr :dismissible, :boolean, default: true
  attr :auto_dismiss_duration, :integer, default: 5000
  slot :inner_block
  slot :actions

  def feedback_banner(assigns) do
    assigns = assign(assigns, :id, assigns.id || "flash-#{assigns.kind}")

    ~H"""
    <div
      id={@id}
      role={if @kind == :error, do: "alert", else: "status"}
      class={[
        "zaq-feedback-banner zaq-text-body",
        @kind == :error && "zaq-danger",
        @kind == :warning && "zaq-warning",
        @kind == :info && "zaq-success",
        @kind in [:neutral, :notice] && "zaq-feedback-context",
        @kind == :notice && "zaq-feedback-context--info"
      ]}
      phx-hook="FlashAutoDismiss"
      data-auto-dismiss-duration={if @auto_dismiss, do: @auto_dismiss_duration, else: 0}
    >
      <span class="zaq-feedback-icon" aria-hidden="true">
        <svg
          :if={@kind in [:neutral, :notice]}
          fill="none"
          stroke="currentColor"
          stroke-width="2"
          viewBox="0 0 24 24"
        >
          <circle cx="12" cy="12" r="10" /><path d="M12 11v6m0-10h.01" />
        </svg>
        <svg
          :if={@kind == :info}
          fill="none"
          stroke="currentColor"
          stroke-width="2"
          viewBox="0 0 24 24"
        >
          <path d="M5 13l4 4L19 7" />
        </svg>
        <svg
          :if={@kind == :warning}
          fill="none"
          stroke="currentColor"
          stroke-width="2"
          viewBox="0 0 24 24"
        >
          <path d="M12 9v2m0 4h.01M10.29 3.86L1.82 18a2 2 0 001.71 3h16.94a2 2 0 001.71-3L13.71 3.86a2 2 0 00-3.42 0z" />
        </svg>
        <svg
          :if={@kind == :error}
          fill="none"
          stroke="currentColor"
          stroke-width="2"
          viewBox="0 0 24 24"
        >
          <circle cx="12" cy="12" r="10" /><path d="M12 8v4m0 4h.01" />
        </svg>
      </span>
      <div class="zaq-feedback-body">
        <strong :if={@title} class="zaq-feedback-title">{@title}</strong>
        <div :if={@inner_block != []}>{render_slot(@inner_block)}</div>
        <span :if={@inner_block == [] && @message}>{flash_body(@message)}</span>
        <div :if={@actions != []} class="zaq-feedback-actions">{render_slot(@actions)}</div>
      </div>
      <button
        :if={@dismissible}
        type="button"
        phx-click="lv:clear-flash"
        phx-value-key={@kind}
        data-flash-dismiss
        class="zaq-feedback-dismiss"
        aria-label="Dismiss"
      >
        <svg aria-hidden="true" fill="none" stroke="currentColor" stroke-width="2" viewBox="0 0 24 24">
          <path d="M6 18L18 6M6 6l12 12" />
        </svg>
      </button>
    </div>
    """
  end

  # `Zaq.UserPortal.provision_error/1` deliberately includes this phrase. Escape the
  # complete message before adding the one trusted link so interpolated values remain safe.
  defp flash_body(message) do
    escaped = message |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()

    case String.split(escaped, "user portal", parts: 2) do
      [before, rest] ->
        href =
          Zaq.UserPortal.base_url() |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()

        Phoenix.HTML.raw(
          before <>
            ~s(<a href="#{href}" target="_blank" rel="noopener noreferrer" class="underline">user portal</a>) <>
            rest
        )

      _ ->
        Phoenix.HTML.raw(escaped)
    end
  end
end
