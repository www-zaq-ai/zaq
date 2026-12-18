defmodule Zaq.Agent.Tools.DataSource.DownloadDocument do
  @moduledoc """
  ReAct tool: materializes Record content.

  Pass the `record` from GetDocument to preserve its metadata and provenance,
  or pass only its `materialization_handle` to retrieve content as before.

  Delegates to Channels through `NodeRouter.dispatch/1`.
  """

  @schema Zoi.object(
            %{
              record:
                Zaq.Contracts.Record.zoi_type(
                  description: "Signed source Record from GetDocument"
                )
                |> Zoi.optional(),
              materialization_handle:
                Zaq.Materialization.Handle.zoi_type(
                  description:
                    "Signed materialization handle returned by any supported unmaterialized Record, including data-source documents and communication-channel attachments."
                )
                |> Zoi.optional(),
              document_mime_type:
                Zoi.string(
                  description:
                    "Optional source MIME type of the provider document. Used for automatic export type decision."
                )
                |> Zoi.optional(),
              export_mime_type:
                Zoi.string(
                  description:
                    "Optional target MIME type to request provider export when supported."
                )
                |> Zoi.optional()
            },
            unrecognized_keys: :preserve
          )
          |> Zoi.refine({__MODULE__, :validate_input_mode, []})

  @output_schema Zoi.object(
                   %{
                     record:
                       Zaq.Contracts.Record.zoi_type(
                         verify_provenance: false,
                         metadata: [zaq_alias_content: true],
                         description: "Normalized record including document content"
                       )
                       |> Zoi.optional()
                   },
                   unrecognized_keys: :preserve
                 )

  use Zaq.Engine.Workflows.Action,
    name: "download_document",
    output_schema: @output_schema,
    description: """
    Materialize a record to retrieve its full content.

    Handles can materialize any supported Record, including data-source documents and
    communication-channel attachments. Data-source handles are bearer capabilities that are
    disclosed only on Records the actor was authorized to read.
    Optional MIME fields control source/export representation only; they are not identity or
    authorization inputs.

    Pass the whole Record from GetDocument to keep its filename, source identity,
    and signed ancestry alongside the downloaded content.
    Pass any returned document content reference unchanged to the next tool.
    """,
    schema: @schema

  alias Jido.Action.Tool
  alias Zaq.Agent.Tools.ActionContract
  alias Zaq.Contracts.Record
  alias Zaq.Helpers
  alias Zaq.Materialization

  @impl Jido.Action

  def on_before_validate_params(params) when is_map(params),
    do: {:ok, Tool.convert_params_using_schema(params, schema())}

  def on_before_validate_params(params), do: {:ok, params}

  @doc false
  def validate_input_mode(params, _opts \\ [])

  def validate_input_mode(params, _opts) when is_map(params) do
    has_handle? =
      not Helpers.blank?(
        Map.get(params, :materialization_handle) || Map.get(params, "materialization_handle")
      )

    has_record? = not is_nil(Map.get(params, :record) || Map.get(params, "record"))
    validate_input_mode_flags(has_handle?, has_record?)
  end

  def validate_input_mode(_params, _opts),
    do: {:error, "download_document input must be an object"}

  defp validate_input_mode_flags(true, false), do: :ok
  defp validate_input_mode_flags(false, true), do: :ok
  defp validate_input_mode_flags(false, false), do: {:error, "provide materialization_handle"}

  defp validate_input_mode_flags(true, true),
    do: {:error, "provide either record or materialization_handle"}

  @impl Jido.Action

  def run(%{record: %Record{} = record} = params, context) do
    Materialization.materialize_record(
      record,
      context,
      "Record materialization failed",
      materialization_options(params)
    )
  end

  def run(%{materialization_handle: handle} = params, context) when is_binary(handle) do
    Materialization.materialize(
      handle,
      context,
      "Record materialization failed",
      params |> materialization_options() |> request_indexing_fields(context)
    )
  end

  def run(params, context)
      when is_map(params) and (is_map_key(params, :record) or is_map_key(params, "record")) do
    case ActionContract.validate(__MODULE__, params) do
      {:ok, %{record: %Record{}} = validated} -> run(validated, context)
      _ -> {:error, :invalid_download_record}
    end
  end

  def run(_params, _context),
    do: {:error, "Provide materialization_handle"}

  defp request_indexing_fields(options, %{include_indexing_metadata: true}) do
    Map.put(options, "required_record_fields", ~w(name url source_mime_type parents))
  end

  defp request_indexing_fields(options, _context), do: options

  defp materialization_options(params) do
    %{}
    |> put_if_present(
      "document_mime_type",
      Map.get(params, :document_mime_type) || Map.get(params, "document_mime_type")
    )
    |> put_if_present(
      "export_mime_type",
      Map.get(params, :export_mime_type) || Map.get(params, "export_mime_type")
    )
    |> Map.reject(fn {_key, value} -> Helpers.blank?(value) end)
  end

  defp put_if_present(map, _key, nil), do: map
  defp put_if_present(map, key, value), do: Map.put(map, key, value)
end
