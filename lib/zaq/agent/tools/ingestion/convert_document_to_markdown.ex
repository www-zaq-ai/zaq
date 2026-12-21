defmodule Zaq.Agent.Tools.Ingestion.ConvertDocumentToMarkdown do
  @moduledoc """
  Converts a materialized download to Markdown through the Ingestion role.

  Use `DownloadDocument` first. Conversion does not save a file, index the
  document, or resolve any materialization handle.
  """

  alias Jido.Action.Tool
  alias Zaq.Agent.Tools.ActionContract
  alias Zaq.Contracts.Record
  alias Zaq.Ingestion.Events
  alias Zaq.NodeRouter

  use Zaq.Engine.Workflows.Action,
    name: "convert_document_to_markdown",
    description: """
    Convert a downloaded PDF, DOCX, PPTX, XLSX, CSV or Markdown file to Markdown.
    Pass the Record returned by DownloadDocument. PDF describes embedded images.
    Office formats accept describe or ignore (default) for embedded images.
    Description failures return an error. Markdown and CSV take no image mode.
    The returned content can be Markdown or a scoped content reference. Pass
    content unchanged, with name and mime_type, to CreateDocument if asked to save it.
    """,
    schema:
      Zoi.object(%{
        record:
          Record.zoi_type(
            verify_provenance: false,
            metadata: [zaq_alias_content: true],
            description: "Materialized download"
          ),
        image_handling:
          Zoi.string(description: "Optional; PDF: describe; Office: describe or ignore (default)")
          |> Zoi.optional()
      }),
    output_schema:
      Zoi.object(%{
        content: Zoi.string(metadata: [zaq_semantic_type: :document_content]),
        name: Zoi.string(),
        mime_type: Zoi.string(),
        source:
          Zoi.object(%{
            record_id: Zoi.string(),
            name: Zoi.string() |> Zoi.optional(),
            mime_type: Zoi.string() |> Zoi.optional()
          })
      })

  @impl Jido.Action
  def on_before_validate_params(params) when is_map(params),
    do: {:ok, Tool.convert_params_using_schema(params, schema())}

  def on_before_validate_params(params), do: {:ok, params}

  @impl Jido.Action
  def run(%{record: %Record{}} = params, context) do
    event =
      Events.build_convert_document_event(params,
        actor: context[:actor],
        trace:
          Map.take(context, [
            :tool_call_id,
            :tool_invocation_path,
            :on_tool_event,
            :tool_event_sink
          ])
      )

    router = context[:node_router] || NodeRouter

    case router.dispatch(event).response do
      {:ok, markdown} -> {:ok, markdown}
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _ -> {:error, :document_conversion_failed}
    end
  end

  def run(params, context) when is_map(params) do
    case ActionContract.validate(__MODULE__, params) do
      {:ok, %{record: %Record{}} = validated} -> run(validated, context)
      _ -> {:error, :materialized_file_required}
    end
  end

  def run(_params, _context), do: {:error, :materialized_file_required}
end
