defmodule Storybook.Components.Forms.FilePicker do
  use PhoenixStorybook.Story, :component

  alias Phoenix.LiveView.{UploadConfig, UploadEntry}
  alias ZaqWeb.Components.DesignSystem.FilePicker

  def function, do: &FilePicker.file_picker/1
  def description, do: "Compact LiveView picker for a single file."

  def variations do
    [
      %Variation{id: :empty, attributes: attributes("empty", [])},
      %Variation{
        id: :queued,
        attributes: attributes("queued", [
          %UploadEntry{ref: "queued-entry", client_name: "report.txt", valid?: true}
        ])
      },
      %Variation{id: :unavailable, attributes: Map.put(attributes("unavailable", []), :upload, nil)}
    ]
  end

  defp attributes(id, entries) do
    %{
      id: "file-picker-#{id}",
      upload: %UploadConfig{
        ref: "phx-picker-#{id}",
        name: :attachment,
        entries: entries,
        errors: [],
        accept: :any,
        max_entries: 1,
        auto_upload?: false
      },
      label: "Select an attachment",
      prompt: "Choose a file…",
      accept: ".txt"
    }
  end
end
