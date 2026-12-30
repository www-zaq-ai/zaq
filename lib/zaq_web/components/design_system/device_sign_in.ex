defmodule ZaqWeb.Components.DesignSystem.DeviceSignIn do
  @moduledoc "Shared device sign-in for OAuth codes and adapter authentication presentations."
  use Phoenix.Component
  alias ZaqWeb.Components.DesignSystem.Button

  @doc "Whether sign-in is starting or awaiting approval, so modal actions must not start it again."
  def in_progress?(%{status: status}), do: status in ["initializing", "pending"]
  def in_progress?(_), do: false

  attr :id, :string, required: true

  attr :attempt, :map,
    required: true,
    doc: "An OAuth attempt with a status or an adapter authentication presentation with a phase"

  attr :provider_name, :string, default: "the linked device"
  attr :on_action, :any, default: nil
  attr :on_cancel, :any, default: nil
  attr :unavailable_message, :string, default: "Account linking is unavailable in this preview."

  slot :instructions

  def device_sign_in(assigns) do
    ~H"""
    <section id={@id} class="zaq-layout-stack" aria-live="polite">
      <%= cond do %>
        <% Map.has_key?(@attempt, :phase) -> %>
          <.authentication
            id={@id}
            presentation={@attempt}
            provider_name={@provider_name}
            on_action={@on_action}
            on_cancel={@on_cancel}
            unavailable_message={@unavailable_message}
          >
            {render_slot(@instructions)}
          </.authentication>
        <% @attempt.status == "pending" -> %>
          <p class="zaq-text-body-sm" style="color: var(--zaq-text-color-body-secondary)">
            Open the provider's sign-in page and enter this code. Only continue if you started this sign-in in ZAQ.
          </p>
          <div class="flex items-center gap-3">
            <span
              class="zaq-text-body-sm min-w-0 flex-1 break-all"
              style="color: var(--zaq-text-color-body-secondary)"
            >
              {@attempt.verification_uri}
            </span>
            <Button.button
              id={@id <> "-open"}
              href={@attempt.verification_uri}
              target="_blank"
              rel="noopener noreferrer"
              variant={:secondary}
              class="shrink-0"
              icon="hero-arrow-top-right-on-square"
            >Open in new tab</Button.button>
          </div>
          <div>
            <p class="zaq-text-caption" style="color: var(--zaq-text-color-body-tertiary)">
              Sign-in code
            </p>
            <strong
              id={@id <> "-code"}
              class="zaq-text-body-lg"
              style="color: var(--zaq-text-color-body-default)"
            >
              {@attempt.user_code}
            </strong>
          </div>
          <p class="zaq-text-caption" style="color: var(--zaq-text-color-body-tertiary)">
            Waiting for approval. Expires at {Calendar.strftime(@attempt.expires_at, "%H:%M UTC")}.
            You can leave this page while sign-in continues.
          </p>
        <% true -> %>
          <p class="zaq-text-body-sm" style="color: var(--zaq-text-color-body-secondary)">
            {status_message(@attempt.status)}
          </p>
      <% end %>
    </section>
    """
  end

  defp authentication(assigns) do
    action =
      case assigns.presentation do
        %{phase: :saved, runtime_pending: true} -> "Try again"
        %{phase: phase} -> authentication_action(phase)
      end

    assigns = assign(assigns, :action, action)

    ~H"""
    <div class="zaq-layout-stack zaq-text-body">
      {render_slot(@inner_block)}
      <p :if={@presentation[:summary]}>{@presentation.summary}</p>
      <p :if={@presentation.phase == :pending && !@presentation[:summary]}>
        Waiting for approval.
      </p>
      <.qr_challenge
        :if={@presentation.phase == :challenge}
        challenge={@presentation[:challenge]}
      />
      <p :if={@presentation.phase == :authenticated}>
        Link
        <strong>{@presentation.account[:display_name]}</strong> {@presentation.account.external_id} to ZAQ?
      </p>
      <p :if={@presentation.phase == :saved}>
        Account saved.
        <span :if={@presentation[:runtime_pending]}>Waiting for {@provider_name} to connect.</span>
      </p>
      <p :if={@action && is_nil(@on_action)} class="zaq-text-body-sm">
        {@unavailable_message}
      </p>
    </div>
    <div :if={@on_cancel || @action} class="flex flex-wrap justify-end gap-2">
      <Button.button
        :if={@on_cancel}
        id={@id <> "-cancel"}
        variant={:secondary}
        phx-click={@on_cancel}
      >
        {if @presentation.phase == :saved, do: "Close", else: "Cancel"}
      </Button.button>
      <Button.button
        :if={@action}
        id={@id <> "-action"}
        phx-click={@on_action}
        disabled={is_nil(@on_action)}
      >
        {@action}
      </Button.button>
    </div>
    """
  end

  defp authentication_action(:ready), do: "Generate QR code"
  defp authentication_action(:authenticated), do: "Confirm account"
  defp authentication_action(:failed), do: "Try again"
  defp authentication_action(:cancel_failed), do: "Retry cancellation"
  defp authentication_action(_), do: nil

  defp qr_challenge(assigns) do
    assigns = assign(assigns, :image, qr_image(assigns.challenge))

    ~H"""
    <img
      :if={@image}
      src={@image}
      alt="Scan this QR code to link your account"
      class="mx-auto max-w-full"
      width="256"
      height="256"
    />
    <p :if={@image && match?(%{expires_at: %DateTime{}}, @challenge)} class="zaq-text-caption">
      QR code expires at {Calendar.strftime(@challenge.expires_at, "%H:%M %Z")}.
    </p>
    <p :if={!@image} role="alert">Unable to display the QR code. Cancel and try again.</p>
    """
  end

  defp qr_image(%{type: :qr, value: value})
       when is_binary(value) and byte_size(value) in 1..2048 do
    case value |> QRCode.create() |> QRCode.render(:png) |> QRCode.to_base64() do
      {:ok, image} -> "data:image/png;base64," <> image
      _ -> nil
    end
  end

  defp qr_image(_), do: nil

  defp status_message("active"), do: "Device sign-in completed. Your credential is connected."

  defp status_message("initializing"),
    do: "Starting sign-in. Please wait; you can cancel this sign-in."

  defp status_message("interrupted"),
    do: "Sign-in was interrupted. Start a new device sign-in; the previous flow cannot resume."

  defp status_message("expired"), do: "The sign-in code expired. Start a new device sign-in."

  defp status_message("denied"),
    do: "Authorization was denied. Start a new device sign-in to try again."

  defp status_message("cancelled"), do: "Device sign-in cancelled."
  defp status_message("unavailable"), do: "This sign-in is no longer available. Start again."
  defp status_message(_), do: "Device sign-in failed. Start a new device sign-in to try again."
end
