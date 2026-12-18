defmodule Zaq.Engine.Telemetry.PointTest do
  use ExUnit.Case, async: true

  alias Zaq.Engine.Telemetry.Point

  test "changeset accepts required measurement fields and defaults the source" do
    attrs = %{
      metric_key: "qa.message.count",
      occurred_at: ~U[2026-01-15 12:00:00.123456Z],
      value: 3.0,
      dimension_key: "global"
    }

    changeset = Point.changeset(%Point{}, attrs)

    assert changeset.valid?
    assert Ecto.Changeset.get_field(changeset, :metric_key) == "qa.message.count"
    assert Ecto.Changeset.get_field(changeset, :occurred_at) == ~U[2026-01-15 12:00:00.123456Z]
    assert Ecto.Changeset.get_field(changeset, :value) == 3.0
    assert Ecto.Changeset.get_field(changeset, :dimension_key) == "global"
    assert Ecto.Changeset.get_field(changeset, :source) == "local"
  end

  test "changeset requires measurement fields and source" do
    changeset = Point.changeset(%Point{}, %{source: nil})

    refute changeset.valid?

    assert Ecto.Changeset.traverse_errors(changeset, fn {_message, opts} ->
             Keyword.fetch!(opts, :validation)
           end) == %{
             metric_key: [:required],
             occurred_at: [:required],
             value: [:required],
             dimension_key: [:required],
             source: [:required]
           }
  end
end
