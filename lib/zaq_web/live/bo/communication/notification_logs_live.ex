defmodule ZaqWeb.Live.BO.Communication.NotificationLogsLive do
  @moduledoc """
  BO LiveView for browsing notification audit logs.

  Paginated table of all `notification_logs` rows, ordered newest-first.
  A "View more" modal shows the full payload (subject + body) for a row.
  Engine owns these reads; Channels availability affects delivery, not browsing.
  """

  use ZaqWeb, :live_view
  on_mount {ZaqWeb.Live.BO.Communication.ServiceGate, [:engine]}

  alias Zaq.Event
  alias Zaq.RuntimeDeps
  alias ZaqWeb.Helpers.Timezone

  @per_page 20

  @impl true
  def mount(_params, _session, socket) do
    available = socket.assigns.service_available

    socket =
      socket
      |> assign(:page_title, "Notification Logs")
      |> assign(:current_path, "/bo/channels/notifications/logs")
      |> assign(:page, 1)
      |> assign(:per_page, @per_page)
      |> assign(:selected_log, nil)
      |> assign(:recipient_filter, "")
      |> assign(:logs, [])
      |> assign(:total, 0)

    socket = if available, do: load_logs(socket), else: socket

    {:ok, socket}
  end

  @impl true
  def handle_params(_params, _uri, socket), do: {:noreply, socket}

  @impl true
  def handle_event("next_page", _params, socket) do
    total_pages = ceil(socket.assigns.total / socket.assigns.per_page)

    socket =
      if socket.assigns.page < total_pages do
        socket |> assign(:page, socket.assigns.page + 1) |> load_logs()
      else
        socket
      end

    {:noreply, socket}
  end

  def handle_event("prev_page", _params, socket) do
    socket =
      if socket.assigns.page > 1 do
        socket |> assign(:page, socket.assigns.page - 1) |> load_logs()
      else
        socket
      end

    {:noreply, socket}
  end

  def handle_event("filter_recipient", %{"value" => value}, socket) do
    socket =
      socket
      |> assign(:recipient_filter, value)
      |> assign(:page, 1)
      |> load_logs()

    {:noreply, socket}
  end

  def handle_event("view_log", %{"id" => id}, socket) do
    socket =
      case read_logs(socket, :get_notification_log, %{id: id}) do
        {:ok, log} ->
          assign(socket, :selected_log, log)

        {:error, :not_found} ->
          socket
          |> assign(:selected_log, nil)
          |> put_flash(:error, "Notification log is no longer available.")

        _error ->
          engine_unavailable(socket)
      end

    {:noreply, socket}
  end

  def handle_event("close_modal", _params, socket) do
    {:noreply, assign(socket, :selected_log, nil)}
  end

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  defp load_logs(socket) do
    request = %{
      page: socket.assigns.page,
      per_page: socket.assigns.per_page,
      recipient_filter: socket.assigns.recipient_filter
    }

    case read_logs(socket, :list_notification_logs, request) do
      {:ok, %{logs: logs, total: total}} ->
        socket |> assign(:logs, logs) |> assign(:total, total)

      {:error, :invalid_notification_log_query} ->
        put_flash(socket, :error, "Invalid notification log filters or page.")

      _error ->
        engine_unavailable(socket)
    end
  end

  defp read_logs(socket, action, request) do
    user_id = socket.assigns.current_user.id
    actor = %{kind: :bo_user, user_id: user_id, subject: to_string(user_id)}
    event = Event.new(request, :engine, actor: actor, opts: [action: action, confidential: true])

    case RuntimeDeps.node_router().dispatch(event) do
      %Event{response: response} -> response
      _ -> {:error, :engine_unavailable}
    end
  rescue
    _error -> {:error, :engine_unavailable}
  catch
    :exit, _reason -> {:error, :engine_unavailable}
  end

  defp engine_unavailable(socket) do
    socket
    |> assign(:service_available, false)
    |> assign(:logs, [])
    |> assign(:total, 0)
    |> assign(:selected_log, nil)
  end
end
