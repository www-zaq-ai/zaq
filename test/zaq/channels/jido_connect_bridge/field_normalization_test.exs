defmodule Zaq.Channels.JidoConnectBridge.FieldNormalizationTest do
  use ExUnit.Case, async: true

  alias Zaq.Channels.JidoConnectBridge.FieldNormalization

  test "formatting semantic parameters pass through without compilation" do
    params = %{"spreadsheet_id" => "s1", "range" => "S!B4", "format" => %{"bold" => false}}

    assert FieldNormalization.normalize_all("google_sheets", "google.sheets.range.format", params) ==
             params
  end

  test "normalize_all keeps values when no specific rule matches" do
    params = %{"query" => "invoice", "page_size" => 10}

    assert FieldNormalization.normalize_all("sharepoint", "sharepoint.files.search", params) ==
             params
  end

  test "drops translated fields in atom and string form for their connector actions" do
    cases = [
      {"google.drive.files.list", %{filters: %{"kind" => "folder"}, include_permissions: true},
       %{
         query: "mimeType = 'application/vnd.google-apps.folder'",
         fields: "files(permissions)",
         unknown_field: "still validated"
       }},
      {"google.drive.file.get", %{include_permissions: true}, %{fields: "id,permissions"}},
      {"google.drive.file.export", %{document_mime_type: "application/vnd.google-apps.document"},
       %{mime_type: "text/plain"}},
      {"google.sheets.sheet.add", %{auto_suffix_on_conflict: true}, %{title: "Budget"}}
    ]

    for {action_id, translated, retained} <- cases do
      params = Map.merge(translated, retained)
      string_params = Map.new(params, fn {key, value} -> {Atom.to_string(key), value} end)

      assert FieldNormalization.normalize_all(:google_drive, action_id, params) == retained

      assert FieldNormalization.normalize_all("google_drive", action_id, string_params) ==
               Map.new(retained, fn {key, value} -> {Atom.to_string(key), value} end)
    end
  end

  test "keeps translated field names subject to validation on other actions" do
    params = %{
      :filters => %{"kind" => "folder"},
      :include_permissions => true,
      "document_mime_type" => "application/vnd.google-apps.document",
      "auto_suffix_on_conflict" => true
    }

    assert FieldNormalization.normalize_all(:google_drive, "google.drive.file.update", params) ==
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
