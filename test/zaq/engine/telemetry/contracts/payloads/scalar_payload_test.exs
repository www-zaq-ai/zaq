defmodule Zaq.Engine.Telemetry.Contracts.Payloads.ScalarPayloadTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Engine.Telemetry.Contracts.Payloads.ScalarPayload

  test "non-map input returns the default scalar" do
    assert ScalarPayload.from_map("not a map") === %ScalarPayload{}
  end

  property "nonnumeric values use a float fallback for atom and string keys" do
    check all(
            malformed_value <- one_of([string(:alphanumeric, min_length: 1), list_of(integer())])
          ) do
      assert %ScalarPayload{id: "requests", value: 0.0} =
               ScalarPayload.from_map(%{id: "requests", value: "19.5"})

      atom_keyed = ScalarPayload.from_map(%{id: "requests", value: malformed_value})
      string_keyed = ScalarPayload.from_map(%{"id" => "requests", "value" => malformed_value})

      assert %ScalarPayload{id: "requests", value: 0.0} = atom_keyed
      assert %ScalarPayload{id: "requests", value: 0.0} = string_keyed
    end
  end
end
