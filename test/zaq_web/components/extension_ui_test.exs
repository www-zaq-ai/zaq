defmodule ZaqWeb.Components.ExtensionUITest do
  use ZaqWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Zaq.AccountsFixtures

  alias Zaq.Accounts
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

  @tag :ui_interactions_fixture
  test "submits protected text and a bounded file through their own controls", %{conn: conn} do
    server = start_gateway(Renderer.offers(), :interactions)
    user = super_admin_fixture(%{must_change_password: false})
    mounts = [%{id: "checkpoint", request: page(@inventory, "interactions")}]

    {:ok, view, _html} = render_surface(conn, server, user, mounts)
    render_async(view, 2_000)

    form_id = "#checkpoint-main-node-2"
    password = "#{form_id} input[type=password]"
    marker = "synthetic-þ-checkpoint"
    assert has_element?(view, "#{form_id}[phx-auto-recover=ignore]")
    assert has_element?(view, "#{password}[name='protected_secret[3]']")
    assert has_element?(view, "#{password}[id$='-value-0']")
    refute has_element?(view, "#{password}[value]:not([value=''])")

    view
    |> form(form_id, %{fields: %{"4" => "false"}, protected_secret: %{"3" => marker}})
    |> put_submitter("#{form_id} button[type=submit]")
    |> render_submit()

    refute render_async(view, 2_000) =~ marker
    assert has_element?(view, "#checkpoint [role=status]", "Changes applied.")
    assert has_element?(view, "#{form_id} button[type=submit][disabled]")
    assert has_element?(view, "#{password}[id$='-value-1']")
    refute has_element?(view, "#{password}[value]:not([value=''])")

    upload_form = "#checkpoint-main-node-6"

    invalid =
      file_input(view, upload_form, "checkpoint-main-node-7", [
        %{name: "probe.txt", content: "x", type: "application/octet-stream"}
      ])

    assert {:error, _} = render_upload(invalid, "probe.txt")

    assert has_element?(
             view,
             "#{upload_form} [role=alert]",
             "Choose a file with the requested extension."
           )

    view |> element("#{upload_form} button", "Remove file") |> render_click()
    refute has_element?(view, "#{upload_form}", "probe.txt")

    upload =
      file_input(view, upload_form, "checkpoint-main-node-7", [
        %{name: "probe.zaqlic", content: <<0, 255>>, type: "application/octet-stream"}
      ])

    assert render_upload(upload, "probe.zaqlic") =~ "probe.zaqlic"
    refute has_element?(view, "#{upload_form} button[type=submit][disabled]")

    view
    |> form(upload_form)
    |> put_submitter("#{upload_form} button[type=submit]")
    |> render_submit()

    render_async(view, 2_000)

    assert has_element?(view, "#{upload_form} button[type=submit][disabled]")
    refute render(view) =~ "probe.zaqlic"
  end

  @tag :ui_interactions_fixture
  test "confirmation requires a fresh gesture and receipt items remain distinct", %{conn: conn} do
    server = start_gateway(Renderer.offers(), :interactions)
    user = super_admin_fixture(%{must_change_password: false})
    mounts = [%{id: "checkpoint", request: page(@inventory, "interactions")}]

    {:ok, view, _html} = render_surface(conn, server, user, mounts)
    render_async(view, 2_000)
    view |> element("#checkpoint button", "confirm") |> render_click()
    render_async(view, 2_000)
    assert has_element?(view, "#checkpoint [role=alertdialog]", "Continue?")
    view |> element("#checkpoint [role=alertdialog] button", "Cancel") |> render_click()
    render_async(view, 2_000)
    refute has_element?(view, "#checkpoint [role=alertdialog]")
    refute has_element?(view, "#checkpoint [role=status]", "Changes applied.")

    {:ok, view, _html} = render_surface(conn, server, user, mounts)
    render_async(view, 2_000)
    view |> element("#checkpoint button", "confirm") |> render_click()
    render_async(view, 2_000)
    view |> element("#checkpoint [role=alertdialog] button", "Confirm") |> render_click()
    render_async(view, 2_000)
    assert has_element?(view, "#checkpoint [role=status]", "Changes applied.")

    view |> element("#checkpoint button", "fetch-blocked") |> render_click()
    render_async(view, 2_000)
    assert has_element?(view, "#checkpoint ol li", "Item 1: Staged")
    assert has_element?(view, "#checkpoint ol li", "Item 2: Blocked")

    view |> element("#checkpoint button", "fetch-unknown") |> render_click()
    render_async(view, 2_000)
    assert has_element?(view, "#checkpoint ol li", "Item 1: Staged")
    assert has_element?(view, "#checkpoint ol li", "Item 2: Outcome unknown")
  end

  @tag :ui_interactions_fixture
  test "invalidation preserves a pending receipt and authorization loss withholds it", %{
    conn: conn
  } do
    {server, gateway} = start_peer(Renderer.offers(), :interactions)
    user = super_admin_fixture(%{must_change_password: false})
    mounts = [%{id: "checkpoint", request: page(@inventory, "interactions")}]

    {:ok, view, _html} = render_surface(conn, server, user, mounts)
    render_async(view, 2_000)
    assert {:ok, {generation, revision}, _catalog} = Extension.ui_catalog(server: server)

    view |> element("#checkpoint button", "pending") |> render_click()
    await_gateway(gateway, "UI interactions pending")
    assert Rust.invalidate_catalog(gateway)

    wait_for_catalog(server, 250, fn {current_generation, current_revision} ->
      current_generation == generation and current_revision > revision
    end)

    assert Rust.release_interaction(gateway)
    await_gateway(gateway, "UI interactions released: true")
    render_async(view, 2_000)

    assert has_element?(view, "#checkpoint ol li", "Item 1: Applied")
    assert has_element?(view, "#checkpoint button", "pending")

    view |> element("#checkpoint button", "pending") |> render_click()
    await_gateway(gateway, "UI interactions pending")
    staff = staff_fixture()
    assert {:ok, _} = Accounts.update_user(user, %{role_id: staff.role_id})
    assert Rust.release_interaction(gateway)
    await_gateway(gateway, "UI interactions released: true")
    render_async(view, 2_000)

    refute has_element?(view, "#checkpoint [role=status]", "Changes applied.")
    refute has_element?(view, "#checkpoint button", "pending")
  end

  defp render_surface(conn, server, user, mounts) do
    live_isolated(conn, Surface,
      session: %{"assigns" => %{server: server, current_user: user, mounts: mounts}}
    )
  end

  defp start_gateway(offers, checkpoint \\ :inventory) do
    {server, _gateway} = start_peer(offers, checkpoint)
    server
  end

  defp start_peer(offers, checkpoint) do
    root = Path.join(System.tmp_dir!(), "znb-#{System.unique_integer([:positive])}")
    {fixture, test} = fixture(checkpoint)

    gateway =
      Rust.start!(root,
        binary: System.fetch_env!(fixture),
        args: ["--ignored", "--exact", test, "--nocapture"],
        notify: self()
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
      editable_slots: ["system-config.tabs"],
      file_extensions: [".zaqlic"]
    ]

    server =
      start_supervised!(
        {Extension, name: nil, settings: [shared_root: root], ui_catalog: {discover, placement}},
        id: root
      )

    wait_for_catalog(server, 250, fn _context -> true end)
    {server, gateway}
  end

  defp fixture(:inventory), do: {"GATEWAY_UI_INVENTORY_FIXTURE", "zaq_ui_inventory_fixture"}

  defp fixture(:interactions) do
    {"GATEWAY_UI_INTERACTIONS_FIXTURE",
     "ui_tests::scoped_tests::checkpoint::zaq_ui_interactions_fixture"}
  end

  defp wait_for_catalog(_server, 0, _ready?), do: flunk("Gateway did not install its catalog")

  defp wait_for_catalog(server, attempts, ready?) do
    with {:ok, context, _catalog} <- Extension.ui_catalog(server: server),
         true <- ready?.(context) do
      :ok
    else
      _error ->
        Process.sleep(20)
        wait_for_catalog(server, attempts - 1, ready?)
    end
  end

  defp await_gateway(gateway, marker, previous \\ "") do
    receive do
      {:gateway_binary_output, ^gateway, output} ->
        output = previous <> output
        if not String.contains?(output, marker), do: await_gateway(gateway, marker, output)
    after
      2_000 -> flunk("Gateway did not report #{marker}")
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
