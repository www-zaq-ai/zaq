defmodule ZaqWeb.Live.BO.System.AddonsLiveTest do
  use ZaqWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Zaq.AccountsFixtures

  alias Zaq.Engine.Extension
  alias Zaq.Engine.Extension.Rpc.Gateway.V1.GatewayHello
  alias Zaq.ExtensionGateway

  @moduletag capture_log: true

  test "the add-ons introduction, feature examples and sales links are visible without license access",
       %{conn: conn} do
    user = user_fixture(%{must_change_password: false})
    conn = init_test_session(conn, %{user_id: user.id})

    {:ok, view, _html} = live(conn, ~p"/bo/addons")

    assert has_element?(view, "#addons-intro h2", "Unlock the full power of ZAQ")

    assert has_element?(
             view,
             "#request-addons[href='mailto:sales@zaq.ai?subject=Add-on%20Request&body=Company%20Name:%0AContact%20Name:%0ANumber%20of%20Users:%0A']",
             "Request Add-ons"
           )

    for {id, name} <- [
          {"ontology", "Ontology Management"},
          {"knowledge-gap", "Knowledge Gap Detection"},
          {"knowledge-update", "Knowledge Update"},
          {"document-update", "Document Update"}
        ] do
      assert has_element?(view, "#addon-example-#{id} h3", name)
    end

    assert has_element?(
             view,
             "#addons-contact-sales[href='mailto:sales@zaq.ai?subject=Add-on%20Request']",
             "Contact Sales"
           )

    refute has_element?(view, "#addons-extension-intro form")
  end

  test "a Gateway without UI support preserves navigation without showing license controls",
       %{conn: conn} do
    directory = Path.join(System.tmp_dir!(), "zl-#{System.unique_integer([:positive])}")
    settings = ExtensionGateway.certificates!(directory)

    hello = %GatewayHello{
      selected_version: 1,
      capabilities: ~w(health.v1),
      max_envelope_bytes: 262_144
    }

    gateway = ExtensionGateway.start!(directory, hello: {:hello, hello})
    runtime = start_supervised!({Extension, name: nil, settings: settings})
    previous_runtime = Application.fetch_env(:zaq, :extension_runtime)
    Application.put_env(:zaq, :extension_runtime, runtime)

    on_exit(fn ->
      case previous_runtime do
        {:ok, pid} -> Application.put_env(:zaq, :extension_runtime, pid)
        :error -> Application.delete_env(:zaq, :extension_runtime)
      end

      ExtensionGateway.stop(gateway)
      File.rm_rf!(directory)
    end)

    assert_receive {:gateway_request, ^gateway, _, _}, 2_000
    admin = super_admin_fixture(%{must_change_password: false})
    conn = init_test_session(conn, %{user_id: admin.id})
    {:ok, view, _html} = live(conn, ~p"/bo/addons")
    render_async(view)

    assert has_element?(
             view,
             "#header-settings-license-link[href='/bo/addons'][aria-current=page]",
             "Add-ons"
           )

    assert has_element?(view, "#addons-intro")
    refute has_element?(view, "#addons-extension-intro input[type=file]")
    refute has_element?(view, "#addons-extension-content table, #addons-extension-content button")
    refute has_element?(view, "#addons-gateway-connection")
    refute_receive {:gateway_ui_request, ^gateway, _, _}
  end
end
