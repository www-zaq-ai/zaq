defmodule Zaq.Agent.Tools.Sheets.FormatSheetRange do
  @moduledoc """
  Applies or copies cell formatting through the shared Channels boundary.

  Agent, programmatic and workflow callers share this Action. Values and formulas
  remain unchanged. Explicit formatting preserves omitted styles; copying transfers
  formatting between equal-sized ranges in the same spreadsheet. Source-format
  inspection, sheet duplication and restoring previous formatting are outside its contract.
  """

  alias Jido.Action.Tool
  alias Jido.Connect.Google.Sheets.Formatting
  alias Zaq.Agent.Tools.DataSourceTool
  alias Zaq.Contracts.Record

  @description "Apply or copy cell formatting without changing values or formulas. To set specific styles, provide format. To match or copy styles from another range in the same spreadsheet, provide source_range. Always provide range as the destination and exactly one of format or source_range. Both ranges must be sheet-qualified and have matching dimensions. For requests to match existing styles, use source_range rather than inventing formatting. PASTE_FORMAT excludes data validation and does not copy column widths. This tool does not duplicate sheets or restore previous formatting. A failed call does not undo earlier creation or value writes; report partial results accurately."

  @nonempty_string Zoi.string() |> Zoi.regex(~r/\S/u)
  @schema Zoi.object(
            %{
              provider: @nonempty_string,
              spreadsheet_id: @nonempty_string,
              config_id:
                Zoi.string(
                  description:
                    "Optional scoped data source config ID as a positive integer string"
                )
                |> Zoi.refine({__MODULE__, :validate_config_id, []})
                |> Zoi.optional(),
              range:
                Zoi.string(
                  description:
                    "Destination finite sheet-qualified A1 cell or rectangle, e.g. Sheet1!B4 or 'sheet 1 copied'!A1:G1. In copy mode its dimensions must match source_range. Qualify follow-ups with a known tab or inspect_sheet; never assume the first tab.",
                  example: "'sheet 1 copied'!A1:G1"
                ),
              format: Formatting.format_schema() |> Zoi.optional(),
              source_range:
                Zoi.string(
                  description:
                    "Source finite sheet-qualified A1 range in the same spreadsheet. Provide exactly one of source_range or format. To match headers: range=\"'sheet 1 copied'!A1:G1\", source_range=\"Sheet1!A1:G1\". Dimensions must match the destination. Copies cell formatting, excluding data validation and column widths; does not inspect or restore styles.",
                  example: "Sheet1!A1:G1"
                )
                |> Zoi.optional()
            },
            unrecognized_keys: :error,
            description: @description,
            metadata: [
              examples: [
                %{
                  provider: "google_drive",
                  spreadsheet_id: "s1",
                  range: "Sheet1!B4",
                  format: %{background_color: "#FFFF00"}
                },
                %{
                  provider: "google_drive",
                  spreadsheet_id: "s1",
                  range: "'sheet 1 copied'!A1:G1",
                  source_range: "Sheet1!A1:G1"
                }
              ]
            ]
          )
          |> Zoi.refine({__MODULE__, :validate_format_mode, []})
  @output_schema Zoi.object(
                   %{
                     status: Zoi.enum(["formatted"]),
                     record:
                       Record.zoi_type(
                         description:
                           "Spreadsheet Record with destination range, applied field summary and nil content; copying also includes source_range."
                       )
                       |> Zoi.refine({__MODULE__, :validate_spreadsheet_record, []})
                   },
                   unrecognized_keys: :error
                 )

  use Zaq.Engine.Workflows.Action,
    name: "format_sheet_range",
    description: @description,
    schema: @schema,
    output_schema: @output_schema

  @impl Jido.Action
  def on_before_validate_params(params) when is_map(params) do
    {:ok, Tool.convert_params_using_schema(params, schema())}
  end

  def on_before_validate_params(params), do: {:ok, params}

  @impl Jido.Action
  def run(params, context) do
    with {:ok, %{provider: provider} = params} <- validate_params(params) do
      request =
        %{
          "spreadsheet_id" => params.spreadsheet_id,
          "range" => params.range
        }
        |> DataSourceTool.merge_optional(params, [:config_id, :format, :source_range])
        |> DataSourceTool.wrap_request(provider)

      DataSourceTool.dispatch(
        :data_source_sheet_format_range,
        request,
        context,
        "Data source sheet formatting failed",
        &validate_sheet_response/1
      )
    end
  end

  @doc "Validates a supplied data source config ID against the database ID range."
  @spec validate_config_id(String.t(), keyword()) :: :ok | {:error, String.t()}
  def validate_config_id(config_id, _opts) do
    case Integer.parse(config_id) do
      {id, ""} when id > 0 and id <= 9_223_372_036_854_775_807 -> :ok
      _ -> {:error, "expected a positive 64-bit integer string"}
    end
  end

  @doc "Requires exactly one formatting mode before dispatching to the connector."
  @spec validate_format_mode(map(), keyword()) :: :ok | {:error, String.t()}
  def validate_format_mode(params, _opts) do
    if Map.has_key?(params, :format) != Map.has_key?(params, :source_range),
      do: :ok,
      else: {:error, "provide exactly one of format or source_range"}
  end

  @doc "Requires a canonical spreadsheet Record on success."
  @spec validate_spreadsheet_record(term(), keyword()) :: :ok | {:error, String.t()}
  def validate_spreadsheet_record(%Record{kind: :spreadsheet, content: nil}, _opts), do: :ok

  def validate_spreadsheet_record(_, _opts),
    do: {:error, "expected a spreadsheet Record with nil content"}

  defp validate_sheet_response(
         %{status: "formatted", record: %Record{kind: :spreadsheet, content: nil}} = payload
       ),
       do: {:ok, Map.take(payload, [:status, :record])}

  defp validate_sheet_response(_),
    do:
      {:error,
       "Data source sheet formatting failed: expected formatted status and spreadsheet Record"}
end
