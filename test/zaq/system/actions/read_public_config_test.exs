defmodule Zaq.System.Actions.ReadPublicConfigTest do
  use ExUnit.Case, async: false

  alias Zaq.Agent.Tools.ActionContract
  alias Zaq.System.Actions.ReadPublicConfig

  test "returns configuration_unavailable when the user portal URL is unset" do
    previous = Application.fetch_env(:zaq, :user_portal_base_url)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:zaq, :user_portal_base_url, value)
        :error -> Application.delete_env(:zaq, :user_portal_base_url)
      end
    end)

    Application.delete_env(:zaq, :user_portal_base_url)

    assert ActionContract.execute(ReadPublicConfig, %{key: "user_portal_base_url"}) ==
             {:ok, %{error: :configuration_unavailable}}
  end
end
