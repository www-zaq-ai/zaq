defmodule Zaq.Channels.ProviderCatalogTest do
  use ExUnit.Case, async: true

  alias Jido.Connect.Catalog
  alias Zaq.Channels.ProviderCatalog

  test "formatting selects the typed range operation rather than raw batch operations" do
    assert ProviderCatalog.connector_provider_for_capability("google_drive", :sheet_format_range) ==
             :google_sheets

    assert ProviderCatalog.capability_action_suffixes(:sheet_format_range) == [
             "google.sheets.range.format"
           ]

    tools = Catalog.tools(provider: :google_sheets, type: :action)
    assert Enum.any?(tools, &(&1.id == "google.sheets.range.format"))
    assert Enum.any?(tools, &(&1.id == "google.sheets.batch_update"))
    assert Enum.any?(tools, &(&1.id == "google.sheets.values.batch_update"))

    assert Enum.filter(
             tools,
             &String.ends_with?(
               &1.id,
               hd(ProviderCatalog.capability_action_suffixes(:sheet_format_range))
             )
           )
           |> Enum.map(& &1.id) == ["google.sheets.range.format"]
  end

  test "routes google_drive file and sheet capabilities to expected connector providers" do
    assert ProviderCatalog.connector_provider_for_capability("google_drive", :update_item) ==
             :google_drive

    assert ProviderCatalog.connector_provider_for_capability("google_drive", :sheet_update_values) ==
             :google_sheets

    assert ProviderCatalog.connector_provider_for_capability("google_drive", :sheet_inspect) ==
             :google_sheets

    assert ProviderCatalog.connector_provider_for_capability("google_drive", :sheet_add_tab) ==
             :google_sheets
  end

  test "returns capability suffixes for file and sheet operations" do
    assert "file.update" in ProviderCatalog.capability_action_suffixes(:update_item)
    assert ProviderCatalog.capability_action_suffixes(:watch_item) == ["file.watch"]
    assert ProviderCatalog.capability_action_suffixes(:create_item) == ["file.create"]
    assert "values.update" in ProviderCatalog.capability_action_suffixes(:sheet_update_values)
    assert ProviderCatalog.capability_action_suffixes(:sheet_get) == ["values.get"]
    assert ProviderCatalog.capability_action_suffixes(:sheet_inspect) == ["spreadsheet.get"]
    assert ProviderCatalog.capability_action_suffixes(:sheet_add_tab) == ["sheet.add"]
  end

  test "returns :unkown_provider for unknown provider strings" do
    assert ProviderCatalog.connector_provider_for_capability(
             "definitely_unknown_provider",
             :list_items
           ) ==
             :unkown_provider
  end
end
