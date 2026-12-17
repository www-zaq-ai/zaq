defmodule Zaq.Engine.Extension.HttpCredentials.DeleteProviderTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Engine.Extension.HttpCredentials.DeleteProvider

  property "denies provider deletion without an authenticated Extension context" do
    check all(id <- integer(1..9_223_372_036_854_775_807), max_runs: 30) do
      for context <- [%{}, %{extension: false}, %{extension: nil}, %{extension: "true"}] do
        assert DeleteProvider.run(%{id: id}, context) == {:error, :permission_denied}
      end
    end
  end
end
