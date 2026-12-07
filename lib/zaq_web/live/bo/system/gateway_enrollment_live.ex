defmodule ZaqWeb.Live.BO.System.GatewayEnrollmentLive do
  @moduledoc "Back Office controls for preparing, monitoring and recovering Portal enrollment."
  use ZaqWeb, :live_view

  alias Zaq.{Event, NodeRouter}
  alias ZaqWeb.Components.DesignSystem.{Button, CardShell, Input, SecretInput}
  alias ZaqWeb.Live.BO.AI.BOActor

  @resumable_phases [:PENDING, :OUTCOME_UNKNOWN, :BINDING_WRITE_PENDING]

  @impl true
  def mount(_params, _session, socket) do
    if BOActor.super_admin?(socket.assigns.current_user) do
      socket =
        assign(socket,
          current_path: ~p"/bo/gateway-enrollment",
          progress: nil,
          error: nil,
          busy: nil,
          form_operation_id: Ecto.UUID.generate()
        )

      {:ok, if(connected?(socket), do: request(socket, :status), else: socket)}
    else
      {:ok, redirect(socket, to: ~p"/bo/system-config")}
    end
  end

  @impl true
  def handle_event(_event, _params, %{assigns: %{busy: busy}} = socket) when not is_nil(busy),
    do: {:noreply, socket}

  def handle_event("status", _params, socket), do: {:noreply, request(socket, :status)}

  def handle_event("prepare", _params, socket) do
    if can_prepare?(socket.assigns),
      do: {:noreply, request(socket, :prepare)},
      else: {:noreply, socket}
  end

  def handle_event(
        "start",
        %{"operation_id" => id, "installation_id" => installation, "token" => token},
        socket
      ) do
    if id == socket.assigns.form_operation_id and can_start?(socket.assigns) do
      {:noreply,
       request(socket, :start, %{operation_id: id, installation_id: installation, token: token})}
    else
      {:noreply, socket}
    end
  end

  def handle_event("resume", _params, socket) do
    if can_resume?(socket.assigns) do
      {:noreply, request(socket, :resume, %{operation_id: socket.assigns.progress.operation_id})}
    else
      {:noreply, socket}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl true
  def handle_async(:gateway_enrollment, {:ok, {:ok, progress}}, socket) do
    socket =
      if progress.phase == :REJECTED and progress.operation_id == socket.assigns.form_operation_id,
        do: assign(socket, :form_operation_id, Ecto.UUID.generate()),
        else: socket

    {:noreply, assign(socket, progress: progress, busy: nil, error: nil)}
  end

  def handle_async(:gateway_enrollment, {:ok, {:error, :unauthorized}}, socket),
    do: {:noreply, push_navigate(socket, to: ~p"/bo/system-config")}

  def handle_async(:gateway_enrollment, {:ok, {:error, reason}}, socket),
    do: {:noreply, show_error(socket, reason)}

  def handle_async(:gateway_enrollment, {:exit, _reason}, socket),
    do: {:noreply, show_error(socket, :outcome_unknown)}

  defp show_error(socket, reason) do
    operation = socket.assigns.busy

    error = %{
      message: error_message(reason, operation),
      correctable?: invalid_start?(reason, operation)
    }

    assign(socket, busy: nil, error: error)
  end

  defp request(socket, operation, params \\ %{}) do
    event =
      params
      |> Map.put(:operation, operation)
      |> Event.new(:engine,
        actor: %{user_id: socket.assigns.current_user.id},
        opts: [action: :extension_enrollment, confidential: true]
      )

    socket
    |> assign(busy: operation, error: nil)
    |> start_async(:gateway_enrollment, fn -> NodeRouter.dispatch(event).response end)
  end

  defp can_prepare?(%{error: nil, progress: %{phase: :UNPREPARED}}), do: true
  defp can_prepare?(_), do: false

  defp can_start?(%{
         error: error,
         progress: %{phase: phase, portal_url: url, identity: identity} = progress
       })
       when phase in [:PREPARED, :REJECTED] do
    is_binary(url) and not is_nil(identity) and not progress.cleanup_pending and
      (is_nil(error) or error.correctable?)
  end

  defp can_start?(_), do: false

  defp invalid_start?(:invalid_argument, :start), do: true
  defp invalid_start?(%{code: :INVALID_ARGUMENT}, :start), do: true
  defp invalid_start?(_reason, _operation), do: false

  defp can_resume?(%{error: nil, progress: %{operation_id: id} = progress}) when is_binary(id),
    do: progress.phase in @resumable_phases or progress.cleanup_pending

  defp can_resume?(_), do: false

  defp status_text(nil), do: "Enrollment status unavailable"
  defp status_text(%{phase: :UNPREPARED}), do: "Identity not prepared"
  defp status_text(%{phase: :PREPARED}), do: "Ready for a Portal token"
  defp status_text(%{phase: :PENDING}), do: "Enrollment accepted; waiting for Portal"
  defp status_text(%{phase: :OUTCOME_UNKNOWN}), do: "Portal outcome unknown"

  defp status_text(%{phase: :BINDING_WRITE_PENDING}),
    do: "Verified binding awaiting durable storage"

  defp status_text(%{phase: :ENROLLED}), do: "Enrolled"
  defp status_text(%{phase: :REJECTED}), do: "Enrollment rejected"

  defp error_message(:outcome_unknown, :status),
    do: "Status could not be read. Check status again."

  defp error_message(reason, _) when reason in [:outcome_unknown, :invalid_reply],
    do: "The result is unknown. Check status before trying again."

  defp error_message(:unsupported, _), do: "Gateway enrollment is not enabled on this connection."
  defp error_message(:busy, _), do: "Gateway is busy. Check status again shortly."

  defp error_message(reason, _) when reason in [:invalid_argument, :INVALID_ARGUMENT],
    do: "Check the installation ID and the one-time token format."

  defp error_message(%{code: code, retry_after_seconds: delay}, operation) do
    message = error_message(code, operation)
    if delay, do: "#{message} Try again in #{delay} seconds.", else: message
  end

  defp error_message(:BUSY, operation), do: error_message(:busy, operation)
  defp error_message(:CONFIGURATION, _), do: "Check the Gateway and ZAQ Portal configuration."

  defp error_message(code, _) when code in [:PORTAL_AUTHENTICATION, :PORTAL_FORBIDDEN],
    do: "Portal rejected authorization. Check the installation, fingerprint and token in Portal."

  defp error_message(code, _) when code in [:CONFLICT, :NOT_FOUND, :PORTAL_CONFLICT],
    do:
      "The installation or attempt no longer matches. Check status and confirm the installation in Portal."

  defp error_message(:PORTAL_REJECTED, _), do: "Portal rejected the enrollment request."
  defp error_message(:PORTAL_TEMPORARY, _), do: "Portal is temporarily unavailable."
  defp error_message(:INVALID_BINDING, _), do: "Gateway could not verify the Portal binding."

  defp error_message(:RETRY_WINDOW_ELAPSED, _),
    do: "The Portal retry window has elapsed. Confirm the installation state in Portal."

  defp error_message(_, _), do: "Gateway is unavailable. Check status again."
end
