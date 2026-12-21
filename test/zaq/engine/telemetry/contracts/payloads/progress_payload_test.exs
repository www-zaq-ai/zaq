defmodule Zaq.Engine.Telemetry.Contracts.Payloads.ProgressPayloadTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Engine.Telemetry.Contracts.Payloads.ProgressPayload

  test "non-negative floats truncate independently" do
    assert ProgressPayload.from_values(8.9, 2.75) ===
             %ProgressPayload{total: 8, remaining: 2}
  end

  test "unsupported and negative values fall back independently" do
    assert ProgressPayload.from_values(-1, 4) ===
             %ProgressPayload{total: 0, remaining: 4}

    assert ProgressPayload.from_values(8, -0.5) ===
             %ProgressPayload{total: 8, remaining: 0}

    assert ProgressPayload.from_values("8", nil) ===
             %ProgressPayload{total: 0, remaining: 0}
  end

  property "normalizing countdown fields is non-negative and idempotent" do
    value =
      one_of([
        integer(-100..100),
        map(integer(-100..100), &(&1 / 4)),
        member_of([nil, "8", false])
      ])

    check all(total <- value, remaining <- value) do
      payload = ProgressPayload.from_values(total, remaining)

      assert is_integer(payload.total) and payload.total >= 0
      assert is_integer(payload.remaining) and payload.remaining >= 0
      assert ProgressPayload.from_values(payload.total, payload.remaining) === payload
    end
  end
end
