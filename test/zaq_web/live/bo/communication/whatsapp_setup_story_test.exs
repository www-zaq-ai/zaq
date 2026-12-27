defmodule ZaqWeb.Live.BO.Communication.WhatsAppSetupStoryTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest

  alias PhoenixStorybook.ExsCompiler

  test "the linked-device previews show disconnect and reconnect actions" do
    assert {:ok, story} =
             ExsCompiler.compile_exs("components/whatsapp_setup.story.exs", "storybook")

    html = render_component(&story.render/1, %{})
    document = LazyHTML.from_fragment(html)

    assert LazyHTML.text(LazyHTML.query(document, "#preview-connected button")) =~ "Disconnect"
    assert LazyHTML.text(LazyHTML.query(document, "#preview-disconnected button")) =~ "Reconnect"
  end
end
