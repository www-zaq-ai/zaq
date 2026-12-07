defmodule Zaq.Agent.Tools.Sheets.FormatSheetRange do
  @moduledoc """
  Applies or copies cell formatting through the shared Channels boundary.

  Agent, programmatic and workflow callers share this Action. Values and formulas
  remain unchanged. Explicit formatting preserves omitted styles; copying transfers
  formatting between equal-sized ranges in the same spreadsheet. Source-format
  inspection, sheet duplication and restoring previous formatting are outside its contract.
  """

  alias Jido.Action.Tool
  alias Zaq.Agent.Tools.DataSourceTool
  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Sheets.Range

  @description "Apply or copy cell formatting without changing values or formulas. To set specific styles, provide format. To match or copy styles from another range in the same spreadsheet, provide source_range. Always provide range as the destination and exactly one of format or source_range. Both ranges must be sheet-qualified and have matching dimensions. For requests to match existing styles, use source_range rather than inventing formatting. PASTE_FORMAT excludes data validation and does not copy column widths. This tool does not duplicate sheets or restore previous formatting. A failed call does not undo earlier creation or value writes; report partial results accurately."

  @color Zoi.string(description: "RGB hex color, for example #FFFF00.")
         |> Zoi.length(7)
         |> Zoi.regex(~r/^#[0-9A-Fa-f]{6}$/)
  @nonempty_string Zoi.string() |> Zoi.regex(~r/\S/u)
  @border Zoi.object(
            %{
              style:
                Zoi.enum(~w(NONE DOTTED DASHED SOLID SOLID_MEDIUM SOLID_THICK DOUBLE),
                  description: "Border style; NONE clears only this named edge."
                ),
              color: @color |> Zoi.optional()
            },
            unrecognized_keys: :error
          )
  @borders Zoi.object(
             %{
               top: @border |> Zoi.optional(),
               bottom: @border |> Zoi.optional(),
               left: @border |> Zoi.optional(),
               right: @border |> Zoi.optional(),
               inner_horizontal: @border |> Zoi.optional(),
               inner_vertical: @border |> Zoi.optional()
             },
             unrecognized_keys: :error
           )
           |> Zoi.refine({__MODULE__, :validate_nonempty_format, []})
  @number_format Zoi.object(
                   %{
                     type:
                       Zoi.enum(~w(TEXT NUMBER PERCENT CURRENCY DATE TIME DATE_TIME SCIENTIFIC)),
                     pattern:
                       Zoi.string(
                         description:
                           "Optional display pattern, for example 0.00; omission preserves the current pattern."
                       )
                       |> Zoi.optional()
                   },
                   unrecognized_keys: :error
                 )
  @format Zoi.object(
            %{
              background_color: @color |> Zoi.optional(),
              text_color: @color |> Zoi.optional(),
              bold:
                Zoi.boolean(description: "Explicit false removes bold; omission preserves it.")
                |> Zoi.optional(),
              italic:
                Zoi.boolean(description: "Explicit false removes italic; omission preserves it.")
                |> Zoi.optional(),
              font_size:
                Zoi.integer(description: "Positive font size in points, for example 12.")
                |> Zoi.gt(0)
                |> Zoi.optional(),
              font_family:
                Zoi.string(description: "Nonempty font family, for example Arial.")
                |> Zoi.regex(~r/\S/u)
                |> Zoi.optional(),
              horizontal_alignment: Zoi.enum(~w(LEFT CENTER RIGHT)) |> Zoi.optional(),
              vertical_alignment: Zoi.enum(~w(TOP MIDDLE BOTTOM)) |> Zoi.optional(),
              wrap_strategy: Zoi.enum(~w(OVERFLOW_CELL LEGACY_WRAP CLIP WRAP)) |> Zoi.optional(),
              number_format: @number_format |> Zoi.optional(),
              borders: @borders |> Zoi.optional()
            },
            unrecognized_keys: :error,
            description:
              "Explicit styles; provide only when source_range is omitted. Highlight example: range=Sheet1!B4, format={background_color: '#FFFF00'}. Omitted styles remain unchanged.",
            example: %{background_color: "#FFFF00"}
          )
          |> Zoi.refine({__MODULE__, :validate_nonempty_format, []})
  @schema Zoi.object(
            %{
              provider: @nonempty_string,
              spreadsheet_id: @nonempty_string,
              config_id: @nonempty_string |> Zoi.optional(),
              range:
                Zoi.string(
                  description:
                    "Destination finite sheet-qualified A1 cell or rectangle, e.g. Sheet1!B4 or 'sheet 1 copied'!A1:G1. In copy mode its dimensions must match source_range. Qualify follow-ups with a known tab or inspect_sheet; never assume the first tab.",
                  example: "'sheet 1 copied'!A1:G1"
                )
                |> Zoi.refine({__MODULE__, :validate_range, []}),
              format: @format |> Zoi.optional(),
              source_range:
                Zoi.string(
                  description:
                    "Source finite sheet-qualified A1 range in the same spreadsheet. Provide exactly one of source_range or format. To match headers: range=\"'sheet 1 copied'!A1:G1\", source_range=\"Sheet1!A1:G1\". Dimensions must match the destination. Copies cell formatting, excluding data validation and column widths; does not inspect or restore styles.",
                  example: "Sheet1!A1:G1"
                )
                |> Zoi.refine({__MODULE__, :validate_range, []})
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

  @doc "Rejects empty format objects so omissions never become implicit reset operations."
  @spec validate_nonempty_format(map(), keyword()) :: :ok | {:error, String.t()}
  def validate_nonempty_format(format, _opts) do
    if map_size(format) > 0, do: :ok, else: {:error, "supply at least one explicit style"}
  end

  @doc "Requires the finite, qualified range grammar owned by Sheets.Range."
  @spec validate_range(String.t(), keyword()) :: :ok | {:error, String.t()}
  def validate_range(range, _opts) do
    case Range.parse_a1(range) do
      {:ok, _} -> :ok
      {:error, _} -> {:error, "range must be a finite, sheet-qualified A1 cell or rectangle"}
    end
  end

  @doc "Requires exactly one formatting mode and equal-sized ranges for copying."
  @spec validate_format_mode(map(), keyword()) :: :ok | {:error, String.t()}
  def validate_format_mode(params, _opts) do
    case {Map.has_key?(params, :format), Map.has_key?(params, :source_range)} do
      {true, false} ->
        :ok

      {false, true} ->
        case Range.parse_matching_ranges(params.source_range, params.range) do
          {:ok, _} -> :ok
          {:error, _} -> {:error, "source_range and range must have matching dimensions"}
        end

      _ ->
        {:error, "provide exactly one of format or source_range"}
    end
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
