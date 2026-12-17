defmodule Zaq.Engine.Telemetry.Contracts.Payloads.StatusListPayloadTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Engine.Telemetry.Contracts.Payloads.StatusListPayload

  test "non-list input yields an empty payload" do
    assert StatusListPayload.from_items(%{label: "Ingestion", status: :ready}) ===
             %StatusListPayload{items: []}
  end

  test "an invalid item becomes a placeholder between valid entries" do
    assert StatusListPayload.from_items([
             %{label: "Queue", status: :ready, detail: "idle"},
             :invalid_item,
             %{"label" => "Worker", "status" => "offline", "detail" => "unreachable"}
           ]) ===
             %StatusListPayload{
               items: [
                 %{label: "Queue", status: :ready, detail: "idle"},
                 %{label: "Unknown", status: "unknown", detail: ""},
                 %{label: "Worker", status: "offline", detail: "unreachable"}
               ]
             }
  end

  property "every non-map list element contributes one canonical placeholder" do
    invalid_item =
      one_of([integer(), string(:alphanumeric), constant(nil), tuple({integer(), integer()})])

    check all(items <- list_of(invalid_item, min_length: 1, max_length: 8)) do
      assert StatusListPayload.from_items(items) ==
               %StatusListPayload{
                 items:
                   List.duplicate(
                     %{label: "Unknown", status: "unknown", detail: ""},
                     length(items)
                   )
               }
    end
  end
end
