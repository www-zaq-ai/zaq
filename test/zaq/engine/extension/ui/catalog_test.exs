defmodule Zaq.Engine.Extension.UI.CatalogTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    UiContent,
    UiDeclaration,
    UiDiscover,
    UiManifest,
    UiProvider
  }

  alias Zaq.Engine.Extension.UI.{Catalog, Content}
  alias Zaq.ExtensionGateway.UIVectors

  @invalid_declarations ~w(duplicate_declaration declaration_role_zero declaration_role_unknown
    missing_slot slot_unoffered_version menu_both_refs menu_requires_argument tab_wrong_slot
    tab_forbidden_icon parameter_wrong_role parameter_forbidden_flag duplicate_parameter)
  @invalid_targets ~w(duplicate_argument missing_argument unknown_argument argument_wrong_kind
    selection_in_target)
  @placement [
    sections: ["system"],
    icons: ["settings"],
    static_slots: ["addons.content", "dashboard.addons", "system-config.tabs"]
  ]

  setup_all do
    vectors =
      UIVectors.load(
        ~w(discover manifest discover_protected manifest_protected render_history render_record render_dashboard) ++
          @invalid_declarations ++ @invalid_targets
      )

    %{vectors: vectors}
  end

  test "resolves only typed public arguments to declared destinations of the same provider", %{
    vectors: vectors
  } do
    assert {:ok, catalog} =
             Catalog.validate(
               manifest(vectors, "manifest"),
               discover(vectors, "discover"),
               @placement
             )

    for name <- ~w(render_history render_record render_dashboard) do
      target = target(vectors, name)
      assert {:ok, _declaration} = Catalog.resolve(catalog, target.provider_id, target), name
      assert {:error, :invalid_target} = Catalog.resolve(catalog, "other.provider", target), name
    end

    for name <- @invalid_targets do
      assert {:error, :invalid_target} =
               Catalog.resolve(catalog, "example.inventory", target(vectors, name)),
             name
    end
  end

  test "rejects an invalid declaration before the catalog may be installed", %{vectors: vectors} do
    discover = discover(vectors, "discover")

    for name <- @invalid_declarations do
      assert {:error, :invalid_declaration} =
               Catalog.validate(manifest(vectors, name), discover, @placement),
             name
    end
  end

  test "retains permission metadata without using it to grant access", %{vectors: vectors} do
    assert {:ok, catalog} =
             Catalog.validate(
               manifest(vectors, "manifest_protected"),
               discover(vectors, "discover_protected"),
               @placement
             )

    assert [%{permission_keys: ["inventory.read"]}] = catalog.providers
  end

  test "allows dynamic drawer parameters but forbids required arguments on static mounts", %{
    vectors: vectors
  } do
    mount_drawer = Keyword.update!(@placement, :static_slots, &["addons.drawer" | &1])

    assert {:error, :invalid_declaration} =
             Catalog.validate(
               manifest(vectors, "manifest"),
               discover(vectors, "discover"),
               mount_drawer
             )
  end

  property "accepts only offered menu choices, each with an independent default" do
    offer = %UiDiscover{menu_section_keys: ~w(data system), menu_icon_keys: ~w(settings users)}

    check all(
            section <- member_of([nil, "data", "system", "ai", "Data", ""]),
            icon <- member_of([nil, "settings", "users", "history", "Users", ""])
          ) do
      result = Catalog.validate(menu_manifest(section, icon), offer, @placement)

      if section in [nil | offer.menu_section_keys] and icon in [nil | offer.menu_icon_keys] do
        assert {:ok, _catalog} = result
      else
        assert {:error, :invalid_declaration} = result
      end
    end
  end

  test "legacy discover does not admit new choices and view icons retain their own policy" do
    legacy_offer = %UiDiscover{}

    menu_offer = %UiDiscover{
      menu_section_keys: ~w(data system),
      menu_icon_keys: ~w(settings users)
    }

    assert {:ok, _catalog} =
             Catalog.validate(menu_manifest("system", "settings"), legacy_offer, @placement)

    assert {:error, :invalid_declaration} =
             Catalog.validate(menu_manifest("data", nil), legacy_offer, @placement)

    assert {:error, :invalid_declaration} =
             Catalog.validate(menu_manifest(nil, "users"), legacy_offer, @placement)

    assert {:ok, catalog} =
             Catalog.validate(menu_manifest("data", "users"), menu_offer, @placement)

    icon_content = %UiContent{label: "Customers", icon_key: "users"}
    assert {:error, :invalid_content} = Content.validate(icon_content, :icon, catalog.icon_keys)

    assert :ok =
             Content.validate(%{icon_content | icon_key: "settings"}, :icon, catalog.icon_keys)
  end

  defp menu_manifest(section_key, icon_key) do
    page = %UiDeclaration{id: "customers", role: :DECLARATION_ROLE_PAGE, title: "Customers"}

    menu = %UiDeclaration{
      id: "customers",
      role: :DECLARATION_ROLE_MENU,
      label: "Customers",
      page_id: page.id,
      section_key: section_key,
      icon_key: icon_key
    }

    %UiManifest{
      manifest_revision: "menu-offer",
      providers: [%UiProvider{provider_id: "example.customers", declarations: [page, menu]}]
    }
  end

  defp manifest(vectors, name) do
    assert %{payload: {:ui_reply, %{outcome: {:manifest, manifest}}}} = Map.fetch!(vectors, name)
    manifest
  end

  defp discover(vectors, name) do
    assert %{payload: {:ui_request, %{operation: {:discover, discover}}}} =
             Map.fetch!(vectors, name)

    discover
  end

  defp target(vectors, name) do
    assert %{payload: {:ui_request, %{operation: {:render, %{target: target}}}}} =
             Map.fetch!(vectors, name)

    target
  end
end
