defmodule Zaq.Engine.Telemetry.Contracts.DashboardChartTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Engine.Telemetry.Contracts.DashboardChart

  alias Zaq.Engine.Telemetry.Contracts.Payloads.{
    CategoryVectorPayload,
    ProgressPayload,
    ScalarListPayload,
    ScalarPayload,
    SeriesPayload,
    StatusListPayload
  }

  test "metric cards normalize metrics and inherit their display range" do
    chart =
      DashboardChart.new(%{
        "kind" => :metric_cards,
        "summary" => %{
          "metrics" => [%{"id" => "requests", "label" => "Requests", "value" => 3}]
        },
        "meta" => %{"range" => "7d"}
      })

    assert chart.kind == :metric_cards
    assert %ScalarListPayload{items: [item]} = chart.payload
    assert %ScalarPayload{id: "requests", label: "Requests", value: 3.0} = item
    assert item.display.range == "7d"
    assert chart.summary.metrics == [item]
  end

  test "time series normalize benchmarks and build a canonical baseline overlay" do
    chart =
      DashboardChart.new(%{
        "kind" => :time_series,
        "labels" => ["Mon", "Tue"],
        "series" => [%{"key" => "latency", "name" => "Latency", "values" => [1, 2]}],
        "summary" => %{"benchmarks" => ["invalid"]},
        "baseline" => %{"for" => :latency, "label" => "SLA", "value" => 5}
      })

    expected_baseline = %{
      key: "latency",
      label: "SLA",
      value: 5.0,
      values: [5.0, 5.0]
    }

    assert chart.kind == :time_series

    assert %SeriesPayload{
             labels: ["Mon", "Tue"],
             series: [%{key: "latency", name: "Latency", values: [1.0, 2.0]}],
             benchmarks: %{},
             baseline: ^expected_baseline
           } = chart.payload

    assert chart.payload.benchmarks == %{}
    assert chart.summary.benchmarks == %{}
    assert chart.summary.baseline == expected_baseline
  end

  test "bar chart builds a category vector from bars" do
    chart =
      DashboardChart.new(%{
        kind: :bar,
        summary: %{"bars" => [%{"label" => "Docs", "value" => 4}]}
      })

    assert chart.kind == :bar

    assert %CategoryVectorPayload{
             entries: [%{label: "Docs", value: 4.0}],
             benchmark_entries: []
           } = chart.payload
  end

  test "donut chart builds a category vector from segments" do
    chart =
      DashboardChart.new(%{
        kind: :donut,
        summary: %{"segments" => [%{"label" => "Email", "value" => 6}]}
      })

    assert chart.kind == :donut

    assert %CategoryVectorPayload{
             entries: [%{label: "Email", value: 6.0}],
             benchmark_entries: []
           } = chart.payload
  end

  test "radar chart builds category and benchmark vectors from axes" do
    chart =
      DashboardChart.new(%{
        kind: :radar,
        summary: %{
          "axes" => [%{"label" => "Quality", "value" => 3}],
          "benchmark_axes" => [%{"label" => "Quality", "value" => 4}]
        }
      })

    assert chart.kind == :radar

    assert %CategoryVectorPayload{
             entries: [%{label: "Quality", value: 3.0}],
             benchmark_entries: [%{label: "Quality", value: 4.0}]
           } = chart.payload
  end

  test "gauge chart builds a scalar payload" do
    chart =
      DashboardChart.new(%{
        kind: :gauge,
        summary: %{"label" => "Success", "value" => 84, "unit" => "%"}
      })

    assert chart.kind == :gauge
    assert %ScalarPayload{label: "Success", value: 84.0, unit: "%"} = chart.payload
  end

  test "status grid builds a status list payload" do
    chart =
      DashboardChart.new(%{
        kind: :status_grid,
        summary: %{
          "items" => [%{"label" => "Queue", "status" => "healthy", "detail" => "Ready"}]
        }
      })

    assert chart.kind == :status_grid

    assert %StatusListPayload{
             items: [%{label: "Queue", status: "healthy", detail: "Ready"}]
           } = chart.payload
  end

  test "progress chart builds a progress payload" do
    chart =
      DashboardChart.new(%{
        kind: :progress,
        summary: %{"total" => 12, "remaining" => 3}
      })

    assert chart.kind == :progress
    assert %ProgressPayload{total: 12, remaining: 3} = chart.payload
  end

  test "unknown map kind preserves its envelope values and summary as payload" do
    chart =
      DashboardChart.new(%{
        kind: :custom,
        id: "custom",
        title: "Custom",
        summary: %{count: 7}
      })

    assert chart.kind == :custom
    assert chart.id == "custom"
    assert chart.title == "Custom"
    assert chart.summary == %{count: 7}
    assert chart.payload == %{count: 7}
  end

  test "non-map input returns the default chart" do
    assert DashboardChart.new(nil) == %DashboardChart{}
  end

  test "legacy constructor delegates to new/1" do
    attrs = %{kind: :progress, id: "jobs", summary: %{total: 10, remaining: 2}}

    legacy_constructor = Function.capture(DashboardChart, :from_legacy_map, 1)
    chart = legacy_constructor.(attrs)

    assert chart == DashboardChart.new(attrs)
    assert chart.id == "jobs"
    assert %ProgressPayload{total: 10, remaining: 2} = chart.payload
  end

  test "Access update changes the chart title without changing the original" do
    chart = DashboardChart.new(%{kind: :progress, id: "jobs", title: "Jobs"})

    {old_title, updated_chart} =
      get_and_update_in(chart, [:title], fn title -> {title, title <> " queued"} end)

    assert old_title == "Jobs"
    assert updated_chart == %{chart | title: "Jobs queued"}
    assert chart.title == "Jobs"
  end

  test "Access pop removes a title from the returned chart only" do
    chart = DashboardChart.new(%{kind: :progress, id: "jobs", title: "Jobs"})

    {popped_title, popped_chart} = pop_in(chart, [:title])

    assert popped_title == "Jobs"
    assert popped_chart.__struct__ == DashboardChart
    assert popped_chart.id == "jobs"
    refute Map.has_key?(popped_chart, :title)
    assert chart.title == "Jobs"
  end

  test "invalid requested baseline is omitted from payload and summary" do
    chart =
      DashboardChart.new(%{
        kind: :time_series,
        labels: ["Mon"],
        series: [%{key: "latency", values: [4]}],
        baseline: %{for: 42, value: 5}
      })

    assert %SeriesPayload{
             series: [%{key: "latency", name: "latency", values: [4.0]}],
             baseline: nil
           } = chart.payload

    assert chart.summary.baseline == nil
  end

  property "atom and string baseline references produce the same overlay" do
    check all(
            labels <-
              list_of(string(:alphanumeric, min_length: 1, max_length: 8),
                min_length: 1,
                max_length: 8
              ),
            value <- integer(0..100),
            {atom_key, string_key} <-
              member_of([{:latency, "latency"}, {:requests, "requests"}])
          ) do
      attrs = %{
        kind: :time_series,
        labels: labels,
        series: [%{key: string_key, values: List.duplicate(0, length(labels))}]
      }

      atom_chart =
        DashboardChart.new(
          Map.put(attrs, :baseline, %{for: atom_key, label: "SLA", value: value})
        )

      string_chart =
        DashboardChart.new(
          Map.put(attrs, :baseline, %{"for" => string_key, "label" => "SLA", "value" => value})
        )

      assert %SeriesPayload{baseline: baseline} = atom_chart.payload
      assert baseline == string_chart.payload.baseline
      assert baseline == atom_chart.summary.baseline
      assert baseline == string_chart.summary.baseline
      assert baseline.key == string_key
      assert baseline.label == "SLA"
      assert baseline.value == value * 1.0
      assert baseline.values == List.duplicate(value * 1.0, length(labels))
    end
  end
end
