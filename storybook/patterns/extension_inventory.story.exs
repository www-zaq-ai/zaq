defmodule Storybook.Patterns.ExtensionInventory do
  use PhoenixStorybook.Story, :example

  import ZaqWeb.Components.DesignSystem.Button
  import ZaqWeb.Components.DesignSystem.CardShell
  import ZaqWeb.Components.DesignSystem.Checkbox
  import ZaqWeb.Components.DesignSystem.FeedbackBanner
  import ZaqWeb.Components.DesignSystem.Link
  import ZaqWeb.Components.DesignSystem.Table
  import ZaqWeb.Components.Drawer

  @items %{
    7 => %{number: 7, name: "Item 7", stock: "Low stock"},
    8 => %{number: 8, name: "Item 8", stock: "In stock"}
  }

  def description do
    "Synthetic Gateway UI extension preview: inventory, paging, named detail links and drawer permissions."
  end

  def container, do: :div

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       item: @items[7],
       drawer: nil,
       drawer_item: nil,
       return_focus_id: nil,
       show_low_stock?: false,
       preview_saved?: false
     )}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="inventory-preview" class="zaq-sandbox p-6" style="contain: layout;">
      <style>
        #inventory-preview [data-drawer-panel] {
          max-inline-size: 100%;
        }
      </style>
      <div class="zaq-layout-stack">
        <header class="zaq-layout-stack-tight">
          <h1 class="zaq-text-h1">Inventory</h1>
          <p class="zaq-text-body-sm">
            Synthetic UI extension preview. Changes stay in this Storybook example.
          </p>
          <div>
            <.button
              id="inventory-edit-settings"
              variant={:secondary}
              phx-click="edit-settings"
              phx-value-origin="inventory-edit-settings"
            >
              Edit settings
            </.button>
          </div>
        </header>

        <.card_shell id="inventory-at-a-glance">
          <:header><h2 class="zaq-text-h2">Inventory at a glance</h2></:header>
          <p class="zaq-text-body">Two inventory items; one is low in stock.</p>
          <:footer>
            <.button
              id="inventory-review-summary"
              variant={:secondary}
              phx-click="review"
              phx-value-origin="inventory-review-summary"
            >
              Review stock
            </.button>
          </:footer>
        </.card_shell>

        <.card_shell id="inventory-content">
          <:header><h2 class="zaq-text-h2">Inventory items</h2></:header>
          <.table id="inventory-table">
            <:head>
              <.table_head_row>
                <.table_cell element={:th}>Item</.table_cell>
                <.table_cell element={:th}>Stock</.table_cell>
                <.table_cell element={:th}>Actions</.table_cell>
              </.table_head_row>
            </:head>
            <:body>
              <.table_row>
                <.table_cell>
                  <.nav_link destination="#inventory-item-detail" external>{@item.name}</.nav_link>
                </.table_cell>
                <.table_cell>{@item.stock}</.table_cell>
                <.table_cell>
                  <.button
                    id="inventory-review-item"
                    variant={:secondary}
                    phx-click="review"
                    phx-value-origin="inventory-review-item"
                  >
                    Review {@item.name}
                  </.button>
                </.table_cell>
              </.table_row>
            </:body>
          </.table>
          <:footer>
            <.button :if={@item.number == 7} id="inventory-next" variant={:secondary} phx-click="next">
              Next page
            </.button>
            <.button
              :if={@item.number == 8}
              id="inventory-previous"
              variant={:secondary}
              phx-click="previous"
            >
              Previous page
            </.button>
          </:footer>
        </.card_shell>

        <.card_shell id="inventory-item-detail">
          <:header><h2 class="zaq-text-h2">{@item.name} details</h2></:header>
          <p class="zaq-text-body">{@item.stock}</p>
        </.card_shell>

        <.card_shell id="inventory-settings">
          <details id="inventory-settings-disclosure" class="zaq-layout-stack-tight" phx-update="ignore">
            <summary class="zaq-text-h2 cursor-pointer">Inventory settings</summary>
            <.button
              id="inventory-edit-from-disclosure"
              variant={:secondary}
              phx-click="edit-settings"
              phx-value-origin="inventory-edit-from-disclosure"
            >
              Edit settings
            </.button>
          </details>
        </.card_shell>

        <.feedback_banner
          :if={@preview_saved?}
          id="inventory-preview-saved"
          kind={:info}
          auto_dismiss={false}
          dismissible={false}
          message={
            if @show_low_stock?,
              do: "Preview saved: show low-stock items.",
              else: "Preview saved: hide low-stock items."
          }
        />
      </div>

      <.form_drawer
        :if={@drawer == :review}
        id="inventory-review-drawer"
        is_open={true}
        on_close="close"
        return_focus_id={@return_focus_id}
        title="Read-only inventory review"
      >
        <p class="zaq-text-body">{@drawer_item.name} · {@drawer_item.stock}</p>
        <:actions><.button variant={:secondary} phx-click="close">Close</.button></:actions>
      </.form_drawer>

      <.form_drawer
        :if={@drawer == :edit}
        id="inventory-edit-drawer"
        is_open={true}
        on_close="close"
        return_focus_id={@return_focus_id}
        title="Edit inventory settings"
      >
        <.form for={%{}} as={:settings} id="inventory-preview-form" phx-submit="save">
          <.checkbox
            id="inventory-low-stock"
            name="settings[show_low_stock]"
            value={@show_low_stock?}
            label="Show low stock"
          />
        </.form>
        <:actions>
          <.button variant={:secondary} phx-click="close">Cancel</.button>
          <.button variant={:primary} type="submit" form="inventory-preview-form">
            Save preview
          </.button>
        </:actions>
      </.form_drawer>
    </div>
    """
  end

  @impl true
  def handle_event("next", _params, socket), do: {:noreply, assign(socket, :item, @items[8])}
  def handle_event("previous", _params, socket), do: {:noreply, assign(socket, :item, @items[7])}

  def handle_event("review", %{"origin" => "inventory-review-summary"}, socket) do
    {:noreply, open_drawer(socket, :review, "inventory-review-summary", @items[7])}
  end

  def handle_event("review", %{"origin" => "inventory-review-item"}, socket) do
    {:noreply, open_drawer(socket, :review, "inventory-review-item", socket.assigns.item)}
  end

  def handle_event("edit-settings", %{"origin" => origin}, socket)
      when origin in ["inventory-edit-settings", "inventory-edit-from-disclosure"] do
    {:noreply, open_drawer(socket, :edit, origin, nil)}
  end

  def handle_event(
        "save",
        %{"settings" => %{"show_low_stock" => value}},
        %{assigns: %{drawer: :edit}} = socket
      )
      when value in ["true", "false"] do
    {:noreply, assign(socket, drawer: nil, show_low_stock?: value == "true", preview_saved?: true)}
  end

  def handle_event("close", _params, socket), do: {:noreply, assign(socket, :drawer, nil)}
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp open_drawer(socket, drawer, opener, item) do
    assign(socket, drawer: drawer, return_focus_id: opener, drawer_item: item)
  end
end
