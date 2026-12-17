defmodule Zaq.Types.JsonArrayTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias StreamData
  alias Zaq.Types.JsonArray

  test "rejects JSON array text in cast" do
    assert JsonArray.cast("[]") == :error
  end

  test "rejects scalar values in dump" do
    assert JsonArray.dump(42) == :error
  end

  property "rejects JSON scalars from both callbacks" do
    check all(
            scalar <-
              StreamData.one_of([
                StreamData.string(:alphanumeric, max_length: 32),
                StreamData.integer(-1_000..1_000),
                StreamData.float(min: -1_000.0, max: 1_000.0),
                StreamData.boolean(),
                StreamData.constant(nil)
              ])
          ) do
      assert JsonArray.cast(scalar) == :error
      assert JsonArray.dump(scalar) == :error
    end
  end
end
