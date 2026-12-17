defmodule ZaqWeb.Chat.ComposerTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias Zaq.Ingestion.ContentSource
  alias ZaqWeb.Chat.Composer

  test "renders distinct autocomplete choices for the current folder and a file" do
    suggestions = [
      %ContentSource{
        connector: "documents",
        source_prefix: "documents/hr",
        label: "hr",
        type: :current_folder
      },
      %ContentSource{
        connector: "documents",
        source_prefix: "documents/hr/policy.md",
        label: "policy.md",
        type: :file
      }
    ]

    html =
      render_component(&Composer.composer/1,
        active_filters: [],
        filter_suggestions: suggestions,
        input_value: "@hr/",
        status: :idle
      )

    dom = LazyHTML.from_fragment(html)
    current_folder = suggestion_row(dom, "current_folder")
    file = suggestion_row(dom, "file")

    assert LazyHTML.attribute(current_folder, "data-connector") == ["documents"]
    assert LazyHTML.attribute(current_folder, "data-source-prefix") == ["documents/hr"]
    assert LazyHTML.attribute(current_folder, "data-label") == ["hr"]
    assert current_folder |> LazyHTML.text() |> String.trim() == ~s(Use "hr" folder)

    assert LazyHTML.attribute(file, "data-connector") == ["documents"]
    assert LazyHTML.attribute(file, "data-source-prefix") == ["documents/hr/policy.md"]
    assert LazyHTML.attribute(file, "data-label") == ["policy.md"]
    assert file |> LazyHTML.text() |> String.trim() == "policy.md"
  end

  defp suggestion_row(dom, type) do
    row =
      LazyHTML.query(
        dom,
        "#content-filter-wrapper [data-suggestion-item='true'][data-type='#{type}']"
      )

    assert Enum.count(row) == 1
    row |> Enum.to_list() |> hd()
  end
end
