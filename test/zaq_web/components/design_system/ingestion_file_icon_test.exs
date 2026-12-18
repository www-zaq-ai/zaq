defmodule ZaqWeb.Components.DesignSystem.IngestionFileIconTest do
  use ExUnit.Case, async: true

  alias ZaqWeb.Components.DesignSystem.IngestionFileIcon

  describe "file_icon_color/1" do
    test "uses the spreadsheet color for an XLSX file's final extension" do
      assert IngestionFileIcon.file_icon_color("quarterly.report.xlsx") == "text-emerald-500"
    end

    test "uses the CSV spreadsheet color regardless of extension case" do
      assert IngestionFileIcon.file_icon_color("export.CSV") == "text-emerald-400"
    end

    test "uses the document color for a DOCX file" do
      assert IngestionFileIcon.file_icon_color("meeting-notes.docx") == "text-blue-400"
    end

    test "uses the presentation color regardless of extension case" do
      assert IngestionFileIcon.file_icon_color("slides.PpTx") == "text-orange-400"
    end
  end
end
