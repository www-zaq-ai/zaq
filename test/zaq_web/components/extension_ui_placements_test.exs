defmodule ZaqWeb.Components.ExtensionUIPlacementsTest do
  use ExUnit.Case, async: true

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    UiDeclaration,
    UiManifest,
    UiProvider,
    UiVersionedKey
  }

  alias Zaq.Engine.Extension.UI.Catalog
  alias ZaqWeb.Components.ExtensionUI.Placements

  test "menu category keys identify existing sidebar sections" do
    assert Placements.menu_section_keys() == ~w(ai communication data system)
    assert Placements.menu_section_id("ai") == "section-ai"
    assert Placements.menu_section_id("data") == "section-data"
    assert Placements.menu_section_id("communication") == "section-communication"
    assert Placements.menu_section_id("system") == "section-extensions"
    refute Placements.menu_section_id("dashboard")
    refute Placements.menu_section_id("Data")
  end

  test "sidebar ordering is deterministic across providers and duplicate destinations appear once" do
    catalog =
      catalog([
        provider("one", [page(), menu("b", "Zebra"), menu("a", "Antelope")]),
        provider("two", [page(), menu("a", "Albatross")])
      ])

    assert Enum.map(Placements.menu(catalog), &{&1.label, &1.href}) == [
             {"Albatross", "/bo/extensions/two/home"},
             {"Antelope", "/bo/extensions/one/home"}
           ]
  end

  test "configuration tabs do not resolve an ambiguous spelling to either provider" do
    catalog = catalog([provider("a.b", tabs("c")), provider("a", tabs("b.c"))])
    assert Placements.configuration_tabs(catalog) == []
  end

  defp catalog(providers) do
    {offers, placement} = Placements.discovery([])
    manifest = %UiManifest{manifest_revision: "placements", providers: providers}
    assert {:ok, catalog} = Catalog.validate(manifest, offers, placement)
    catalog
  end

  defp provider(id, declarations), do: %UiProvider{provider_id: id, declarations: declarations}

  defp page, do: %UiDeclaration{id: "home", role: :DECLARATION_ROLE_PAGE, title: "Home"}

  defp menu(id, label) do
    %UiDeclaration{id: id, role: :DECLARATION_ROLE_MENU, label: label, page_id: "home"}
  end

  defp tabs(id) do
    [
      %UiDeclaration{
        id: "settings",
        role: :DECLARATION_ROLE_CONTRIBUTION,
        slot: %UiVersionedKey{key: "system-config.tabs", version: 1}
      },
      %UiDeclaration{
        id: id,
        role: :DECLARATION_ROLE_CONFIG_TAB,
        label: "Settings",
        contribution_id: "settings"
      }
    ]
  end
end
