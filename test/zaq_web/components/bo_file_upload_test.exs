defmodule ZaqWeb.Components.BOFileUploadTest do
  use ExUnit.Case, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest

  alias Phoenix.LiveView.UploadConfig
  alias ZaqWeb.Components.BOFileUpload

  defp upload do
    %UploadConfig{
      name: :files,
      ref: "phx-bo-files",
      accept: :any,
      max_entries: 1
    }
  end

  test "drop_zone/1 renders its default upload wiring and copy" do
    html =
      render_component(
        fn assigns ->
          ~H"""
          <BOFileUpload.drop_zone upload={@upload} />
          """
        end,
        upload: upload()
      )

    dom = LazyHTML.from_fragment(html)
    zone = LazyHTML.query(dom, "#file-drop-zone[phx-drop-target='phx-bo-files']")
    paragraphs = LazyHTML.query(zone, "p")
    prompt = LazyHTML.query(zone, "p")
    label = LazyHTML.query(zone, "label")

    file_input =
      LazyHTML.query(
        zone,
        "label > input.hidden[type='file'][name='files'][id='phx-bo-files'][data-phx-upload-ref='phx-bo-files']"
      )

    assert Enum.count(zone) == 1
    assert Enum.empty?(LazyHTML.query(dom, "#file-drop-zone[phx-hook]"))
    assert Enum.count(paragraphs) == 1
    assert LazyHTML.text(prompt) =~ "Drop file here or"
    assert LazyHTML.text(label) =~ "browse"
    assert Enum.count(file_input) == 1
  end

  test "drop_zone/1 uses configured id, hook, and accept label" do
    html =
      render_component(
        fn assigns ->
          ~H"""
          <BOFileUpload.drop_zone
            upload={@upload}
            id="upload-drop-zone"
            hook="FolderDrop"
            accept_label=".md .txt .pdf — max 20 MB"
          />
          """
        end,
        upload: upload()
      )

    dom = LazyHTML.from_fragment(html)

    zone =
      LazyHTML.query(
        dom,
        "#upload-drop-zone[phx-drop-target='phx-bo-files'][phx-hook='FolderDrop']"
      )

    paragraphs = LazyHTML.query(zone, "p")

    file_input =
      LazyHTML.query(
        zone,
        "label > input[type='file'][data-phx-upload-ref='phx-bo-files']"
      )

    assert Enum.count(zone) == 1
    assert Enum.empty?(LazyHTML.query(dom, "#file-drop-zone"))
    assert Enum.count(file_input) == 1
    assert Enum.count(paragraphs) == 2
    assert String.trim(LazyHTML.text(Enum.at(paragraphs, 1))) == ".md .txt .pdf — max 20 MB"
  end
end
