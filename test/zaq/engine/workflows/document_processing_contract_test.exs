defmodule Zaq.Engine.Workflows.DocumentProcessingContractTest do
  use ExUnit.Case, async: true

  alias Zaq.Agent.Tools.DataSource.{
    CreateDocument,
    DeleteDocument,
    DownloadDocument,
    GetDocument,
    ListDocuments,
    UpdateDocument,
    UpdateDocumentPermissions
  }

  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Engine.Workflows.Steps.EdgeStep
  alias Zaq.Materialization.Handle

  test "a serialized listing composes with the existing document Action inputs" do
    {:ok, handle} =
      Handle.issue("data_source_document", %{"provider" => "disk", "file_id" => "file"})

    {:ok, record} =
      Provenance.seal(%Record{id: "file", kind: :file, materialization_handle: handle})

    {:ok, folder} = Provenance.seal(%Record{id: "folder", kind: :folder})

    assert {:ok, page} =
             ListDocuments.validate_output(%{
               records: [folder, record],
               count: 2,
               pagination: %{cursor: "next", has_more?: true},
               stats: %{}
             })

    fact = %{__cascade__: %{"list" => Jason.decode!(Jason.encode!(page))}}

    assert %{items: [mapped_folder, mapped_file], cursor: cursor} =
             EdgeStep.apply_mapping(fact, %{
               "items" => "list.records",
               "cursor" => "list.pagination.cursor"
             })

    assert {:ok, %{parent_id: "folder"}} =
             ListDocuments.validate_params(%{
               provider: "disk",
               parent_id: mapped_folder.id
             })

    assert {:ok, %{page_token: "next"}} =
             ListDocuments.validate_params(%{provider: "disk", page_token: cursor})

    assert {:ok, %{document_id: "file"}} =
             GetDocument.validate_params(%{
               provider: "disk",
               config_id: "42",
               document_id: mapped_file.id
             })

    assert {:ok, %{materialization_handle: ^handle}} =
             DownloadDocument.validate_params(%{
               materialization_handle: mapped_file.materialization_handle
             })

    assert {:ok, %{record: %Record{id: "file"}}} =
             UpdateDocument.validate_params(%{record: mapped_file, changes: %{name: "Renamed"}})

    assert {:ok, %{record: %Record{id: "file"}}} =
             DeleteDocument.validate_params(%{record: mapped_file})

    assert {:ok, %{record: %Record{id: "file"}}} =
             UpdateDocumentPermissions.validate_params(%{
               record: mapped_file,
               grants: [%{type: "public", access_rights: ["read"]}]
             })
  end

  test "a mapped, serialized download result keeps its materialized representation" do
    bytes = <<"%PDF-1.7", 0, 255>>
    encoded = Base.encode64(bytes)

    assert {:ok, record} =
             Provenance.seal(%Record{
               id: "source-1",
               kind: :file,
               name: "report.pdf",
               mime_type: "application/pdf",
               content: encoded,
               attributes: %{"encoding" => "base64"}
             })

    assert {:ok, %{record: ^record}} = DownloadDocument.validate_output(%{record: record})

    fact = %{__cascade__: %{"download" => Jason.decode!(Jason.encode!(%{record: record}))}}
    assert %{record: mapped} = EdgeStep.apply_mapping(fact, %{"record" => "download.record"})

    assert {:ok, %{record: restored}} = DownloadDocument.validate_output(%{record: mapped})
    assert restored.name == "report.pdf"
    assert restored.mime_type == "application/pdf"
    assert Map.get(restored.attributes, "encoding", restored.attributes[:encoding]) == "base64"
    assert Base.decode64!(restored.content) == bytes
  end

  test "Markdown export can bind CreateDocument arguments while keeping the destination explicit" do
    markdown = "# Report\n\nGenerated from a source document."

    fact = %{
      provider: "disk",
      parent_id: "selected-folder",
      __cascade__: %{
        "convert" => %{
          "content" => markdown,
          "name" => "report.md",
          "mime_type" => "text/markdown"
        }
      }
    }

    args =
      fact
      |> EdgeStep.apply_mapping(%{
        "content" => "convert.content",
        "name" => "convert.name",
        "mime_type" => "convert.mime_type"
      })
      |> Map.delete(:__cascade__)

    assert {:ok,
            %{
              provider: "disk",
              parent_id: "selected-folder",
              content: ^markdown,
              name: "report.md",
              mime_type: "text/markdown"
            }} = CreateDocument.validate_params(args)
  end
end
