defmodule ZaqWeb.Components.ExtensionUITest do
  use ZaqWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Zaq.AccountsFixtures

  alias Zaq.Engine.Extension
  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{UiDiscover, UiTarget, UiVersionedKey}
  alias Zaq.ExtensionGateway.Rust
  alias ZaqWeb.Components.ExtensionUI.{Host, Renderer}

  @inventory "checkpoint.inventory-b"

  defmodule Surface do
    use ZaqWeb, :live_view

    @impl true
    def mount(_params, session, socket) do
      socket = assign(socket, session["assigns"])
      {:ok, Host.watch_catalog(socket, Enum.map(socket.assigns.mounts, & &1.id))}
    end

    @impl true
    def render(assigns) do
      ~H"""
      <.live_component
        :for={mount <- @mounts}
        module={Host}
        id={mount.id}
        request={mount.request}
        current_user={@current_user}
        server={@server}
      />
      """
    end
  end

  @tag :ui_inventory_fixture
  test "renders actual Gateway regions, pagination, drawers and same-provider named links", %{
    conn: conn
  } do
    server = start_gateway(Renderer.offers())
    user = super_admin_fixture(%{must_change_password: false})

    mounts = [
      %{id: "inventory", request: slot("addons.content", "content")},
      %{id: "details", request: page(@inventory, "inventory")},
      %{id: "audit", request: page("checkpoint.audit-b", "inventory")}
    ]

    {:ok, view, _html} = render_surface(conn, server, user, mounts)
    render_async(view, 2_000)

    assert has_element?(view, "#inventory table th", "Item")
    assert has_element?(view, "#inventory tbody td button", "Review item 7")
    assert has_element?(view, "#audit", "Audit log")
    assert has_element?(view, "#details a", "Item 7")
    refute has_element?(view, "#details a[onclick]")

    view |> element("#inventory button", "Next page") |> render_click()
    render_async(view, 2_000)
    assert has_element?(view, "#inventory tbody td button", "Review item 8")

    view |> element("#inventory button", "Review item 8") |> render_click()
    render_async(view, 2_000)
    render_async(view, 2_000)
    assert has_element?(view, "#inventory [role=dialog]", "Read-only inventory review")
    refute has_element?(view, "#inventory [role=dialog] input")
    assert has_element?(view, "#inventory [data-return-focus-id='inventory-main-node-6']")
    view |> element("#inventory [role=dialog] button", "Close") |> render_click()
    render_async(view, 2_000)
    refute has_element?(view, "#inventory [role=dialog]")

    view |> element("#details button", "Edit settings") |> render_click()
    render_async(view, 2_000)
    render_async(view, 2_000)
    assert has_element?(view, "#details [role=dialog] input[type=checkbox]")
    refute has_element?(view, "#details [role=dialog] input[type=checkbox][checked]")

    view
    |> form("#details [role=dialog] form", fields: %{"3" => "false"})
    |> put_submitter("#details [role=dialog] button[type=submit]")
    |> render_submit()

    render_async(view, 2_000)
    assert has_element?(view, "#details [role=status]", "No changes were applied.")
    view |> element("#details button[aria-label='Close drawer']") |> render_click()

    view |> element("#details a", "Item 7") |> render_click()
    render_async(view, 2_000)
    assert has_element?(view, "#details h2", "Inventory item")
    assert has_element?(view, "#details-main-node-3", "7")
    refute has_element?(view, "#details a", "Item 7")
    assert has_element?(view, "#audit", "Audit log")
  end

  @tag :ui_inventory_fixture
  test "hosts the intro, Dashboard and configuration contributions on their declared surfaces", %{
    conn: conn
  } do
    server = start_gateway(Renderer.offers())
    user = super_admin_fixture(%{must_change_password: false})

    mounts = [
      %{id: "intro", request: slot("addons.intro.actions", "intro")},
      %{id: "dashboard", request: slot("dashboard.addons", "dashboard")},
      %{id: "settings", request: slot("system-config.tabs", "settings")}
    ]

    {:ok, view, _html} = render_surface(conn, server, user, mounts)
    render_async(view, 2_000)

    assert has_element?(view, "#settings input[type=checkbox]")
    assert has_element?(view, "#dashboard", "Inventory at a glance")

    view |> element("#intro button", "Open inventory") |> render_click()
    render_async(view, 2_000)
    render_async(view, 2_000)
    assert has_element?(view, "#intro a", "Item 7")

    view |> element("#dashboard button", "Review stock") |> render_click()
    render_async(view, 2_000)
    render_async(view, 2_000)
    assert has_element?(view, "#dashboard [role=dialog]", "Read-only inventory review")
    refute has_element?(view, "#dashboard [role=dialog] form")
    assert has_element?(view, "#settings input[type=checkbox]")
  end

  @tag :ui_inventory_fixture
  test "accordion requires the exact native offer and authorization", %{conn: conn} do
    user = super_admin_fixture(%{must_change_password: false})
    mounts = [%{id: "folded", request: page(@inventory, "folded")}]
    without_accordion = Enum.reject(Renderer.offers(), &(&1.key == "zaq.group.accordion"))

    for {offers, supported?} <- [{without_accordion, false}, {Renderer.offers(), true}] do
      server = start_gateway(offers)
      {:ok, view, _html} = render_surface(conn, server, user, mounts)
      render_async(view, 2_000)

      assert has_element?(view, "#folded details summary", "Inventory notes") == supported?

      assert has_element?(view, "#folded", "This view needs an unsupported component.") ==
               not supported?
    end

    {fixture_user, server} =
      {user_fixture(%{must_change_password: false}), start_gateway(Renderer.offers())}

    {:ok, view, _html} = render_surface(conn, server, fixture_user, mounts)
    render_async(view, 2_000)
    refute has_element?(view, "#folded details")
  end

  defp render_surface(conn, server, user, mounts) do
    live_isolated(conn, Surface,
      session: %{"assigns" => %{server: server, current_user: user, mounts: mounts}}
    )
  end

  defp start_gateway(offers) do
    root = Path.join(System.tmp_dir!(), "znb-#{System.unique_integer([:positive])}")

    gateway =
      Rust.start!(root,
        binary: System.fetch_env!("GATEWAY_UI_INVENTORY_FIXTURE"),
        args: ["--ignored", "--exact", "zaq_ui_inventory_fixture", "--nocapture"]
      )

    on_exit(fn ->
      Rust.stop(gateway)
      File.rm_rf!(root)
    end)

    slots =
      ~w(addons.intro.actions addons.content addons.drawer dashboard.addons system-config.tabs)

    discover = %UiDiscover{
      slots: for(key <- slots, do: %UiVersionedKey{key: key, version: 1}),
      renderer_offers: offers
    }

    placement = [
      sections: ["system"],
      icons: ["settings"],
      drawer_slots: ["addons.drawer"],
      editable_slots: ["system-config.tabs"]
    ]

    server =
      start_supervised!(
        {Extension, name: nil, settings: [shared_root: root], ui_catalog: {discover, placement}},
        id: root
      )

    wait_for_catalog(server, 250)
    server
  end

  defp wait_for_catalog(_server, 0), do: flunk("Gateway did not install its inventory catalog")

  defp wait_for_catalog(server, attempts) do
    case Extension.ui_catalog(server: server) do
      {:ok, _, _} ->
        :ok

      _ ->
        Process.sleep(20)
        wait_for_catalog(server, attempts - 1)
    end
  end

  defp page(provider, page_id) do
    %{surface: :page, target: %UiTarget{provider_id: provider, destination: {:page_id, page_id}}}
  end

  defp slot(key, contribution) do
    %{
      surface: {:slot, key},
      target: %UiTarget{provider_id: @inventory, destination: {:contribution_id, contribution}}
    }
  end
end
