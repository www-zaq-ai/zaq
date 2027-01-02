defmodule ZaqWeb.Components.DesignSystem.DisclosureDetailsTest do
  use ZaqWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias ZaqWeb.Components.DesignSystem.{Accordion, KeyValueList}
  alias ZaqWeb.Helpers.DateFormat

  test "disclosure uses a native, focusable summary with a stable ID" do
    html =
      render_component(&Accordion.accordion/1,
        id: "details",
        summary_id: "details-summary",
        label: "Delivery details",
        open: true,
        inner_block: [%{inner_block: fn _, _ -> "Queued" end}]
      )

    dom = LazyHTML.from_fragment(html)

    assert LazyHTML.text(LazyHTML.query(dom, "details#details[open] > summary#details-summary")) ==
             "Delivery details"

    assert LazyHTML.text(LazyHTML.query(dom, "details > div")) =~ "Queued"
    assert Enum.empty?(LazyHTML.query(dom, "[tabindex], [phx-click]"))
  end

  test "each layout keeps ordered terms and values including zero and false" do
    identifier = String.duplicate("id-", 48)
    time = ~N[2026-02-11 13:15:27]

    entries = [
      entry("Reference", identifier),
      entry("Attempts", 0),
      entry("Enabled", "false"),
      entry("Updated", DateFormat.format_datetime_seconds(time)),
      entry("Missing", DateFormat.format_datetime_seconds(nil))
    ]

    for variant <- [:inline, :stacked, :justified] do
      html =
        render_component(&KeyValueList.key_value_list/1,
          id: "metadata",
          variant: variant,
          entry: entries
        )

      dom = LazyHTML.from_fragment(html)

      assert Enum.map(LazyHTML.query(dom, "dl#metadata dt"), &text/1) ==
               ["Reference", "Attempts", "Enabled", "Updated", "Missing"]

      assert Enum.map(LazyHTML.query(dom, "dl#metadata dd"), &text/1) ==
               [identifier, "0", "false", "2026-02-11 13:15:27", "—"]
    end
  end

  defp entry(label, value), do: %{label: label, inner_block: fn _, _ -> value end}
  defp text(node), do: node |> LazyHTML.text() |> String.trim()
end
