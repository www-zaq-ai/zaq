defmodule Zaq.System.HttpAuthorizationSchemesTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.System.HttpAuthorizationSchemes

  test "accepts 32 custom schemes and rejects 33" do
    schemes = Enum.map(1..32, fn index -> "Custom-#{index}" end)

    assert HttpAuthorizationSchemes.validate(schemes) == {:ok, schemes}
    assert HttpAuthorizationSchemes.validate(schemes ++ ["Custom-33"]) == :error
  end

  property "rejects a scalar or object instead of a scheme list" do
    check all(suffix <- string(:alphanumeric, min_length: 1, max_length: 16)) do
      name = "Custom-" <> suffix

      assert HttpAuthorizationSchemes.validate(name) == :error
      assert HttpAuthorizationSchemes.validate(%{"scheme" => name}) == :error
    end
  end
end
