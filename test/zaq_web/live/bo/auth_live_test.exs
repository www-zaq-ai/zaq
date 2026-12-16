defmodule ZaqWeb.Live.BO.AuthLiveTest do
  use ExUnit.Case, async: true

  test "aliases the shared BO authentication components for callers" do
    {aliases, []} =
      Code.eval_string("""
      use ZaqWeb.Live.BO.AuthLive

      {AuthLayout, DSButton, DSInput, DSLink, DSSecretInput}
      """)

    assert aliases == {
             ZaqWeb.Components.DesignSystem.AuthLayout,
             ZaqWeb.Components.DesignSystem.Button,
             ZaqWeb.Components.DesignSystem.Input,
             ZaqWeb.Components.DesignSystem.Link,
             ZaqWeb.Components.DesignSystem.SecretInput
           }
  end
end
