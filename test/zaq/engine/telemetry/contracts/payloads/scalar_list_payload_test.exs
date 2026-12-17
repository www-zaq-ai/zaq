defmodule Zaq.Engine.Telemetry.Contracts.Payloads.ScalarListPayloadTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Engine.Telemetry.Contracts.Payloads.{ScalarListPayload, ScalarPayload}

  test "normalizes raw metric maps and preserves prebuilt metrics in order" do
    prebuilt = %ScalarPayload{
      id: "active_users",
      label: "Active users",
      value: 4.5,
      unit: "users"
    }

    assert ScalarListPayload.from_items([
             %{id: "requests", label: "Requests", value: 12, unit: "requests"},
             prebuilt
           ]) ===
             %ScalarListPayload{
               items: [
                 %ScalarPayload{
                   id: "requests",
                   label: "Requests",
                   value: 12.0,
                   unit: "requests"
                 },
                 prebuilt
               ]
             }
  end

  test "a non-list argument returns an empty collection" do
    assert ScalarListPayload.from_items(%{id: "requests", value: 12}) ==
             %ScalarListPayload{items: []}
  end

  property "each input item contributes one scalar in the same position" do
    check all(items <- list_of(member_of([:map, :scalar]), max_length: 12)) do
      input_items =
        items
        |> Enum.with_index()
        |> Enum.map(fn
          {:map, index} -> %{id: "metric-#{index}", value: index}
          {:scalar, index} -> %ScalarPayload{id: "metric-#{index}", value: index * 1.0}
        end)

      expected_ids = Enum.map(input_items, & &1.id)
      %ScalarListPayload{items: payloads} = ScalarListPayload.from_items(input_items)

      assert Enum.map(payloads, fn %ScalarPayload{id: id} -> id end) == expected_ids
    end
  end
end
