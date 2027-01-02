defmodule ZaqWeb.Components.DesignSystem.FilePickerTest do
  use ZaqWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias Phoenix.LiveView.{UploadConfig, UploadEntry}
  alias ZaqWeb.Components.DesignSystem.FilePicker

  test "an inert picker keeps its native label without registering an upload" do
    html =
      render_component(&FilePicker.file_picker/1,
        id: "disconnected",
        upload: nil,
        label: "Select a file",
        prompt: "Choose a file…"
      )

    dom = LazyHTML.from_fragment(html)
    assert Enum.count(LazyHTML.query(dom, "label[for=disconnected-input]")) == 1
    assert Enum.count(LazyHTML.query(dom, "input#disconnected-input[type=file][disabled]")) == 1
    assert Enum.empty?(LazyHTML.query(dom, "[data-phx-upload-ref]"))
  end

  test "uses the LiveView upload reference for an accessible, disabled single picker" do
    html =
      render_component(&FilePicker.file_picker/1,
        id: "picker",
        upload: upload([]),
        label: "Select a file",
        prompt: "Choose a file…",
        accept: ".txt",
        disabled: true,
        describedby: "picker-hint"
      )

    dom = LazyHTML.from_fragment(html)

    assert dom |> LazyHTML.query("label#picker[for=phx-input]") |> LazyHTML.text() =~
             "Choose a file…"

    assert dom
           |> LazyHTML.query(
             "input#phx-input[type=file][disabled][accept='.txt'][aria-describedby=picker-hint]"
           )
           |> Enum.count() == 1

    assert Enum.empty?(LazyHTML.query(dom, "input[multiple]"))
  end

  test "shows the selected filename as text and leaves its payload to LiveView" do
    entry = %UploadEntry{
      ref: "entry",
      client_name: "<report>.txt",
      done?: false,
      preflighted?: false
    }

    html =
      render_component(&FilePicker.file_picker/1,
        id: "picker",
        upload: upload([entry]),
        label: "Select a file",
        prompt: "Choose a file…"
      )

    assert html =~ "&lt;report&gt;.txt"
    assert html =~ ~s(data-phx-active-refs="entry")
    refute html =~ "Choose a file"
  end

  test "keeps the form events and places the feedback slot after the form" do
    html =
      render_component(&FilePicker.inline_file_form/1,
        id: "delivery",
        form_id: "upload-form",
        heading: "Upload an attachment",
        rest: %{:"phx-change" => "validate", :"phx-submit" => "import"},
        inner_block: [%{inner_block: fn _, _ -> "Selected file" end}],
        feedback: [%{inner_block: fn _, _ -> "One file only" end}]
      )

    dom = LazyHTML.from_fragment(html)

    assert dom
           |> LazyHTML.query("form#upload-form[phx-change=validate][phx-submit=import]")
           |> LazyHTML.text() =~ "Selected file"

    assert dom |> LazyHTML.query("#delivery form + p, #delivery") |> LazyHTML.text() =~
             "One file only"

    refute dom |> LazyHTML.query("#upload-form") |> LazyHTML.text() =~ "One file only"
  end

  defp upload(entries) do
    %UploadConfig{
      ref: "phx-input",
      name: :attachment,
      entries: entries,
      errors: [],
      accept: :any,
      max_entries: 1,
      max_file_size: 32_768,
      auto_upload?: false
    }
  end
end
