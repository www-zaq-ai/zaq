defmodule ZaqWeb.Live.BO.System.SystemConfig.GlobalTabTest do
  use ZaqWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias ZaqWeb.Live.BO.System.SystemConfig.GlobalTab

  test "global preferences retain the base URL form and disabled language options" do
    html =
      render_component(&GlobalTab.panel/1,
        global_base_url: "",
        global_language: "en",
        global_timezone: nil,
        detected_timezone: nil
      )

    assert html =~ "Global"
    assert html =~ "Global Base URL"
    assert html =~ ~s(id="global-base-url-input")
    assert html =~ ~s(phx-submit="save_global_base_url")
    document = LazyHTML.from_fragment(html)

    assert LazyHTML.attribute(
             LazyHTML.query(document, "#global-language-select li[data-select-value='fr']"),
             "data-select-disabled"
           ) == ["true"]

    assert Enum.empty?(LazyHTML.query(document, "select, input[data-select-search]"))
  end

  test "panel renders the configured global base URL" do
    html =
      render_component(&GlobalTab.panel/1,
        global_base_url: "https://zaq.example",
        global_language: "en",
        global_timezone: nil,
        detected_timezone: nil
      )

    assert html =~ ~s(value="https://zaq.example")
  end

  test "timezone uses saved value before browser detection and retains its hook" do
    for {saved, detected, expected} <- [
          {"GMT+03:00", "GMT+01:00", "GMT+03:00"},
          {nil, "GMT+01:00", "GMT+01:00"},
          {nil, nil, ""}
        ] do
      html =
        render_component(&GlobalTab.panel/1,
          global_base_url: "",
          global_language: "en",
          global_timezone: saved,
          detected_timezone: detected
        )

      document = LazyHTML.from_fragment(html)

      assert LazyHTML.attribute(
               LazyHTML.query(document, "#global-timezone-select input[name='timezone']"),
               "value"
             ) == [expected]

      assert LazyHTML.attribute(LazyHTML.query(document, "#global-timezone-section"), "phx-hook") ==
               ["DetectTimezone"]

      assert LazyHTML.text(
               LazyHTML.query(document, "#global-timezone-select [data-select-label]")
             ) =~ if(expected == "", do: "—", else: expected)
    end
  end
end
