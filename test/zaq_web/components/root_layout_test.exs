defmodule ZaqWeb.RootLayoutTest do
  use ZaqWeb.ConnCase, async: true

  import Zaq.AccountsFixtures

  test "declares icon links so web app installers can find the app icon", %{conn: conn} do
    user_fixture(%{username: "root_layout_non_bootstrap"})

    html =
      conn
      |> get(~p"/bo/login")
      |> html_response(200)
      |> LazyHTML.from_document()

    assert html |> LazyHTML.query(~s(head link[rel="icon"])) |> LazyHTML.attribute("href") ==
             ["/favicon.ico"]

    assert html
           |> LazyHTML.query(~s(head link[rel="apple-touch-icon"]))
           |> LazyHTML.attribute("href") == ["/images/zaq.png"]
  end
end
