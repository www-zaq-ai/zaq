defmodule Zaq.System.PublicConfigActionsTest do
  use Zaq.DataCase, async: true

  alias Zaq.Agent.Tools.ActionContract
  alias Zaq.System, as: Settings
  alias Zaq.System.Actions.{ReadPublicConfig, WritePublicConfig}
  alias Zaq.System.OutboundHttpPolicy

  @extension %{extension: true, event_opts: [confidential: true]}

  test "reads effective defaults and distinguishes false from a missing value" do
    assert {:ok, %{value: false}} = read("outbound_http_enabled")
    assert {:ok, %{value: []}} = read("custom_authorization_schemes")

    assert {:ok, %{value: OutboundHttpPolicy.safe_methods()}} ==
             read("outbound_http_allowed_methods")
  end

  test "each write changes only the selected policy setting" do
    assert {:ok, _} = Settings.set_config("outbound_http.blacklisted_hosts", ~s(["blocked.test"]))
    original = Settings.get_outbound_http_policy()

    assert {:ok, %{value: true}} = write("outbound_http_enabled", true)
    assert {:ok, %{value: true}} = read("outbound_http_enabled")
    assert Settings.get_outbound_http_policy() == %{original | enabled: true}

    assert {:ok, %{value: ["GatewayEnrollment"]}} =
             write("custom_authorization_schemes", ["GatewayEnrollment"])

    assert {:ok, %{value: ["GET", "POST"]}} =
             write("outbound_http_allowed_methods", ["get", " POST ", "GET"])

    assert {:ok, %{value: false}} = write("outbound_http_enabled", false)

    assert Settings.get_outbound_http_policy() == %{
             original
             | custom_authorization_schemes: ["GatewayEnrollment"],
               allowed_methods: ["GET", "POST"]
           }
  end

  test "rejects private keys, writes to boot configuration, and values of the wrong type" do
    original = Settings.get_outbound_http_policy()

    assert {:ok, %{error: :unknown_config_key}} = read("outbound_http.blacklisted_hosts")

    assert {:ok, %{error: :unknown_config_key}} =
             write("system.extension.gateway_state.private", "value")

    assert {:ok, %{error: :read_only}} = write("user_portal_base_url", "https://example.test")
    assert {:ok, %{error: :invalid_configuration}} = write("outbound_http_enabled", "true")
    assert {:ok, %{error: :invalid_configuration}} = write("custom_authorization_schemes", true)
    assert {:ok, %{error: :invalid_configuration}} = write("outbound_http_allowed_methods", [])
    assert Settings.get_outbound_http_policy() == original
  end

  test "writes require trusted Extension context on a confidential execution" do
    params = %{key: "outbound_http_enabled", value: true}

    for context <- [%{}, %{extension: true}, %{event_opts: [confidential: true]}] do
      assert {:error, _} = ActionContract.execute(WritePublicConfig, params, context)
    end

    assert {:ok, %{value: false}} = read("outbound_http_enabled")
  end

  defp read(key), do: ActionContract.execute(ReadPublicConfig, %{key: key})

  defp write(key, value),
    do: ActionContract.execute(WritePublicConfig, %{key: key, value: value}, @extension)
end
