defmodule ZaqWeb.Components.BOModalTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Phoenix.Component
  import Phoenix.LiveViewTest
  import ZaqWeb.Components.DesignSystem.Button

  alias ZaqWeb.Components.BOModal

  test "renders confirm dialog with expected events and labels" do
    html =
      render_component(&BOModal.confirm_dialog/1,
        id: "confirm-delete-modal",
        title: "Confirm Delete",
        message: "Delete this item?",
        cancel_event: "cancel_delete",
        confirm_event: "delete",
        confirm_button_id: "delete-item-button"
      )

    assert html =~ "confirm-delete-modal"
    assert html =~ "phx-window-keydown=\"cancel_delete\""
    assert html =~ "phx-click=\"cancel_delete\""
    assert html =~ "phx-click=\"delete\""
    assert html =~ "delete-item-button"
    assert html =~ "Confirm Delete"
    assert html =~ "Delete this item?"
  end

  test "renders modal_shell with default width and overlay cancel event" do
    html =
      render_component(fn assigns ->
        ~H"""
        <BOModal.modal_shell id="generic-modal" cancel_event="close_modal">
          <p>Inner content</p>
        </BOModal.modal_shell>
        """
      end)

    assert html =~ "generic-modal"
    assert html =~ "phx-window-keydown=\"close_modal\""
    assert html =~ "phx-key=\"Escape\""
    assert html =~ "phx-click=\"close_modal\""
    assert html =~ "zaq-modal--width-sm"
    assert html =~ "zaq-bo-modal-overlay"
    assert html =~ "zaq-bo-modal-backdrop"
    assert html =~ "zaq-modal"
    assert html =~ "Inner content"
  end

  test "renders modal_shell with shared header when title is set" do
    html =
      render_component(fn assigns ->
        ~H"""
        <BOModal.modal_shell
          id="titled-modal"
          cancel_event="close_modal"
          title="Add tools"
          max_width_class="zaq-modal--width-lg"
        >
          <p>Picker body</p>
        </BOModal.modal_shell>
        """
      end)

    assert html =~ "titled-modal"
    assert html =~ "zaq-modal-header"
    assert html =~ "zaq-modal-body"
    assert html =~ "Add tools"
    assert html =~ ~s(id="titled-modal-title")
    assert html =~ "Picker body"
    assert html =~ "zaq-modal--form"
    assert html =~ "hero-x-mark"
  end

  test "modal_shell supports an explicit title id and header actions slot" do
    html =
      render_component(fn assigns ->
        ~H"""
        <BOModal.modal_shell
          id="picker-modal"
          cancel_event="close_picker"
          title="Choose source"
          title_id="picker-heading"
        >
          <p id="picker-content">Choose a source.</p>
          <:header_actions>
            <button id="refresh-picker" type="button" phx-click="refresh_picker">Refresh</button>
          </:header_actions>
        </BOModal.modal_shell>
        """
      end)

    dom = LazyHTML.from_fragment(html)

    [title] =
      Enum.to_list(LazyHTML.query(dom, "#picker-modal .zaq-modal-header h3#picker-heading"))

    assert String.trim(LazyHTML.text(title)) == "Choose source"
    assert Enum.empty?(LazyHTML.query(dom, "#picker-modal-title"))

    actions = LazyHTML.query(dom, "#picker-modal .zaq-modal-header-actions")
    [refresh] = Enum.to_list(LazyHTML.query(actions, "#refresh-picker"))
    assert LazyHTML.text(refresh) == "Refresh"
    assert LazyHTML.attribute(refresh, "phx-click") == ["refresh_picker"]
    [close] = Enum.to_list(LazyHTML.query(actions, ~s(button[aria-label="Close dialog"])))
    assert LazyHTML.attribute(close, "phx-click") == ["close_picker"]

    body = LazyHTML.query(dom, "#picker-modal .zaq-modal-body")
    assert Enum.count(LazyHTML.query(body, "#picker-content")) == 1
    assert Enum.empty?(LazyHTML.query(body, "#refresh-picker"))
  end

  test "modal_shell retains a custom flush panel base class when titled" do
    dom =
      render_titled_modal("flush-picker", "zaq-modal zaq-modal--flush")
      |> LazyHTML.from_fragment()

    panel = LazyHTML.query(dom, "#flush-picker > .zaq-modal")
    classes = panel |> LazyHTML.attribute("class") |> hd() |> String.split()

    assert "zaq-modal" in classes
    assert "zaq-modal--flush" in classes
    assert "zaq-modal--form" in classes
    assert "zaq-modal--width-sm" in classes
    assert Enum.count(classes, &(&1 == "zaq-modal--form")) == 1
  end

  property "titled modal_shell preserves custom classes with exactly one form token" do
    check all(suffix <- string(?a..?z, min_length: 1, max_length: 12), max_runs: 20) do
      custom_class = "modal-custom-" <> suffix

      for panel_base_class <- [
            "zaq-modal #{custom_class}",
            "zaq-modal zaq-modal--form #{custom_class}"
          ] do
        dom =
          render_titled_modal("property-picker", panel_base_class)
          |> LazyHTML.from_fragment()

        panel = LazyHTML.query(dom, "#property-picker > .zaq-modal")
        classes = panel |> LazyHTML.attribute("class") |> hd() |> String.split()

        assert custom_class in classes
        assert Enum.count(classes, &(&1 == "zaq-modal--form")) == 1
      end
    end
  end

  defp render_titled_modal(id, panel_base_class) do
    render_component(fn assigns ->
      assigns =
        assign(assigns, :modal_id, id)
        |> assign(:panel_base_class, panel_base_class)

      ~H"""
      <BOModal.modal_shell
        id={@modal_id}
        cancel_event="close_picker"
        title="Choose source"
        panel_base_class={@panel_base_class}
      >
        <p>Picker body</p>
      </BOModal.modal_shell>
      """
    end)
  end

  test "renders form_dialog with actions slot and close button" do
    html =
      render_component(fn assigns ->
        ~H"""
        <BOModal.form_dialog
          id="form-modal"
          cancel_event="cancel_form"
          title="Edit Config"
          body_class="custom-body"
        >
          <div>Form body</div>
          <:actions>
            <.button variant={:secondary} phx-click="cancel_form">Cancel</.button>
            <.button variant={:primary} type="submit">Save</.button>
          </:actions>
        </BOModal.form_dialog>
        """
      end)

    assert html =~ "form-modal"
    assert html =~ "Edit Config"
    assert html =~ "cancel_form"
    assert html =~ ~s(role="dialog")
    assert html =~ ~s(aria-modal="true")
    assert html =~ ~s(aria-labelledby="form-modal-title")
    assert html =~ ~s(id="form-modal-title")
    assert html =~ "aria-label=\"Close dialog\""
    assert html =~ "zaq-modal--form"
    assert html =~ "zaq-modal-header"
    assert html =~ "zaq-btn-icon"
    assert html =~ "hero-x-mark"
    assert html =~ "custom-body"
    assert html =~ "Form body"
    assert html =~ "Save"
    assert html =~ "zaq-btn-primary"
    assert html =~ "zaq-btn-secondary"
  end

  test "form_dialog omits actions container when no actions slot is provided" do
    html =
      render_component(fn assigns ->
        ~H"""
        <BOModal.form_dialog cancel_event="cancel_modal" title="No Actions">
          <div>Body only</div>
        </BOModal.form_dialog>
        """
      end)

    assert html =~ "Body only"
    refute html =~ "zaq-modal-form-footer"
    assert html =~ ~s(role="dialog")
    assert html =~ ~s(aria-modal="true")
    assert html =~ ~s(aria-label="No Actions")
  end

  test "iframe_dialog renders iframe and close controls" do
    html =
      render_component(&BOModal.iframe_dialog/1,
        id: "iframe-modal",
        cancel_event: "close_iframe",
        title: "OAuth2 Grant",
        src: "https://example.test/auth",
        height_class: "h-[60vh]"
      )

    assert html =~ "iframe-modal"
    assert html =~ "OAuth2 Grant"
    assert html =~ "src=\"https://example.test/auth\""
    assert html =~ "h-[60vh]"
    assert html =~ "phx-click=\"close_iframe\""
  end
end
