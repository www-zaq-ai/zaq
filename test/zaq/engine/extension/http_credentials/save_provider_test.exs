defmodule Zaq.Engine.Extension.HttpCredentials.SaveProviderTest do
  use ExUnit.Case, async: true

  alias Zaq.Engine.Extension.HttpCredentials.SaveProvider

  test "requires trusted Extension context to save an HTTP provider" do
    params = %{
      name: "Gateway provider",
      authorization_scheme: "GatewayEnrollment",
      host_patterns: ["api.example.test"],
      enabled: true
    }

    assert SaveProvider.run(params, %{}) == {:error, :permission_denied}
    assert SaveProvider.run(params, %{extension: false}) == {:error, :permission_denied}
  end
end
