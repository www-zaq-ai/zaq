defmodule ZaqWeb.RootLayoutTest do
  use ZaqWeb.ConnCase, async: true

  test "declares icon links so web app installers can find the app icon", %{conn: conn} do
    body = conn |> get(~p"/bo/login") |> html_response(200)

    assert body =~ ~s(<link rel="icon" href="/favicon.ico" />)
    assert body =~ ~s(<link rel="apple-touch-icon" href="/images/zaq.png" />)
  end
end
