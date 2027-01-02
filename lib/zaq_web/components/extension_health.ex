defmodule ZaqWeb.Components.ExtensionHealth do
  @moduledoc "Gateway connectivity displays for the Dashboard and Gateway Enrollment."

  use Phoenix.Component

  attr :id, :string, default: "dashboard-extension-health"
  attr :health, :map, required: true
  attr :variant, :atom, values: [:compact, :detailed], default: :compact

  def extension_health(%{variant: :detailed} = assigns) do
    assigns =
      assigns
      |> assign(:software_version, Map.get(assigns.health, :software_version))
      |> assign(:response_time, format_response_time(assigns.health))

    ~H"""
    <div
      id={@id}
      data-status={@health.status}
      class="zaq-layout-inline zaq-text-body-sm flex-wrap mb-4"
      aria-live="polite"
    >
      <span>Health RPC: {rpc_status(@health.status)}</span>
      <span>
        Last checked:
        <time :if={@health.checked_at} datetime={DateTime.to_iso8601(@health.checked_at)}>
          {Calendar.strftime(@health.checked_at, "%H:%M:%S UTC")}
        </time>
        <span :if={is_nil(@health.checked_at)}>—</span>
      </span>
      <span class="zaq-layout-inline-compact">
        Health: <.status_badge status={@health.status} />
      </span>
      <span>Response time: {@response_time || "—"}</span>
      <span :if={@software_version not in [nil, ""]}>Gateway version: {@software_version}</span>
    </div>
    """
  end

  def extension_health(assigns) do
    assigns = assign(assigns, :response_time, format_response_time(assigns.health))

    ~H"""
    <div
      id={@id}
      data-status={@health.status}
      class="zaq-layout-inline-compact zaq-text-body-sm w-full flex-wrap justify-between"
      aria-live="polite"
    >
      <span>Extension gateway</span>
      <span class="zaq-layout-inline-compact">
        <.status_badge status={@health.status} />
        <span :if={@response_time}>{@response_time}</span>
      </span>
    </div>
    """
  end

  defp format_response_time(%{response_time_us: nil}), do: nil
  defp format_response_time(%{response_time_us: 0}), do: "<1 µs"
  defp format_response_time(%{response_time_us: us}) when us < 1_000, do: "#{us} µs"

  defp format_response_time(%{response_time_us: us}) do
    ms = div(us, 1_000)

    case rem(us, 1_000) do
      0 ->
        "#{ms} ms"

      fraction ->
        decimals =
          fraction
          |> Integer.to_string()
          |> String.pad_leading(3, "0")
          |> String.trim_trailing("0")

        "#{ms}.#{decimals} ms"
    end
  end

  defp format_response_time(%{response_time_ms: ms}) when is_integer(ms), do: "#{ms} ms"
  defp format_response_time(_health), do: nil

  attr :status, :atom, required: true

  defp status_badge(assigns) do
    ~H"""
    <span class={["zaq-pill zaq-text-caption", tone(@status)]}>{label(@status)}</span>
    """
  end

  defp label(:unconfigured), do: "Unconfigured"
  defp label(:checking), do: "Checking…"
  defp label(:healthy), do: "Healthy"
  defp label(:unreachable), do: "Unreachable"
  defp label(:error), do: "Error"

  defp tone(:healthy), do: "zaq-pill--success"
  defp tone(:checking), do: "zaq-pill--accent zaq-pill--pulse"
  defp tone(:error), do: "zaq-pill--danger"
  defp tone(_status), do: "zaq-pill--elevated"

  defp rpc_status(:unconfigured), do: "Not configured"
  defp rpc_status(:checking), do: "Pending"
  defp rpc_status(:healthy), do: "OK"
  defp rpc_status(:unreachable), do: "Unavailable"
  defp rpc_status(:error), do: "Error"
end
