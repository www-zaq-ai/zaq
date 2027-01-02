defmodule ZaqWeb.Components.ExtensionUI.Placements do
  @moduledoc """
  Projects authorized catalog declarations into local navigation. Page and
  contribution access are independently checked by the Engine at render time.
  """

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{UiDiscover, UiTarget, UiVersionedKey}
  alias ZaqWeb.Components.ExtensionUI.PageRoute

  @configuration_slot "system-config.tabs"
  @drawer_slot "addons.drawer"
  @static_slots ~w(addons.intro.actions addons.content dashboard.addons)
  @editable_slots ["addons.intro.actions", "addons.content", @configuration_slot]
  @menu_sections %{
    "ai" => "section-ai",
    "communication" => "section-communication",
    "data" => "section-data",
    "system" => "section-extensions"
  }

  @doc "Lists the existing sidebar categories that accept extension menu entries."
  def menu_section_keys, do: @menu_sections |> Map.keys() |> Enum.sort()

  @doc "Resolves a menu category key to its existing section ID."
  def menu_section_id(key), do: Map.get(@menu_sections, key)

  @doc "Builds the placement and renderer offers supplied by the Back Office host."
  def discovery(renderer_offers) do
    slots = @static_slots ++ [@drawer_slot, @configuration_slot]

    discover = %UiDiscover{
      slots: Enum.map(slots, &%UiVersionedKey{key: &1, version: 1}),
      renderer_offers: renderer_offers
    }

    {discover,
     [
       static_slots: @static_slots,
       sections: ["system"],
       icons: ["settings"],
       drawer_slots: [@drawer_slot],
       editable_slots: @editable_slots,
       file_extensions: [".zaqlic"]
     ]}
  end

  @doc "Returns extension sidebar entries for the host's System section."
  def menu(catalog) do
    catalog.declarations
    |> Enum.flat_map(&menu_entry(&1, catalog.declarations))
    |> Enum.sort_by(&{String.downcase(&1.label), &1.href, &1.id})
    |> Enum.uniq_by(& &1.href)
  end

  @doc "Finds the single contribution for a host's provider and slot."
  def contribution(catalog, provider, slot) do
    targets =
      for {{^provider, :DECLARATION_ROLE_CONTRIBUTION, id}, %{slot: %{key: ^slot}}} <-
            catalog.declarations do
        %UiTarget{provider_id: provider, destination: {:contribution_id, id}}
      end

    case targets do
      [target] -> {:ok, %{surface: {:slot, slot}, target: target}}
      _missing_or_ambiguous -> :error
    end
  end

  @doc "Lists unambiguous configuration tabs and their same-provider contributions."
  def configuration_tabs(catalog) do
    catalog.declarations
    |> Enum.flat_map(&configuration_tab/1)
    |> Enum.group_by(& &1.id)
    |> Enum.flat_map(fn
      {_id, [tab]} -> [tab]
      {_id, _ambiguous} -> []
    end)
    |> Enum.sort_by(&{String.downcase(&1.label), &1.id})
  end

  defp configuration_tab({{provider, :DECLARATION_ROLE_CONFIG_TAB, id}, declaration}) do
    tab_id = "ext.#{provider}.#{id}"

    if Regex.match?(~r/\Aext\.[a-zA-Z0-9._-]+\z/, tab_id) do
      [
        %{
          id: tab_id,
          label: declaration.label,
          request: %{
            surface: {:slot, @configuration_slot},
            target: %UiTarget{
              provider_id: provider,
              destination: {:contribution_id, declaration.contribution_id}
            }
          }
        }
      ]
    else
      []
    end
  end

  defp configuration_tab(_declaration), do: []

  defp menu_entry({{provider, :DECLARATION_ROLE_MENU, id}, declaration}, declarations) do
    target = %UiTarget{provider_id: provider, destination: {:page_id, declaration.page_id}}

    with true <- declaration.section_key in [nil, "system"],
         true <- declaration.icon_key in [nil, "settings"],
         {:ok, page} <-
           Map.fetch(declarations, {provider, :DECLARATION_ROLE_PAGE, declaration.page_id}),
         false <- Enum.any?(page.parameters, &(&1.required == true)),
         {:ok, href} <- PageRoute.path(target) do
      [%{id: id, href: href, label: declaration.label, icon: "system"}]
    else
      _unavailable -> []
    end
  end

  defp menu_entry(_entry, _declarations), do: []
end
