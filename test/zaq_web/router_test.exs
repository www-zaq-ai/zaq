defmodule ZaqWeb.RouterTest do
  use ZaqWeb.ConnCase

  import Phoenix.LiveViewTest
  import Zaq.AccountsFixtures
  import Mox

  alias Zaq.Accounts

  setup %{conn: conn} do
    stub(Zaq.NodeRouterMock, :find_node, fn _supervisor -> :channels@localhost end)

    user = user_fixture(%{email: "router-admin@example.com", username: "router_admin"})
    {:ok, user} = Accounts.change_password(user, %{password: "StrongPass1!"})
    authed_conn = init_test_session(conn, %{user_id: user.id})
    %{conn: conn, authed_conn: authed_conn}
  end

  test "legacy BO routes are removed" do
    for path <- ["/bo/knowledge-gap", "/bo/ontology", "/bo/licenses"] do
      assert :error = Phoenix.Router.route_info(ZaqWeb.Router, "GET", path, "localhost")
    end
  end

  test "channels data source provider live route mounts", %{authed_conn: conn} do
    assert {:ok, _view, html} = live(conn, ~p"/bo/channels/data_source/slack")
    assert html =~ "Channels"
  end

  test "studio route is wired", %{authed_conn: conn} do
    conn = get(conn, "/bo/studio")
    refute conn.status == 404
  end

  test "extension deep links require a BO session", %{conn: conn} do
    assert redirected_to(get(conn, "/bo/extensions/example.analytics/reports/0")) == "/bo/login"
  end

  test "extension deep links cannot bypass a required BO password change", %{conn: conn} do
    user = super_admin_fixture(%{must_change_password: true})
    conn = init_test_session(conn, %{user_id: user.id, bo_session_nonce: user.bo_session_nonce})

    assert redirected_to(get(conn, "/bo/extensions/example.analytics/reports/0")) ==
             "/bo/change-password"
  end

  test "an undeclared extension page does not disclose provider metadata", %{authed_conn: conn} do
    assert {:ok, _view, html} = live(conn, "/bo/extensions/example.analytics/reports/0")
    assert html =~ "This extension page is unavailable."
  end

  test "channels health route is wired", %{conn: conn} do
    conn = get(conn, "/channels/health")
    assert %{"status" => "ok"} = json_response(conn, 200)
  end

  test "bo routes return 404 when node has no :bo role", %{conn: conn} do
    previous = Application.get_env(:zaq, :roles)
    Application.put_env(:zaq, :roles, [:channels])
    on_exit(fn -> Application.put_env(:zaq, :roles, previous) end)

    conn = get(conn, "/bo/login")
    assert conn.status == 404
  end

  test "channels routes return 404 when node has no :channels role", %{conn: conn} do
    previous = Application.get_env(:zaq, :roles)
    Application.put_env(:zaq, :roles, [:bo])
    on_exit(fn -> Application.put_env(:zaq, :roles, previous) end)

    conn = get(conn, "/channels/health")
    assert conn.status == 404
  end
end
