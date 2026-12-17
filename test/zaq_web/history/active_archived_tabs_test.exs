defmodule ZaqWeb.History.ActiveArchivedTabsTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ZaqWeb.History.ActiveArchivedTabs

  test "active history selects Active and keeps both tabs navigable" do
    html = render_component(&ActiveArchivedTabs.active_archived_tabs/1, live_action: :index)
    dom = LazyHTML.from_fragment(html)

    assert_tab(dom, "/bo/history", "Active", "shadow-sm", "text-black/40")
    assert_tab(dom, "/bo/history/archived", "Archived", "text-black/40", "shadow-sm")

    assert Enum.map(LazyHTML.query(dom, "a"), &(LazyHTML.text(&1) |> String.trim())) ==
             ["Active", "Archived"]
  end

  test "archived history selects Archived and keeps both tabs navigable" do
    html = render_component(&ActiveArchivedTabs.active_archived_tabs/1, live_action: :archived)
    dom = LazyHTML.from_fragment(html)

    assert_tab(dom, "/bo/history", "Active", "text-black/40", "shadow-sm")
    assert_tab(dom, "/bo/history/archived", "Archived", "shadow-sm", "text-black/40")

    assert Enum.map(LazyHTML.query(dom, "a"), &(LazyHTML.text(&1) |> String.trim())) ==
             ["Active", "Archived"]
  end

  defp assert_tab(dom, href, label, expected_class, absent_class) do
    anchor = LazyHTML.query(dom, "a[href='#{href}']")

    assert Enum.count(anchor) == 1
    anchor = anchor |> Enum.to_list() |> hd()
    assert anchor |> LazyHTML.text() |> String.trim() == label
    assert LazyHTML.attribute(anchor, "data-phx-link") == ["redirect"]

    classes = anchor |> LazyHTML.attribute("class") |> hd() |> String.split()
    assert expected_class in classes
    refute absent_class in classes
  end
end
