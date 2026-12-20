defmodule Zaq.Ingestion.RecordSourceTest do
  use Zaq.DataCase, async: true
  use ExUnitProperties

  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Ingestion.{DocumentConversion, IndexRequest, RecordSource}

  @docx "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
  @xlsx "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
  @pptx "application/vnd.openxmlformats-officedocument.presentationml.presentation"

  test "a signed non-file without a source route is not promoted into a downloadable source" do
    assert {:ok, record} = Provenance.seal(%Record{id: "unsupported-folder", kind: :folder})
    assert {:ok, _claims} = Provenance.verify(record)

    assert {:error, :invalid_source_record} = IndexRequest.validate_record(record)
  end

  for {label, original_name, original_mime, downloaded_name, downloaded_mime, extension} <- [
        {"Google Doc export", "Budget", "application/vnd.google-apps.document", "Budget", @docx,
         ".docx"},
        {"Google Sheet export", "Budget", "application/vnd.google-apps.spreadsheet", "Budget",
         @xlsx, ".xlsx"},
        {"Google Slides export", "Budget", "application/vnd.google-apps.presentation", "Budget",
         @pptx, ".pptx"},
        {"artifact filename beats stale source", "Report.pdf", "application/pdf", "Report.docx",
         @docx, ".docx"},
        {"artifact MIME beats stale source", "Report.txt", "text/plain", "Report", @docx,
         ".docx"},
        {"Sheet MIME beats stale PDF", "Report.pdf", "application/pdf", "Report", @xlsx, ".xlsx"},
        {"Slides MIME beats stale text", "Report.txt", "text/plain", "Report", @pptx, ".pptx"},
        {"incompatible artifact suffix", "Report", nil, "Report.pdf", @docx, ".docx"},
        {"compatible alias", "Report.pdf", nil, "Report.JPEG", "image/jpeg", ".jpeg"},
        {"ordinary DOCX", "Report.docx", @docx, "Report.docx", @docx, ".docx"},
        {"PDF nil name", "Report", nil, nil, "application/pdf", ".pdf"},
        {"PDF blank name", "Report", nil, "", "application/pdf", ".pdf"},
        {"PDF extensionless name", "Report", nil, "Report", "application/pdf", ".pdf"},
        {"normalized MIME", "Report.txt", nil, "Report", " Application/PDF ; charset=binary",
         ".pdf"},
        {"missing MIME artifact", "Report.pdf", nil, "Report.DOCX", nil, ".docx"},
        {"blank MIME artifact", "Report.pdf", nil, "Report.XLSX", "  ", ".xlsx"},
        {"octet-stream artifact", "Report.pdf", nil, "Report.PPTX",
         " APPLICATION/OCTET-STREAM; x=y", ".pptx"},
        {"missing MIME source fallback", "Report.PDF", nil, nil, nil, ".pdf"},
        {"blank MIME source fallback", "Report.pdf", nil, "Report", " ", ".pdf"},
        {"octet-stream source fallback", "Report.pdf", nil, "Report", "application/octet-stream",
         ".pdf"},
        {"no representation metadata", "Report", "application/pdf", nil, nil, ".bin"},
        {"blank metadata", "Report", nil, "", " ", ".bin"},
        {"generic metadata", "Report", nil, nil, "application/octet-stream", ".bin"},
        {"unknown specific MIME", "Report.docx", @docx, "Report.docx",
         "application/x-zaq-unknown", ".docx"},
        {"unknown structured-suffix MIME", "Report.docx", @docx, "Report.zip",
         "application/vnd.zaq-unknown+zip", ".zip"},
        {"unknown MIME without downloaded suffix", "Report.docx", @docx, "Report",
         "application/x-zaq-unknown", ".bin"},
        {"unknown MIME with unsafe downloaded suffix", "Report.docx", @docx, "Report.bad suffix",
         "application/x-zaq-unknown", ".bin"},
        {"unknown structured-suffix MIME without downloaded suffix", "Report.docx", @docx,
         "Report", "application/vnd.zaq-unknown+zip", ".bin"},
        {"unsafe downloaded suffix", "Report", nil, "Report.pdf\\evil", "application/pdf",
         ".pdf"},
        {"unsafe suffix fallback", "Report.pdf", nil, "Report.bad suffix", nil, ".pdf"},
        {"unsafe original suffix", "Report.bad suffix", nil, nil, nil, ".bin"},
        {"trailing dot", "Report", nil, "Report.", nil, ".bin"}
      ] do
    test "downloaded artifact extension: #{label}" do
      source = %{
        external_record()
        | name: unquote(original_name),
          mime_type: unquote(original_mime)
      }

      assert_artifact(
        source,
        unquote(downloaded_name),
        unquote(downloaded_mime),
        unquote(extension)
      )
    end
  end

  property "stale source suffix cannot override a specific exported MIME" do
    check all(suffix <- string(:alphanumeric, min_length: 1, max_length: 12), max_runs: 30) do
      source = %{external_record() | name: "Report." <> suffix}
      assert_artifact(source, "Export", @docx, ".docx")
    end
  end

  test "converts a genuine DOCX export using its MIME type or its downloaded suffix" do
    fixture = File.read!("test/fixtures/offline_conversion/google_drive_docx_export.docx")

    for {name, mime_type} <- [{"Export", @docx}, {"Export.docx", "application/x-zaq-unknown"}] do
      downloaded = %Record{
        id: "provider-file-1",
        kind: :file,
        name: name,
        mime_type: mime_type,
        content: Base.encode64(fixture),
        attributes: %{"encoding" => "base64"}
      }

      assert {:ok, ^fixture} = RecordSource.download_bytes(downloaded, 20 * 1024 * 1024, %{})

      assert {:ok, %{extension: ".docx"} = input} =
               DocumentConversion.prepare(downloaded, nil, %{})

      assert {:ok, %{content: markdown}} = DocumentConversion.convert_prepared(input, %{})
      assert markdown =~ "ZAQ issue 568 genuine DOCX regression"
      refute String.starts_with?(markdown, "PK")
      refute markdown =~ "[Content_Types].xml"
      refute markdown =~ "word/document.xml"
    end
  end

  test "decodes wrapped and unpadded standard Base64 and rejects invalid encoding" do
    source = %Record{id: "encoded", kind: :file, attributes: %{"encoding" => "base64"}}

    for encoded <- ["YWJjZA", "YWJj\nZA=="] do
      assert {:ok, "abcd"} = RecordSource.download_bytes(%{source | content: encoded}, 8, %{})
    end

    for encoded <- ["not-base64!", "_____w=="] do
      assert {:error, :invalid_document_encoding} =
               RecordSource.download_bytes(%{source | content: encoded}, 20, %{})
    end

    assert {:error, :document_too_large} =
             RecordSource.download_bytes(%{source | content: "YWJjZA=="}, 3, %{})
  end

  property "rejects unsupported document encoding labels" do
    check all(suffix <- string(:alphanumeric, min_length: 1, max_length: 12), max_runs: 30) do
      record = %Record{
        id: "unsupported-encoding",
        kind: :file,
        content: "YWJjZA==",
        attributes: %{"encoding" => "unsupported-" <> suffix}
      }

      assert {:error, :invalid_document_encoding} =
               RecordSource.download_bytes(record, 8, %{})
    end
  end

  test "renders row exports as Markdown without leaking Elixir inspect syntax" do
    assert RecordSource.rows_to_markdown([
             %{"Name" => "Ada", "Score" => 10},
             %{"Name" => "Grace", "Score" => 12}
           ]) == "| Name | Score |\n| --- | --- |\n| Ada | 10 |\n| Grace | 12 |"

    assert RecordSource.rows_to_markdown([]) == ""
    assert RecordSource.rows_to_markdown([%{"Nullable" => nil}]) == "| Nullable |\n| --- |\n|  |"

    assert RecordSource.rows_to_markdown(["alpha", 123, %{bad: :shape}]) ==
             "alpha\n123\n{\"bad\":\"shape\"}"

    assert RecordSource.rows_to_markdown(["alpha", nil, "omega"]) == "alpha\n\nomega"
    assert RecordSource.rows_to_markdown([:draft, {:unsupported, :tuple}]) == "draft\n"

    markdown =
      RecordSource.rows_to_markdown([
        %{
          "Name" => nil,
          "Tags" => ["elixir", 42, true, nil],
          "Meta" => %{uri: URI.parse("https://example.test/a"), active: false}
        }
      ])

    assert markdown =~ "|  |"
    assert markdown =~ "[\"elixir\",42,true,null]"
    assert markdown =~ "\"host\":\"example.test\""
    refute markdown =~ "%URI{"
  end

  test "a directly constructed record without attributes is read as plain text" do
    record = %Record{id: "no-attributes", kind: :file, content: "plain text", attributes: nil}

    assert {:ok, "plain text"} = RecordSource.download_bytes(record, 10, %{})
  end

  defp assert_artifact(source, name, mime_type, extension) do
    downloaded = %Record{id: source.id, kind: :file, name: name, mime_type: mime_type}
    assert RecordSource.download_extension(source, downloaded) == extension
  end

  defp external_record do
    %Record{id: "provider-file-1", kind: :file, name: "Report.pdf"}
  end
end
