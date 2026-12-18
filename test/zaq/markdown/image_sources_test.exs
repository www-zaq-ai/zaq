defmodule Zaq.Markdown.ImageSourcesTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Markdown

  test "discards malformed image data with a nonempty URI path" do
    for src <- ["data:image/png;base64", "data:image/png;base64,"] do
      {:ok, html} =
        Markdown.to_html(~s|<img src="#{src}" srcset="/fallback.png 2x">|)

      assert attribute(html, "src") == []
      assert attribute(html, "srcset") == ["/fallback.png 2x"]
    end
  end

  property "drops pathless image extension schemes and preserves valid srcset neighbors" do
    check all(suffix <- string(:alphanumeric, min_length: 1, max_length: 16)) do
      for scheme <- ["data", "blob"] do
        {:ok, html} =
          Markdown.to_html(
            ~s|<img src="#{scheme}:" srcset="#{scheme}:?key=#{suffix}##{suffix} 1x, /fallback.png 2x">|
          )

        assert attribute(html, "src") == []
        assert attribute(html, "srcset") == ["/fallback.png 2x"]
      end
    end
  end

  defp images(html) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("img")
  end

  defp attribute(html, name) do
    html
    |> images()
    |> LazyHTML.attribute(name)
  end
end
