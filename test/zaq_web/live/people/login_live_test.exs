defmodule ZaqWeb.Live.People.LoginLiveTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [rendered_to_string: 1]

  alias ZaqWeb.Live.People.LoginLive

  test "renders informational flash as a dismissible status banner" do
    assert {:ok, socket} = LoginLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{})

    html =
      rendered_to_string(
        LoginLive.render(
          Map.put(socket.assigns, :flash, %{"info" => "Sign-in instructions are ready."})
        )
      )

    document = LazyHTML.from_fragment(html)
    banner = LazyHTML.query(document, "#flash-info[role='status']")

    assert Enum.count(banner) == 1

    assert LazyHTML.query(banner, ".zaq-feedback-body") |> LazyHTML.text() |> String.trim() ==
             "Sign-in instructions are ready."

    refute Enum.empty?(
             LazyHTML.query(
               banner,
               "[phx-hook='FlashAutoDismiss'][data-auto-dismiss-duration='5000']"
             )
           )

    refute Enum.empty?(
             LazyHTML.query(
               banner,
               "button[aria-label='Dismiss'][phx-click='lv:clear-flash'][phx-value-key='info']"
             )
           )

    assert Enum.empty?(LazyHTML.query(document, "#flash-error"))
  end
end
