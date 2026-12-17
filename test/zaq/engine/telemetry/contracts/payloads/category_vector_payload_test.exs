defmodule Zaq.Engine.Telemetry.Contracts.Payloads.CategoryVectorPayloadTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Engine.Telemetry.Contracts.Payloads.CategoryVectorPayload

  test "nonnumeric map values use a float fallback" do
    assert CategoryVectorPayload.from_parts([%{"label" => "Search", "value" => "42"}]) ===
             %CategoryVectorPayload{
               entries: [%{label: "Search", value: 0.0}],
               benchmark_entries: []
             }
  end

  test "non-list collections normalize independently" do
    assert CategoryVectorPayload.from_parts(
             %{label: "Search", value: 5},
             [%{"label" => "Baseline", "value" => 2}]
           ) ===
             %CategoryVectorPayload{
               entries: [],
               benchmark_entries: [%{label: "Baseline", value: 2.0}]
             }

    assert CategoryVectorPayload.from_parts([%{label: "Search", value: 5}], nil) ===
             %CategoryVectorPayload{
               entries: [%{label: "Search", value: 5.0}],
               benchmark_entries: []
             }
  end

  test "a non-map member becomes a placeholder between valid entries" do
    assert CategoryVectorPayload.from_parts([
             %{label: "Search", value: 1.5},
             :malformed,
             %{label: "Answer", value: 3}
           ]) ===
             %CategoryVectorPayload{
               entries: [
                 %{label: "Search", value: 1.5},
                 %{label: "unknown", value: 0.0},
                 %{label: "Answer", value: 3.0}
               ],
               benchmark_entries: []
             }
  end

  property "normalization preserves order and is idempotent" do
    check all(
            observed <-
              list_of(
                tuple({
                  string(:alphanumeric, min_length: 1, max_length: 12),
                  integer(-1_000..1_000)
                }),
                max_length: 8
              ),
            benchmarks <-
              list_of(
                tuple({
                  string(:alphanumeric, min_length: 1, max_length: 12),
                  integer(-1_000..1_000)
                }),
                max_length: 8
              )
          ) do
      entries = Enum.map(observed, fn {label, value} -> %{label: label, value: value} end)

      benchmark_entries =
        Enum.map(benchmarks, fn {label, value} -> %{"label" => label, "value" => value} end)

      payload = CategoryVectorPayload.from_parts(entries, benchmark_entries)

      assert Enum.map(payload.entries, & &1.label) == Enum.map(observed, &elem(&1, 0))
      assert Enum.map(payload.benchmark_entries, & &1.label) == Enum.map(benchmarks, &elem(&1, 0))
      assert Enum.all?(payload.entries ++ payload.benchmark_entries, &is_float(&1.value))

      assert CategoryVectorPayload.from_parts(payload.entries, payload.benchmark_entries) ===
               payload
    end
  end
end
