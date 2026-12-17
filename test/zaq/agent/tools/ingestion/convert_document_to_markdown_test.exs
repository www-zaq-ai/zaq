defmodule Zaq.Agent.Tools.Ingestion.ConvertDocumentToMarkdownTest do
  use Zaq.DataCase, async: true
  use ExUnitProperties

  alias Zaq.Agent.Tools.DataSource.{CreateDocument, DownloadDocument}
  alias Zaq.Agent.Tools.Ingestion.ConvertDocumentToMarkdown
  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Embedding.Client
  alias Zaq.Event
  alias Zaq.Ingestion.Api
  alias Zaq.Ingestion.{Document, DocumentConversion, IngestJob}
  alias Zaq.Ingestion.Python.Pipeline
  alias Zaq.Repo
  alias Zaq.SystemConfigFixtures
  alias Zaq.TestSupport.{IndexingFixtures, OpenAIStub}

  @fixtures Path.expand("../../../../fixtures/offline_conversion", __DIR__)

  defmodule IngestionRouter do
    import ExUnit.Assertions

    def dispatch(%Event{actor: actor, opts: opts, request: %{record: record}} = event) do
      assert opts[:confidential]
      if record.id == "downloaded", do: assert(actor == %{person_id: "actor-1"})
      Api.handle_event(event, opts[:action], %{})
    end
  end

  test "converts a serialized download result and maps it to CreateDocument without indexing" do
    record = %Record{
      id: "downloaded",
      kind: :file,
      name: "report.csv",
      mime_type: "text/csv",
      content: Base.encode64("Item,Amount\nOrchard,15\n"),
      attributes: %{"encoding" => "base64"}
    }

    assert {:ok, signed} = Provenance.seal(record)
    assert {:ok, downloaded} = DownloadDocument.validate_output(%{record: signed})
    input = downloaded |> Jason.encode!() |> Jason.decode!()
    actor = %{person_id: "actor-1"}

    assert {:ok,
            %{
              name: "report.md",
              mime_type: "text/markdown",
              content: markdown,
              source: %{record_id: "downloaded", name: "report.csv", mime_type: "text/csv"}
            } = result} =
             Jido.Exec.run(ConvertDocumentToMarkdown, input, %{
               node_router: IngestionRouter,
               actor: actor
             })

    assert markdown =~ "| Orchard | 15 |"
    refute Repo.exists?(Document)
    refute Repo.exists?(IngestJob)

    args = result |> Map.take([:content, :name, :mime_type]) |> Map.put(:provider, "disk")
    assert {:ok, %{name: "report.md", content: ^markdown}} = CreateDocument.validate_params(args)
  end

  test "supports the default ignore mode on real Office downloads" do
    for {name, extension, expected} <- [
          {"google_drive_docx_export.docx", "docx", nil},
          {"pptx_text_slide.pptx", "pptx", "cobalt compass"},
          {"xlsx_data_table.xlsx", "xlsx", "silver orchard"}
        ] do
      downloaded = File.read!(Path.join(@fixtures, name))

      record = %Record{
        id: extension,
        kind: :file,
        name: name,
        mime_type: MIME.type(extension),
        content: Base.encode64(downloaded),
        attributes: %{"encoding" => "base64"}
      }

      assert {:ok, %{content: markdown}} = convert(record)
      assert String.trim(markdown) != ""
      refute markdown =~ "!["
      if expected, do: assert(markdown =~ expected)
    end
  end

  test "rejects modes before reading converter input" do
    for {name, mode} <- [
          {"letter.docx", "preserve"},
          {"deck.pptx", "preserve"},
          {"book.xlsx", "preserve"},
          {"report.pdf", "ignore"},
          {"report.csv", "ignore"}
        ] do
      record = %Record{id: "file", kind: :file, name: name, content: "not parseable"}

      assert {:error, :unsupported_image_handling} =
               DocumentConversion.convert(%{record: record, image_handling: mode}, %{})
    end
  end

  test "does not redeem an unmaterialized Record or accept arbitrary input types" do
    lazy = %Record{id: "image", kind: :file, name: "report.pdf", materialization_handle: "unused"}

    assert {:error, :materialized_file_required} =
             DocumentConversion.convert(%{record: lazy}, %{})

    image = %{lazy | name: "image.png", content: "not a picture"}

    assert {:error, :unsupported_document_format} =
             DocumentConversion.convert(%{record: image}, %{})

    invalid_encoding = %{lazy | content: "***", attributes: %{"encoding" => "base64"}}

    assert {:error, :invalid_document_encoding} =
             DocumentConversion.convert(%{record: invalid_encoding}, %{})
  end

  test "explicit PDF description fails before invoking Python when configuration is absent" do
    assert {:error, :image_description_unavailable} =
             Pipeline.run("no-such-file.pdf", api_key: "", require_image_descriptions: true)
  end

  test "uses the downloaded MIME type when a provider retains the original file name" do
    record = %Record{
      id: "export",
      kind: :file,
      name: "budget.xlsx",
      mime_type: "text/csv; charset=utf-8",
      content: "Item,Amount\nOrchard,15\n",
      attributes: %{"encoding" => "utf-8"}
    }

    assert {:ok, %{name: "budget.md", content: markdown}} = convert(record)
    assert markdown =~ "| Orchard | 15 |"
  end

  test "round-trips producer UTF-8 downloads through a serialized workflow value" do
    for {mime_type, input, expected} <- [
          {"text/csv", "Name,Count\nÉrable,2\n", "| Érable | 2 |"},
          {"text/markdown", "# Résumé\n", "# Résumé\n"}
        ] do
      assert {:ok, record} =
               Provenance.seal(%Record{
                 id: "export",
                 kind: :file,
                 mime_type: mime_type,
                 content: input,
                 attributes: %{"encoding" => "utf-8"}
               })

      assert {:ok, result} = DownloadDocument.validate_output(%{record: record})
      resumed = result |> Jason.encode!() |> Jason.decode!()
      context = %{node_router: IngestionRouter}

      assert {:ok, %{content: markdown}} =
               Jido.Exec.run(ConvertDocumentToMarkdown, resumed, context)

      assert markdown =~ expected
    end
  end

  test "records nested decode lifecycle without tracing the encoded or decoded payload" do
    parent = self()
    text = "# Confidential title"
    data = Base.encode64(text, padding: false)

    record = %Record{
      id: "notes",
      kind: :file,
      name: "notes.md",
      content: "\n#{data}\n",
      attributes: %{"encoding" => "base64"}
    }

    context = %{
      node_router: IngestionRouter,
      tool_call_id: "convert",
      on_tool_event: &send(parent, &1)
    }

    assert {:ok, %{content: ^text}} =
             Jido.Exec.run(ConvertDocumentToMarkdown, %{record: record}, context)

    assert_received %{kind: :tool_started, tool_name: "decode_base64", data: started}
    assert_received %{kind: :tool_completed, tool_name: "decode_base64", data: completed}
    assert started.parent_id == "convert"
    assert completed.outcome == "succeeded"

    for event <- [started, completed],
        payload <- [text, data],
        do: refute(inspect(event) =~ payload)
  end

  test "ingestion and standalone conversion produce the same CSV Markdown from a binary download" do
    record = %Record{
      id: "shared",
      kind: :file,
      name: "shared.xlsx",
      mime_type: "text/csv",
      content: Base.encode64("Fruit,Count\nÉrable,2\n"),
      attributes: %{"encoding" => "base64"}
    }

    assert {:ok, %{content: markdown}} = convert(record)
    refute Repo.exists?(Document)

    SystemConfigFixtures.seed_embedding_config()
    Req.Test.stub(Client, &Req.Test.json(&1, OpenAIStub.embedding_response(1536)))
    job = IndexingFixtures.queue_download!(record)

    assert {:ok, %Document{content: ^markdown}, %{status: "completed", total_chunks: count}} =
             IndexingFixtures.complete!(job)

    assert count > 0
  end

  test "passes through a Markdown download without a converter or image mode" do
    markdown = "# Notes\n\nSee the [source](https://example.org)."
    record = %Record{id: "notes", kind: :file, name: "notes.markdown", content: markdown}

    assert {:ok, %{name: "notes.md", content: ^markdown}} = convert(record)
  end

  test "rejects oversized input and output before returning a workflow result" do
    record = %Record{
      id: "notes",
      kind: :file,
      name: "notes.md",
      content: :binary.copy("a", 20 * 1024 * 1024 + 1)
    }

    assert {:error, :document_too_large} = DocumentConversion.convert(%{record: record}, %{})

    smaller = %{record | content: binary_part(record.content, 0, 5 * 1024 * 1024 + 1)}
    assert {:error, :markdown_too_large} = DocumentConversion.convert(%{record: smaller}, %{})
  end

  property "preserves and rejects non-map parameters without routing" do
    params =
      StreamData.one_of([
        StreamData.constant(nil),
        StreamData.integer(),
        StreamData.string(:alphanumeric, max_length: 24),
        StreamData.list_of(StreamData.integer(), max_length: 5)
      ])

    check all(params <- params, max_runs: 30) do
      assert {:ok, ^params} = ConvertDocumentToMarkdown.on_before_validate_params(params)

      assert {:error, :materialized_file_required} =
               ConvertDocumentToMarkdown.run(params, %{node_router: Zaq.NodeRouterMock})
    end
  end

  test "requires a Record before dispatching" do
    assert {:error, :materialized_file_required} =
             ConvertDocumentToMarkdown.run(%{}, %{node_router: Zaq.NodeRouterMock})
  end

  test "normalizes non-atom ingestion errors" do
    record = %Record{
      id: "notes",
      kind: :file,
      name: "notes.md",
      mime_type: "text/markdown",
      content: "# Notes"
    }

    actor = %{person_id: "actor-1"}

    Mox.expect(Zaq.NodeRouterMock, :dispatch, fn %Event{
                                                   request: %{record: ^record},
                                                   actor: ^actor,
                                                   next_hop: %Zaq.EventHop{
                                                     destination: :ingestion
                                                   }
                                                 } = event ->
      assert event.opts[:action] == :convert_document_to_markdown
      assert event.opts[:confidential] == true
      %{event | response: {:error, {:converter_failed, "internal detail"}}}
    end)

    assert {:error, :document_conversion_failed} =
             ConvertDocumentToMarkdown.run(
               %{record: record},
               %{node_router: Zaq.NodeRouterMock, actor: actor}
             )
  end

  defp convert(record),
    do:
      Jido.Exec.run(ConvertDocumentToMarkdown, %{record: record}, %{node_router: IngestionRouter})
end
