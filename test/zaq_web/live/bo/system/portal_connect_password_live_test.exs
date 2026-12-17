defmodule ZaqWeb.Live.BO.System.PortalConnectPasswordLiveTest do
  use ZaqWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias ZaqWeb.Live.BO.System.PortalConnectPasswordLive

  test "keeps password requirements intact for a non-string password change", %{conn: conn} do
    {:ok, view, _html} = live_isolated(conn, PortalConnectPasswordLive)

    render_change(element(view, "#password"), %{"password" => "StrongPass1!"})
    assert has_element?(view, "#password-requirement-symbol.zaq-password-requirements__row--met")

    render_change(view, "validate_password", %{
      "password" => %{"unexpected" => "value"}
    })

    assert has_element?(view, "#password-requirement-symbol.zaq-password-requirements__row--met")
  end
end
