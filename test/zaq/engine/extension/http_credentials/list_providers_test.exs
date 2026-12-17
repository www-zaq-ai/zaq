defmodule Zaq.Engine.Extension.HttpCredentials.ListProvidersTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Engine.Extension.HttpCredentials.ListProviders

  property "requires the trusted Extension context to list providers" do
    for context <- [
          %{},
          %{"extension" => true},
          %{extension: false},
          %{extension: nil},
          %{extension: "true"}
        ] do
      assert ListProviders.run(%{}, context) == {:error, :permission_denied}
    end

    check all(
            untrusted_value <-
              StreamData.one_of([
                StreamData.binary(),
                StreamData.integer(),
                StreamData.list_of(StreamData.integer(), max_length: 3)
              ]),
            max_runs: 30
          ) do
      assert ListProviders.run(%{}, %{extension: untrusted_value}) ==
               {:error, :permission_denied}
    end
  end
end
