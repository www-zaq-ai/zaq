defmodule Zaq.Ingestion.DocumentConversionTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Contracts.Record
  alias Zaq.Ingestion.DocumentConversion

  @xlsx "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"

  test "convert requires a materialized record" do
    assert {:error, :materialized_file_required} =
             DocumentConversion.convert(%{image_handling: "ignore"}, %{})
  end

  test "prepare rejects an empty tabular export" do
    record = file_record("budget.xlsx", @xlsx, [])

    assert {:error, :materialized_file_required} =
             DocumentConversion.prepare(record, nil, %{})
  end

  test "normalizes and converts a tabular export while preserving source metadata" do
    record =
      file_record("budget.xlsx", @xlsx, [%{"Item" => "Orchard"}], %{
        "encoding" => "base64",
        "provider" => "test"
      })

    normalized = DocumentConversion.normalize_rows(record)

    assert normalized.content == "| Item |\n| --- |\n| Orchard |"
    assert normalized.mime_type == "text/markdown"
    assert normalized.attributes == %{"encoding" => "utf-8", "provider" => "test"}
    assert normalized.id == record.id
    assert normalized.name == record.name

    assert {:ok, converted} = DocumentConversion.convert(%{record: record}, %{})
    assert converted.content == "| Item |\n| --- |\n| Orchard |"
    assert converted.name == "budget.md"
    assert converted.mime_type == "text/markdown"

    assert converted.source == %{
             record_id: record.id,
             name: "budget.xlsx",
             mime_type: "text/markdown"
           }
  end

  property "normalizing single-column exports is idempotent and preserves row order" do
    check all(
            values <-
              StreamData.list_of(
                StreamData.string(:alphanumeric, min_length: 1, max_length: 12),
                min_length: 1,
                max_length: 8
              ),
            max_runs: 30
          ) do
      rows = Enum.map(values, &%{"Item" => &1})
      record = file_record("items.xlsx", @xlsx, rows)

      normalized = DocumentConversion.normalize_rows(record)

      assert DocumentConversion.normalize_rows(normalized) == normalized

      rendered_rows =
        normalized.content
        |> String.split("\n")
        |> Enum.drop(2)
        |> Enum.map(fn row ->
          assert String.starts_with?(row, "| ")
          assert String.ends_with?(row, " |")
          row |> String.trim_leading("| ") |> String.trim_trailing(" |")
        end)

      assert rendered_rows == values
    end
  end

  for extension <- ~w(docx pptx xlsx),
      {handling, ingestion_mode, standalone_mode} <- [
        {nil, :auto, :ignore},
        {"ignore", :ignore, :ignore},
        {"describe", :describe, :describe}
      ] do
    test "#{extension} with image_handling #{inspect(handling)} resolves the expected ingestion and standalone modes" do
      name = "source.#{unquote(extension)}"
      record = file_record(name, MIME.from_path(name), "bytes")

      assert {:ok, %{image_mode: unquote(ingestion_mode)}} =
               DocumentConversion.prepare(record, unquote(handling), %{ingestion_input: true})

      assert {:ok, %{image_mode: unquote(standalone_mode)}} =
               DocumentConversion.prepare(record, unquote(handling), %{})
    end
  end

  for {extension, mime_type} <- [
        {".txt", "text/plain"},
        {".png", "image/png"},
        {".jpg", "image/jpeg"},
        {".jpeg", "image/jpeg"}
      ] do
    test "trusted ingestion accepts #{extension}, standalone conversion rejects it" do
      record = file_record("source#{unquote(extension)}", unquote(mime_type), "bytes")

      assert {:error, :unsupported_document_format} =
               DocumentConversion.prepare(record, nil, %{})

      assert {:ok, prepared} =
               DocumentConversion.prepare(record, nil, %{ingestion_input: true})

      assert prepared.extension == unquote(extension)
      assert prepared.bytes == "bytes"
      assert prepared.image_mode == :none
    end
  end

  test "convert_prepared rejects an unsupported extension" do
    input = %{
      bytes: "# Report",
      extension: ".zip",
      image_mode: :none,
      source: %{record_id: "report"}
    }

    assert {:error, :document_conversion_failed} =
             DocumentConversion.convert_prepared(input, %{})
  end

  defp file_record(name, mime_type, content, attributes \\ %{}) do
    %Record{
      id: "document-conversion-test",
      kind: :file,
      name: name,
      mime_type: mime_type,
      content: content,
      attributes: attributes
    }
  end
end
