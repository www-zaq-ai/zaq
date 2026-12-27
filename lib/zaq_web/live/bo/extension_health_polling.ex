defmodule ZaqWeb.Live.BO.ExtensionHealthPolling do
  @moduledoc "Refreshes the Engine's cached gateway health for connected BO views."

  import Phoenix.Component, only: [assign: 2]
  import Phoenix.LiveView, only: [attach_hook: 4, cancel_async: 2, connected?: 1, start_async: 3]

  alias Zaq.Engine.Extension.Health
  alias Zaq.Event
  alias Zaq.NodeRouter

  @refresh_ms 30_000
  @read_timeout_ms 2_000

  def attach(socket) do
    socket
    |> assign(
      extension_health: %Health{status: :checking},
      extension_health_request: nil,
      extension_health_timer: nil
    )
    |> attach_hook(:extension_health, :handle_info, &handle_info/2)
    |> attach_hook(:extension_health, :handle_async, &handle_async/3)
    |> refresh()
  end

  defp handle_info(:refresh_extension_health, socket), do: {:halt, refresh(socket)}

  defp handle_info({:extension_ui_catalog_changed, _server}, socket), do: {:cont, refresh(socket)}

  defp handle_info(
         {:extension_health_timeout, ref},
         %{assigns: %{extension_health_request: ref}} = socket
       ) do
    socket = cancel_async(socket, :extension_health)
    {:halt, finish(socket, %Health{status: :unreachable, reason: :timeout})}
  end

  defp handle_info({:extension_health_timeout, _ref}, socket), do: {:halt, socket}
  defp handle_info(_message, socket), do: {:cont, socket}

  defp handle_async(
         :extension_health,
         result,
         %{assigns: %{extension_health_request: ref}} = socket
       )
       when not is_nil(ref) do
    health =
      case result do
        {:ok, %Event{response: {:ok, %Health{} = health}}} -> health
        _ -> %Health{status: :unreachable, reason: :engine_unavailable}
      end

    {:halt, finish(socket, health)}
  end

  defp handle_async(:extension_health, _result, socket), do: {:halt, socket}
  defp handle_async(_key, _result, socket), do: {:cont, socket}

  @doc "Reads current Gateway connectivity using the existing Engine health event."
  def refresh(socket) do
    if connected?(socket) and is_nil(socket.assigns.extension_health_request) do
      event =
        Event.new(%{}, :engine,
          actor: %{user_id: socket.assigns.current_user.id},
          opts: [action: :extension_health, confidential: true]
        )

      ref = make_ref()
      cancel_timer(socket)
      timer = Process.send_after(self(), {:extension_health_timeout, ref}, @read_timeout_ms)

      socket
      |> assign(extension_health_request: ref, extension_health_timer: timer)
      |> start_async(:extension_health, fn -> NodeRouter.dispatch(event) end)
    else
      socket
    end
  end

  defp finish(socket, health) do
    cancel_timer(socket)
    timer = Process.send_after(self(), :refresh_extension_health, @refresh_ms)

    assign(socket,
      extension_health: health,
      extension_health_request: nil,
      extension_health_timer: timer
    )
  end

  defp cancel_timer(socket) do
    if socket.assigns.extension_health_timer,
      do: Process.cancel_timer(socket.assigns.extension_health_timer)
  end
end
