defmodule Zaq.Engine.Telemetry.Contracts.Payloads.SeriesPayloadTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Engine.Telemetry.Contracts.Payloads.SeriesPayload

  test "from_parts/3 defaults malformed top-level inputs" do
    assert SeriesPayload.from_parts(:invalid_labels, %{key: "latency"}, :invalid_benchmarks) ===
             %SeriesPayload{labels: [], series: [], benchmarks: %{}, baseline: nil}
  end

  test "from_parts/4 normalizes chart data and defaults malformed series entries and points" do
    labels = [:mon, "Tue", 3]

    series = [
      %{"key" => "latency", "values" => [12, 1.25, "bad", nil]},
      :invalid_item,
      %{key: "throughput", name: "Requests", values: :invalid_values}
    ]

    benchmarks = %{"latency" => 9}

    baseline = %{
      "key" => "sla",
      "label" => "SLA",
      "value" => 10,
      "values" => [10, 10.5, :missing]
    }

    assert SeriesPayload.from_parts(labels, series, benchmarks, baseline) ===
             %SeriesPayload{
               labels: ["mon", "Tue", "3"],
               series: [
                 %{key: "latency", name: "latency", values: [12.0, 1.25, 0.0, 0.0]},
                 %{key: "series", name: "Series", values: []},
                 %{key: "throughput", name: "Requests", values: []}
               ],
               benchmarks: %{"latency" => 9},
               baseline: %{key: "sla", label: "SLA", value: 10.0, values: [10.0, 10.5, 0.0]}
             }
  end

  property "series point normalization preserves positions and is idempotent" do
    values =
      one_of([
        integer(-1_000..1_000),
        map(integer(-1_000..1_000), &(&1 + 0.5)),
        member_of([nil, :missing, "n/a", false, %{}])
      ])

    check all(points <- list_of(values, max_length: 25), max_runs: 50) do
      series_item = %{key: "metric", name: "Metric", values: points}
      payload = SeriesPayload.from_parts(["period"], [series_item], %{})
      [normalized_values] = Enum.map(payload.series, & &1.values)

      assert length(normalized_values) == length(points)
      assert Enum.all?(normalized_values, &is_float/1)

      Enum.zip(points, normalized_values)
      |> Enum.each(fn
        {input, output} when is_integer(input) or is_float(input) ->
          assert output == input

        {_input, output} ->
          assert output === 0.0
      end)

      assert SeriesPayload.from_parts(
               payload.labels,
               payload.series,
               payload.benchmarks,
               payload.baseline
             ) === payload
    end
  end
end
