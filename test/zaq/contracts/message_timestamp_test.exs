defmodule Zaq.Contracts.MessageTimestampTest do
  use ExUnit.Case, async: true

  alias Zaq.Contracts.MessageTimestamp

  test "uses the recorded naive timestamp when the provider timestamp is absent" do
    recorded_at = ~N[2026-10-02 12:34:56.123456]

    assert MessageTimestamp.from_message(%{
             provider_sent_at: nil,
             inserted_at: recorded_at
           }) == %{value: recorded_at, source: :recorded}
  end
end
