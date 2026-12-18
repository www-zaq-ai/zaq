defmodule Zaq.Agent.Tools.DataSource.CreateDocument do
  @moduledoc """
  ReAct tool: creates a document on a datasource provider.

  Delegates to Channels through `NodeRouter.dispatch/1`.
  """

  alias Jido.Action.Tool
  alias Zaq.Agent.Tools.DataSourceTool
  alias Zaq.Agent.Tools.General.DecodeBase64

  @output_schema Zoi.object(
                   %{
                     record:
                       Zaq.Contracts.Record.zoi_type(
                         description: "Created document metadata record"
                       )
                       |> Zoi.optional()
                   },
                   unrecognized_keys: :preserve
                 )

  use Zaq.Engine.Workflows.Action,
    name: "create_document",
    output_schema: @output_schema,
    description: """
    Create a document on a specific datasource provider.
    Pass any content reference from a previous tool call unchanged.
    Returns provider metadata for the created document.
    """,
    schema:
      Zoi.object(%{
        provider: Zoi.string(description: "Datasource provider key"),
        name: Zoi.string(description: "Document name/title"),
        content:
          Zoi.string(
            description: "Textual content or a scoped document content reference",
            metadata: [zaq_semantic_type: :document_content]
          )
          |> Zoi.optional(),
        path: Zoi.string(description: "Optional provider parent folder path") |> Zoi.optional(),
        parent_id:
          Zoi.string(description: "Optional provider parent identifier") |> Zoi.optional(),
        mime_type: Zoi.string(description: "Optional provider MIME type") |> Zoi.optional(),
        kind:
          Zoi.string(description: "Optional canonical item kind, e.g. folder") |> Zoi.optional(),
        encoding:
          Zoi.string(description: "Optional content encoding, e.g. base64") |> Zoi.optional(),
        config_id:
          Zoi.string(description: "Optional scoped datasource config id") |> Zoi.optional()
      })

  @impl Jido.Action
  def on_before_validate_params(params) when is_map(params),
    do: {:ok, Tool.convert_params_using_schema(params, schema())}

  def on_before_validate_params(params), do: {:ok, params}

  @impl Jido.Action
  def run(%{provider: provider} = params, context) do
    with {:ok, params} <- maybe_decode_content(params) do
      request =
        %{}
        |> DataSourceTool.merge_optional(params, [
          :name,
          :content,
          :path,
          :parent_id,
          :mime_type,
          :kind,
          :encoding,
          :config_id
        ])
        |> DataSourceTool.wrap_request(provider)

      DataSourceTool.dispatch(
        :data_source_create_file,
        request,
        context,
        "Data source document creation failed"
      )
    end
  end

  defp maybe_decode_content(%{encoding: "base64", content: content} = params)
       when is_binary(content) do
    case DecodeBase64.run(%{data: content, variant: "standard"}, %{}) do
      {:ok, %{decoded: decoded}} -> {:ok, %{params | content: decoded, encoding: nil}}
      {:error, reason} -> {:error, "Invalid base64 content: #{reason}"}
    end
  end

  defp maybe_decode_content(params), do: {:ok, params}
end
