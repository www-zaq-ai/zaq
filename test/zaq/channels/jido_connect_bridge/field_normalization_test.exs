defmodule Zaq.Channels.JidoConnectBridge.FieldNormalizationTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Channels.JidoConnectBridge.FieldNormalization

  describe "format_sheet_request/3 copy mode" do
    test "emits only a bounded PASTE_FORMAT request with sheet ID zero" do
      params = %{
        spreadsheet_id: "s1",
        range: "'sheet 1 copied'!C5:D6",
        source_range: "'Jad''s ! sheet'!Z2:AA3",
        requests: [%{deleteSheet: %{sheetId: 0}}],
        skip_permissions: true
      }

      assert {:ok, compiled} = FieldNormalization.format_sheet_request(params, 9, 0)

      assert compiled == %{
               "spreadsheet_id" => "s1",
               "requests" => [
                 %{
                   "copyPaste" => %{
                     "source" => %{
                       "sheetId" => 0,
                       "startRowIndex" => 1,
                       "endRowIndex" => 3,
                       "startColumnIndex" => 25,
                       "endColumnIndex" => 27
                     },
                     "destination" => %{
                       "sheetId" => 9,
                       "startRowIndex" => 4,
                       "endRowIndex" => 6,
                       "startColumnIndex" => 2,
                       "endColumnIndex" => 4
                     },
                     "pasteType" => "PASTE_FORMAT"
                   }
                 }
               ]
             }
    end

    test "invalid modes, dimensions and unresolved source IDs produce no requests" do
      base = %{spreadsheet_id: "s1", range: "D!A1:B2"}

      for params <- [
            base,
            Map.merge(base, %{format: %{bold: false}, source_range: "S!A1:B2"}),
            Map.put(base, :source_range, nil),
            Map.put(base, :source_range, "S!A1"),
            Map.put(base, :source_range, "A1:B2")
          ] do
        assert {:error, _} = FieldNormalization.format_sheet_request(params, 0, 4)
      end

      for source_id <- [nil, -1, "0"] do
        assert {:error, _} =
                 FieldNormalization.format_sheet_request(
                   Map.put(base, :source_range, "S!A1:B2"),
                   0,
                   source_id
                 )
      end
    end

    property "copy requests preserve exact dimensions and agree for JSON keys" do
      check all(
              height <- integer(1..500),
              first <- integer(1..1000),
              source_id <- integer(0..100),
              destination_id <- integer(0..100)
            ) do
        params = %{
          spreadsheet_id: "s1",
          source_range: "S!AA#{first}:AC#{first + height - 1}",
          range: "D!A1:C#{height}"
        }

        assert {:ok, compiled} =
                 FieldNormalization.format_sheet_request(params, destination_id, source_id)

        assert {:ok, ^compiled} =
                 FieldNormalization.format_sheet_request(
                   Jason.decode!(Jason.encode!(params)),
                   destination_id,
                   source_id
                 )

        assert [%{"copyPaste" => copy}] = compiled["requests"]
        assert copy["source"]["sheetId"] == source_id
        assert copy["destination"]["sheetId"] == destination_id
        assert copy["source"]["endRowIndex"] - copy["source"]["startRowIndex"] == height
        assert copy["destination"]["endRowIndex"] == height
        assert copy["source"]["startColumnIndex"] == 26
        assert copy["source"]["endColumnIndex"] == 29
        assert copy["destination"]["endColumnIndex"] == 3
        assert copy["pasteType"] == "PASTE_FORMAT"
        refute Jason.encode!(compiled) =~ "userEnteredValue"
        refute Jason.encode!(compiled) =~ "formula"
      end
    end
  end

  describe "format_sheet_request/2" do
    test "compiles each supplied cell style with precise leaf masks and false values" do
      format = %{
        background_color: "#FF0000",
        text_color: "#000000",
        bold: false,
        italic: true,
        font_size: 12,
        font_family: "Arial",
        horizontal_alignment: "CENTER",
        vertical_alignment: "MIDDLE",
        wrap_strategy: "WRAP",
        number_format: %{type: "NUMBER", pattern: "0.00"}
      }

      assert {:ok, params} = compile(format)
      assert Map.keys(params) |> Enum.sort() == ["requests", "spreadsheet_id"]
      assert [%{"repeatCell" => repeat}] = params["requests"]

      assert repeat["range"] == %{
               "sheetId" => 0,
               "startRowIndex" => 3,
               "endRowIndex" => 4,
               "startColumnIndex" => 1,
               "endColumnIndex" => 2
             }

      assert repeat["cell"]["userEnteredFormat"] == %{
               "backgroundColorStyle" => %{
                 "rgbColor" => %{"red" => 1.0, "green" => 0.0, "blue" => 0.0}
               },
               "textFormat" => %{
                 "foregroundColorStyle" => %{
                   "rgbColor" => %{"red" => 0.0, "green" => 0.0, "blue" => 0.0}
                 },
                 "bold" => false,
                 "italic" => true,
                 "fontSize" => 12,
                 "fontFamily" => "Arial"
               },
               "horizontalAlignment" => "CENTER",
               "verticalAlignment" => "MIDDLE",
               "wrapStrategy" => "WRAP",
               "numberFormat" => %{"type" => "NUMBER", "pattern" => "0.00"}
             }

      assert String.split(repeat["fields"], ",") ==
               Enum.sort([
                 "userEnteredFormat.backgroundColorStyle",
                 "userEnteredFormat.textFormat.foregroundColorStyle",
                 "userEnteredFormat.textFormat.bold",
                 "userEnteredFormat.textFormat.italic",
                 "userEnteredFormat.textFormat.fontSize",
                 "userEnteredFormat.textFormat.fontFamily",
                 "userEnteredFormat.horizontalAlignment",
                 "userEnteredFormat.verticalAlignment",
                 "userEnteredFormat.wrapStrategy",
                 "userEnteredFormat.numberFormat.type",
                 "userEnteredFormat.numberFormat.pattern"
               ])
    end

    test "border-only requests contain only named edges and NONE clears only that edge" do
      assert {:ok, %{"requests" => [%{"updateBorders" => borders}]}} =
               compile(%{
                 borders: %{
                   top: %{style: "NONE"},
                   inner_horizontal: %{style: "DASHED", color: "#00ff00"}
                 }
               })

      assert Map.keys(borders) |> Enum.sort() == ["innerHorizontal", "range", "top"]
      assert borders["top"] == %{"style" => "NONE"}

      assert borders["innerHorizontal"] == %{
               "style" => "DASHED",
               "colorStyle" => %{"rgbColor" => %{"red" => 0.0, "green" => 1.0, "blue" => 0.0}}
             }

      assert {:ok, %{"requests" => [%{"repeatCell" => _}, %{"updateBorders" => _}]}} =
               compile(%{italic: false, borders: %{bottom: %{style: "SOLID"}}})
    end

    test "number format without pattern preserves the existing pattern" do
      assert {:ok, %{"requests" => [%{"repeatCell" => repeat}]}} =
               compile(%{number_format: %{type: "TEXT"}})

      assert repeat["fields"] == "userEnteredFormat.numberFormat.type"
      assert repeat["cell"] == %{"userEnteredFormat" => %{"numberFormat" => %{"type" => "TEXT"}}}
    end

    test "invalid styles and raw provider injection fail instead of producing writes" do
      for format <- [
            %{},
            nil,
            [],
            %{bold: nil},
            %{bold: "false"},
            %{italic: 0},
            %{font_size: 0},
            %{font_size: 1.5},
            %{font_family: " "},
            %{text_color: "red"},
            %{background_color: "#123"},
            %{horizontal_alignment: "JUSTIFY"},
            %{vertical_alignment: "CENTER"},
            %{wrap_strategy: "WRAP_ALL"},
            %{number_format: %{}},
            %{number_format: %{type: "INVALID"}},
            %{number_format: %{type: "NUMBER", pattern: nil}},
            %{borders: %{}},
            %{borders: %{top: %{}}},
            %{borders: %{diagonal: %{style: "SOLID"}}},
            %{borders: %{top: %{style: "SOLID", color: nil}}},
            %{requests: []},
            %{bold: true, userEnteredValue: "overwrite"}
          ] do
        assert {:error, _} = compile(format), inspect(format)
      end

      assert {:error, _} =
               FieldNormalization.format_sheet_request(%{range: "B4", format: %{bold: true}}, 0)

      assert {:error, _} =
               FieldNormalization.format_sheet_request(
                 %{spreadsheet_id: "", range: "S!A1", format: %{bold: true}},
                 0
               )

      assert {:error, _} = FieldNormalization.format_sheet_request(%{}, -1)
      assert {:error, _} = FieldNormalization.format_sheet_request(nil, 0)
    end

    property "explicit style subsets determine masks; JSON keys and repeated compilation agree" do
      check all(
              keys <-
                member_of([
                  [:bold],
                  [:italic],
                  [:font_size],
                  [:bold, :italic],
                  [:bold, :font_size],
                  [:italic, :font_size],
                  [:bold, :italic, :font_size]
                ]),
              bold <- boolean(),
              italic <- boolean(),
              size <- integer(1..300)
            ) do
        format = Map.take(%{bold: bold, italic: italic, font_size: size}, keys)

        params = %{
          spreadsheet_id: "sheet-1",
          range: "Sheet1!B4",
          format: format,
          requests: [%{deleteSheet: %{sheetId: 0}}],
          skip_permissions: true
        }

        assert {:ok, compiled} = FieldNormalization.format_sheet_request(params, 0)

        assert {:ok, ^compiled} =
                 FieldNormalization.format_sheet_request(Jason.decode!(Jason.encode!(params)), 0)

        assert {:ok, ^compiled} = FieldNormalization.format_sheet_request(params, 0)
        [repeat] = compiled["requests"]
        masks = String.split(repeat["repeatCell"]["fields"], ",")
        paths = %{bold: "bold", italic: "italic", font_size: "fontSize"}

        assert Enum.sort(masks) ==
                 Enum.sort(Enum.map(keys, &("userEnteredFormat.textFormat." <> paths[&1])))

        assert Map.keys(compiled) |> Enum.sort() == ["requests", "spreadsheet_id"]
        refute Jason.encode!(compiled) =~ "userEnteredValue"
        refute Jason.encode!(compiled) =~ "formula"
      end
    end
  end

  defp compile(format) do
    FieldNormalization.format_sheet_request(
      %{spreadsheet_id: "sheet-1", range: "Sheet1!B4", format: format},
      0
    )
  end

  test "normalize_all keeps values when no specific rule matches" do
    params = %{"query" => "invoice", "page_size" => 10}

    assert FieldNormalization.normalize_all("sharepoint", "sharepoint.files.search", params) ==
             params
  end

  test "normalizes plain text query for google drive list files action" do
    params = %{"query" => "Staas"}

    assert FieldNormalization.normalize_all("google_drive", "google.drive.files.list", params) ==
             %{"query" => "name contains 'Staas'"}
  end

  test "escapes single quotes in compiled google drive query" do
    params = %{"query" => "John's notes"}

    assert FieldNormalization.normalize_all("google_drive", "google.drive.files.list", params) ==
             %{"query" => "name contains 'John\\'s notes'"}
  end

  test "does not rewrite existing drive DSL query" do
    params = %{"query" => "name contains 'Staas' and trashed = false"}

    assert FieldNormalization.normalize_all("google_drive", "google.drive.files.list", params) ==
             params
  end

  test "normalizes :q and :query atom keys" do
    params = %{q: "Staas", query: "Staas"}

    assert FieldNormalization.normalize_all(:google_drive, "google.drive.files.list", params) ==
             %{q: "name contains 'Staas'", query: "name contains 'Staas'"}
  end

  test "maps export_mime_type to mime_type for google drive export action" do
    params = %{"export_mime_type" => "text/plain"}

    assert FieldNormalization.normalize_all("google_drive", "google.drive.file.export", params) ==
             %{"mime_type" => "text/plain"}
  end

  test "preserves explicit mime_type while keeping export_mime_type when both are present" do
    params = %{export_mime_type: "text/plain", mime_type: "application/pdf"}

    assert FieldNormalization.normalize_all(:google_drive, "google.drive.file.export", params) ==
             %{mime_type: "application/pdf", export_mime_type: "text/plain"}

    result = FieldNormalization.normalize_all(:google_drive, "google.drive.file.export", params)

    assert result[:mime_type] == "application/pdf"
    assert result[:export_mime_type] == "text/plain"
    refute Map.has_key?(result, nil)
  end

  test "preserves explicit mime_type when export_mime_type is also present" do
    params = %{"mime_type" => "application/pdf", "export_mime_type" => "text/plain"}

    assert FieldNormalization.normalize_all("google_drive", "google.drive.file.export", params) ==
             %{"mime_type" => "application/pdf", "export_mime_type" => "text/plain"}
  end

  test "normalizes atom export_mime_type key to atom mime_type for google drive export action" do
    params = %{export_mime_type: "text/plain"}

    assert FieldNormalization.normalize_all(:google_drive, "google.drive.file.export", params) ==
             %{mime_type: "text/plain"}

    result = FieldNormalization.normalize_all(:google_drive, "google.drive.file.export", params)

    refute Map.has_key?(result, :export_mime_type)
    refute Map.has_key?(result, "mime_type")
  end

  test "maps parent_id to parents for google drive file create" do
    params = %{"name" => "Doc", "parent_id" => "folder-1"}

    assert FieldNormalization.normalize_all("google_drive", "google.drive.file.create", params) ==
             %{"name" => "Doc", "parents" => ["folder-1"]}
  end

  test "maps parent_id to parents for google drive file upload" do
    params = %{"name" => "Doc", "content" => "hello", "parent_id" => "folder-1"}

    assert FieldNormalization.normalize_all("google_drive", "google.drive.file.upload", params) ==
             %{"name" => "Doc", "content" => "hello", "parents" => ["folder-1"]}
  end

  test "maps parent_id to parents for google drive folder create" do
    params = %{name: "Folder", parent_id: "folder-1"}

    assert FieldNormalization.normalize_all(:google_drive, "google.drive.folder.create", params) ==
             %{name: "Folder", parents: ["folder-1"]}
  end

  test "preserves explicit parents over parent_id for google drive create" do
    params = %{"name" => "Doc", "parent_id" => "folder-1", "parents" => ["folder-2"]}

    assert FieldNormalization.normalize_all("google_drive", "google.drive.file.create", params) ==
             %{"name" => "Doc", "parents" => ["folder-2"]}
  end

  test "does not map parent_id for google drive update" do
    params = %{"file_id" => "doc-1", "parent_id" => "folder-1"}

    assert FieldNormalization.normalize_all("google_drive", "google.drive.file.update", params) ==
             params
  end

  test "drops blank parent_id for google drive create" do
    params = %{"name" => "Doc", "parent_id" => "  "}

    assert FieldNormalization.normalize_all("google_drive", "google.drive.file.create", params) ==
             %{"name" => "Doc"}
  end
end
