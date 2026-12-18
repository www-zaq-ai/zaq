defmodule ZaqWeb.Chat.ConversationsSidebarTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ZaqWeb.Chat.ConversationsSidebar

  test "renders Yesterday with the secondary text color" do
    today = Date.utc_today()
    html = render_sidebar(Date.add(today, -1))

    html =
      if Date.utc_today() == today do
        html
      else
        render_sidebar(Date.add(Date.utc_today(), -1))
      end

    assert_date_label(html, "Yesterday", "var(--zaq-text-color-body-secondary)")
  end

  test "renders Last week with the tertiary text color" do
    html = render_sidebar(Date.add(Date.utc_today(), -3))

    assert_date_label(html, "Last week", "var(--zaq-text-color-body-tertiary)")
  end

  defp render_sidebar(date) do
    render_component(&ConversationsSidebar.conversations_sidebar/1,
      conversations: [
        %{
          id: "conversation-1",
          title: "Support conversation",
          channel_type: "bo",
          inserted_at: NaiveDateTime.new!(date, ~T[12:00:00])
        }
      ]
    )
  end

  defp assert_date_label(html, label, color) do
    dom = LazyHTML.from_fragment(html)

    matches =
      dom
      |> LazyHTML.query("aside.zaq-chat-conversations-sidebar span.tracking-widest")
      |> Enum.filter(&(String.trim(LazyHTML.text(&1)) == label))

    assert length(matches) == 1
    [date_label] = matches
    [style] = LazyHTML.attribute(date_label, "style")
    assert style =~ "text-transform: uppercase"
    assert style =~ "color: #{color}"
  end
end
