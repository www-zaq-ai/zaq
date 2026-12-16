defmodule Zaq.Engine.Telemetry.RollupTest do
  use ExUnit.Case, async: true

  alias Ecto.Changeset
  alias Zaq.Engine.Telemetry.Rollup

  test "changeset accepts a complete local rollup and defaults the source" do
    attrs = %{
      metric_key: "qa.answer.latency_ms",
      bucket_start: ~U[2026-01-15 12:00:00.000000Z],
      bucket_size: "10m",
      dimension_key: "global",
      last_at: ~U[2026-01-15 12:03:00.123456Z]
    }

    changeset = Rollup.changeset(%Rollup{}, attrs)

    assert changeset.valid?

    assert {:ok,
            %Rollup{
              metric_key: "qa.answer.latency_ms",
              bucket_start: ~U[2026-01-15 12:00:00.000000Z],
              bucket_size: "10m",
              dimension_key: "global",
              last_at: ~U[2026-01-15 12:03:00.123456Z],
              source: "local"
            }} = Changeset.apply_action(changeset, :insert)
  end

  test "changeset requires rollup fields and source" do
    changeset = Rollup.changeset(%Rollup{}, %{source: nil})

    refute changeset.valid?

    required_fields =
      for {field, {_message, opts}} <- changeset.errors,
          Keyword.get(opts, :validation) == :required,
          do: field

    expected_fields = [
      :bucket_size,
      :bucket_start,
      :dimension_key,
      :last_at,
      :metric_key,
      :source
    ]

    assert Enum.sort(required_fields) == Enum.sort(expected_fields)
    assert Enum.sort(Enum.map(changeset.errors, &elem(&1, 0))) == Enum.sort(expected_fields)
  end
end
