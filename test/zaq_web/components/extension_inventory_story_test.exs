defmodule ZaqWeb.Components.ExtensionInventoryStoryTest do
  use ZaqWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias Storybook.Patterns.ExtensionInventory

  test "the Storybook inventory pages locally and keeps the review drawer read-only", %{
    conn: conn
  } do
    {:ok, view, _html} = live_isolated(conn, ExtensionInventory)

    assert has_element?(view, "#inventory-table a[href='#inventory-item-detail']", "Item 7")
    view |> element("#inventory-next") |> render_click()
    assert has_element?(view, "#inventory-table a", "Item 8")

    view |> element("#inventory-review-item") |> render_click()

    assert has_element?(
             view,
             "#inventory-review-drawer [role='dialog']",
             "Read-only inventory review"
           )

    assert has_element?(view, "#inventory-review-drawer", "Item 8")
    refute has_element?(view, "#inventory-review-drawer input")

    view |> element("#inventory-review-drawer button", "Close") |> render_click()
    refute has_element?(view, "#inventory-review-drawer")
  end

  test "the editable preview persists a checked and then unchecked value locally", %{conn: conn} do
    {:ok, view, _html} = live_isolated(conn, ExtensionInventory)

    for {value, feedback} <- [{true, "show low-stock items"}, {false, "hide low-stock items"}] do
      view |> element("#inventory-edit-settings") |> render_click()

      assert has_element?(
               view,
               "#inventory-edit-drawer button[form='inventory-preview-form']",
               "Save preview"
             )

      view
      |> form("#inventory-preview-form", settings: %{show_low_stock: value})
      |> render_submit()

      assert has_element?(view, "#inventory-preview-saved", feedback)
      refute has_element?(view, "#inventory-edit-drawer")
    end
  end
end
