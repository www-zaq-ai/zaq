defmodule ZaqWeb.Components.DesignSystem.FeedbackBannerTest do
  use ZaqWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias ZaqWeb.Components.DesignSystem.FeedbackBanner

  test "renders accessible success feedback with LiveView dismissal" do
    html =
      render_component(&FeedbackBanner.feedback_banner/1,
        kind: :info,
        message: "Credential saved."
      )

    assert html =~ ~s(id="flash-info")
    assert html =~ ~s(role="status")
    assert html =~ "zaq-success"
    assert html =~ "Credential saved."
    assert html =~ ~s(phx-click="lv:clear-flash")
    assert html =~ ~s(phx-value-key="info")
  end

  test "renders accessible error feedback and escapes message content" do
    html =
      render_component(&FeedbackBanner.feedback_banner/1,
        kind: :error,
        message: "Unable to save <credential>."
      )

    assert html =~ ~s(id="flash-error")
    assert html =~ ~s(role="alert")
    assert html =~ "zaq-danger"
    assert html =~ "Unable to save &lt;credential&gt;."
    refute html =~ "Unable to save <credential>."
  end

  test "adds the trusted user portal link after escaping the message" do
    html =
      render_component(&FeedbackBanner.feedback_banner/1,
        kind: :error,
        message: "Open the user portal for <Alice>."
      )

    assert html =~ ~s(target="_blank")
    assert html =~ ~s(rel="noopener noreferrer")
    assert html =~ ">user portal</a>"
    assert html =~ "&lt;Alice&gt;"
  end

  test "persistent prerequisite errors do not offer flash dismissal" do
    html =
      render_component(&FeedbackBanner.feedback_banner/1,
        kind: :error,
        message: "Global base URL is missing.",
        dismissible: false,
        auto_dismiss: false
      )

    assert html =~ ~s(role="alert")
    assert html =~ ~s(data-auto-dismiss-duration="0")
    refute html =~ ~s(phx-click="lv:clear-flash")
    refute html =~ ~s(aria-label="Dismiss")
  end

  test "renders a persistent warning banner" do
    html =
      render_component(&FeedbackBanner.feedback_banner/1,
        id: "key-warning",
        kind: :warning,
        message: "Store this key securely.",
        auto_dismiss: false,
        dismissible: false
      )

    assert html =~ ~s(id="key-warning")
    assert html =~ ~s(role="status")
    assert html =~ "zaq-warning"
    assert html =~ "Store this key securely."
    refute html =~ "data-flash-dismiss"
  end

  test "static iconless notes omit flash scrolling and dismissal" do
    html =
      render_component(&FeedbackBanner.feedback_banner/1,
        id: "storage-warning",
        kind: :warning,
        message: "RAM storage is cleared on restart.",
        note: true,
        show_icon: false,
        auto_dismiss: false,
        dismissible: false
      )

    assert html =~ ~s(id="storage-warning")
    assert html =~ ~s(role="note")
    assert html =~ "zaq-warning"
    assert html =~ "RAM storage is cleared on restart."
    refute html =~ "zaq-feedback-icon"
    refute html =~ "FlashAutoDismiss"
    refute html =~ "data-auto-dismiss-duration"
    refute html =~ "data-flash-dismiss"
  end
end
