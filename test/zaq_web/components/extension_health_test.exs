defmodule ZaqWeb.Components.ExtensionHealthTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Phoenix.LiveViewTest

  alias Zaq.Engine.Extension.Health
  alias ZaqWeb.Components.ExtensionHealth

  property "shows whole milliseconds without decimals on both surfaces" do
    check all(response_time_ms <- integer(1..60_000)) do
      health = %Health{
        status: :healthy,
        checked_at: ~U[2026-11-14 08:00:00Z],
        response_time_us: response_time_ms * 1_000
      }

      compact = render_component(&ExtensionHealth.extension_health/1, health: health)

      status_and_time =
        compact
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("span:has(> .zaq-pill)")
        |> LazyHTML.text()
        |> String.replace(~r/\s+/, " ")
        |> String.trim()

      assert status_and_time == "Healthy #{response_time_ms} ms"
      refute compact =~ "Health RPC"
      refute compact =~ "Last checked:"

      detailed =
        render_component(&ExtensionHealth.extension_health/1, health: health, variant: :detailed)

      assert detailed =~ "Health RPC: OK"
      assert detailed =~ "Response time: #{response_time_ms} ms"
      assert detailed =~ "08:00:00 UTC"
    end
  end

  test "formats sub-millisecond and fractional millisecond response times in both variants" do
    for {response_time_us, label} <- [
          {0, "<1 µs"},
          {1, "1 µs"},
          {350, "350 µs"},
          {999, "999 µs"},
          {1_000, "1 ms"},
          {1_001, "1.001 ms"},
          {1_250, "1.25 ms"},
          {12_345, "12.345 ms"}
        ],
        variant <- [:compact, :detailed] do
      html =
        render_component(&ExtensionHealth.extension_health/1,
          health: %Health{status: :healthy, response_time_us: response_time_us},
          variant: variant
        )

      span_texts =
        html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("span")
        |> Enum.map(&String.trim(LazyHTML.text(&1)))

      expected = if variant == :compact, do: label, else: "Response time: #{label}"
      assert expected in span_texts
    end
  end

  test "retains millisecond display for a snapshot from an older Engine" do
    health = %{status: :healthy, checked_at: nil, response_time_ms: 0}
    compact = render_component(&ExtensionHealth.extension_health/1, health: health)

    detailed =
      render_component(&ExtensionHealth.extension_health/1, health: health, variant: :detailed)

    assert compact =~ "0 ms"
    assert detailed =~ "Response time: 0 ms"
  end

  test "shows the gateway version after response time only in the detailed view" do
    health = %Health{status: :healthy, response_time_us: 8_000, software_version: "1.2.3"}
    compact = render_component(&ExtensionHealth.extension_health/1, health: health)

    detailed =
      render_component(&ExtensionHealth.extension_health/1, health: health, variant: :detailed)

    refute compact =~ "1.2.3"
    assert detailed =~ ~r/Response time: 8 ms.*Gateway version: 1\.2\.3/s

    without_version =
      render_component(&ExtensionHealth.extension_health/1,
        health: Map.delete(health, :software_version),
        variant: :detailed
      )

    refute without_version =~ "Gateway version:"
  end

  test "does not show a response duration when a check has no response or has not run" do
    for status <- [:unconfigured, :checking, :unreachable, :error] do
      checked_at = if status in [:unreachable, :error], do: ~U[2026-11-14 08:00:00Z]

      health = %Health{status: status, checked_at: checked_at}
      compact = render_component(&ExtensionHealth.extension_health/1, health: health)

      detailed =
        render_component(&ExtensionHealth.extension_health/1, health: health, variant: :detailed)

      refute compact =~ " ms"
      refute compact =~ " µs"
      refute compact =~ "Last checked:"
      assert detailed =~ "Response time: —"
      assert detailed =~ "Last checked:"
      assert String.contains?(detailed, "<time ") == not is_nil(checked_at)
    end
  end

  test "renders all connectivity states without implying entitlement" do
    for {status, label} <- [
          unconfigured: "Unconfigured",
          checking: "Checking",
          healthy: "Healthy",
          unreachable: "Unreachable",
          error: "Error"
        ] do
      html =
        render_component(&ExtensionHealth.extension_health/1, health: %Health{status: status})

      assert html =~ "Extension gateway"
      assert html =~ label
      refute html =~ "Licensed"
    end
  end

  test "shows last-check time but never renders raw failure details" do
    checked_at = ~U[2026-11-14 08:00:00Z]

    html =
      render_component(&ExtensionHealth.extension_health/1,
        health: %Health{status: :error, reason: :tls_error, checked_at: checked_at},
        variant: :detailed
      )

    assert html =~ DateTime.to_iso8601(checked_at)
    assert html =~ "Health RPC: Error"
    refute html =~ "tls_error"
  end
end
