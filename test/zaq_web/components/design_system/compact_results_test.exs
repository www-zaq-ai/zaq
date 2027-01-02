defmodule ZaqWeb.Components.DesignSystem.CompactResultsTest do
  use ZaqWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias ZaqWeb.Components.DesignSystem.{CompactSummary, OutcomeList}

  test "summary renders a long identifier, zero metrics and caller-owned status and actions" do
    identifier = String.duplicate("dispatch-", 14)

    html =
      render_component(&CompactSummary.compact_summary/1,
        id: "summary",
        title: "Active dispatch",
        identifier: identifier,
        icon: [%{inner_block: fn _, _ -> "Icon" end}],
        metric: [
          %{label: "Attempts", inner_block: fn _, _ -> 0 end},
          %{label: "Days left", tone: :warning, inner_block: fn _, _ -> 8 end}
        ],
        status: [%{inner_block: fn _, _ -> "Service reachable" end}],
        action: [%{inner_block: fn _, _ -> "View dispatches" end}]
      )

    dom = LazyHTML.from_fragment(html)
    assert LazyHTML.text(LazyHTML.query(dom, "#summary .break-all")) == identifier
    assert LazyHTML.text(LazyHTML.query(dom, "#summary dt")) =~ "Attempts"
    assert Enum.map(LazyHTML.query(dom, "#summary dd"), &text/1) == ["0", "8"]
    assert Enum.count(LazyHTML.query(dom, "#summary span[aria-hidden=true]")) == 1
    assert Enum.count(LazyHTML.query(dom, "#summary dd[style*=warning]")) == 1
    assert LazyHTML.text(LazyHTML.query(dom, "#summary")) =~ "Service reachable"
    assert LazyHTML.text(LazyHTML.query(dom, "#summary")) =~ "View dispatches"
  end

  test "outcomes stay in supplied order and use visible status badges" do
    html =
      render_component(&OutcomeList.outcome_list/1,
        id: "outcomes",
        outcomes: [
          %{identifier: "Result 1", status: "Applied", tone: :success},
          %{identifier: "Result 2", status: "Invalid", tone: :danger}
        ]
      )

    dom = LazyHTML.from_fragment(html)

    assert Enum.map(LazyHTML.query(dom, "#outcomes li .break-all"), &text/1) ==
             ["Result 1", "Result 2"]

    assert Enum.map(LazyHTML.query(dom, "#outcomes li > span:last-child"), &text/1) ==
             ["Applied", "Invalid"]

    assert Enum.count(LazyHTML.query(dom, "#outcomes[aria-live=polite]")) == 1
    assert render_component(&OutcomeList.outcome_list/1, id: "outcomes", outcomes: []) == ""
  end

  defp text(node), do: node |> LazyHTML.text() |> String.trim()
end
