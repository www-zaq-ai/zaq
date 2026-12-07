defmodule Zaq.Channels.JidoConnectBridge.FieldNormalization do
  @moduledoc """
  Provider/action/field normalization adapter for jido_connect bridge params.

  This layer keeps ZAQ-side normalization isolated from connector internals so
  it can be removed or narrowed when connectors provide equivalent behavior.
  """

  alias Zaq.Contracts.Sheets.Range

  @cell_format_paths %{
    "background_color" => ["backgroundColorStyle"],
    "text_color" => ["textFormat", "foregroundColorStyle"],
    "bold" => ["textFormat", "bold"],
    "italic" => ["textFormat", "italic"],
    "font_size" => ["textFormat", "fontSize"],
    "font_family" => ["textFormat", "fontFamily"],
    "horizontal_alignment" => ["horizontalAlignment"],
    "vertical_alignment" => ["verticalAlignment"],
    "wrap_strategy" => ["wrapStrategy"],
    "number_format" => ["numberFormat"]
  }
  @border_edges %{
    "top" => "top",
    "bottom" => "bottom",
    "left" => "left",
    "right" => "right",
    "inner_horizontal" => "innerHorizontal",
    "inner_vertical" => "innerVertical"
  }
  @format_enums %{
    "horizontal_alignment" => ~w(LEFT CENTER RIGHT),
    "vertical_alignment" => ~w(TOP MIDDLE BOTTOM),
    "wrap_strategy" => ~w(OVERFLOW_CELL LEGACY_WRAP CLIP WRAP),
    "type" => ~w(TEXT NUMBER PERCENT CURRENCY DATE TIME DATE_TIME SCIENTIFIC),
    "style" => ~w(NONE DOTTED DASHED SOLID SOLID_MEDIUM SOLID_THICK DOUBLE)
  }

  @doc """
  Compiles explicit styles or a same-spreadsheet format copy into a Sheets batch request.

  Omitted styles remain unchanged, including nested number-format properties and
  border edges. Accepts atom or JSON keys; only generated requests and spreadsheet
  identity are forwarded. Exactly one of format or source_range is required.
  Copying requires a resolved source sheet ID and matching finite dimensions.
  PASTE_FORMAT excludes data validation and column widths.
  """
  @spec format_sheet_request(term(), term()) :: {:ok, map()} | {:error, term()}
  def format_sheet_request(params, sheet_id), do: format_sheet_request(params, sheet_id, nil)

  @doc "Compiles formatting with the resolved destination and optional source sheet IDs."
  @spec format_sheet_request(term(), term(), term()) :: {:ok, map()} | {:error, term()}
  def format_sheet_request(params, sheet_id, source_sheet_id)
      when is_map(params) and is_integer(sheet_id) and sheet_id >= 0 do
    with spreadsheet_id when is_binary(spreadsheet_id) and byte_size(spreadsheet_id) > 0 <-
           field(params, :spreadsheet_id),
         {:ok, requests} <- formatting_requests(params, sheet_id, source_sheet_id) do
      {:ok, %{"spreadsheet_id" => spreadsheet_id, "requests" => requests}}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_spreadsheet_id}
    end
  end

  def format_sheet_request(_, _, _), do: {:error, :invalid_sheet_format_request}

  defp formatting_requests(params, sheet_id, source_sheet_id) do
    case {field_present?(params, :format), field_present?(params, :source_range)} do
      {true, false} -> explicit_format_requests(params, sheet_id)
      {false, true} -> copy_format_requests(params, sheet_id, source_sheet_id)
      _ -> {:error, :invalid_sheet_format_mode}
    end
  end

  defp explicit_format_requests(params, sheet_id) do
    with {:ok, bounds} <- Range.parse_a1(field(params, :range)),
         {:ok, format} <-
           format_object(field(params, :format), Map.keys(@cell_format_paths) ++ ["borders"]),
         {:ok, cell_format, masks, borders} <- compile_format(format) do
      grid = grid_range(bounds, sheet_id)
      {:ok, cell_format_requests(grid, cell_format, masks) ++ border_requests(grid, borders)}
    end
  end

  defp copy_format_requests(params, sheet_id, source_sheet_id)
       when is_integer(source_sheet_id) and source_sheet_id >= 0 do
    with {:ok, bounds} <-
           Range.parse_matching_ranges(field(params, :source_range), field(params, :range)) do
      {:ok,
       [
         %{
           "copyPaste" => %{
             "source" => grid_range(bounds.source, source_sheet_id),
             "destination" => grid_range(bounds.destination, sheet_id),
             "pasteType" => "PASTE_FORMAT"
           }
         }
       ]}
    end
  end

  defp copy_format_requests(_, _, _), do: {:error, :invalid_source_sheet_id}

  defp grid_range(bounds, sheet_id) do
    %{
      "sheetId" => sheet_id,
      "startRowIndex" => bounds.start_row,
      "endRowIndex" => bounds.end_row,
      "startColumnIndex" => bounds.start_column,
      "endColumnIndex" => bounds.end_column
    }
  end

  defp field_present?(params, key),
    do: Map.has_key?(params, key) or Map.has_key?(params, Atom.to_string(key))

  defp field(params, key), do: Map.get(params, key, Map.get(params, Atom.to_string(key)))

  defp format_object(value, allowed) when is_map(value) and map_size(value) > 0 do
    Enum.reduce_while(value, {:ok, %{}}, fn {key, entry}, {:ok, acc} ->
      key = if is_atom(key), do: Atom.to_string(key), else: key

      if key in allowed and not is_nil(entry) and not Map.has_key?(acc, key) do
        {:cont, {:ok, Map.put(acc, key, entry)}}
      else
        {:halt, {:error, :invalid_sheet_format}}
      end
    end)
  end

  defp format_object(_, _), do: {:error, :invalid_sheet_format}

  defp compile_format(format) do
    Enum.reduce_while(format, {:ok, %{}, [], %{}}, fn {key, value}, {:ok, cell, masks, borders} ->
      case compile_format_field(key, value) do
        {:ok, :borders, edges} ->
          {:cont, {:ok, cell, masks, edges}}

        {:ok, converted, paths} ->
          path = Map.fetch!(@cell_format_paths, key)
          cell = put_format_path(cell, path, converted)
          masks = Enum.map(paths, &Enum.join(["userEnteredFormat" | path] ++ &1, ".")) ++ masks
          {:cont, {:ok, cell, masks, borders}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
  end

  defp compile_format_field("borders", value) do
    with {:ok, edges} <- format_object(value, Map.keys(@border_edges)),
         {:ok, borders} <- compile_borders(edges) do
      {:ok, :borders, borders}
    end
  end

  defp compile_format_field("number_format", value) do
    with {:ok, number} <- format_object(value, ["type", "pattern"]),
         {:ok, type} <- format_value("type", Map.get(number, "type")),
         :ok <- validate_pattern(number) do
      {:ok, Map.put(number, "type", type), Enum.map(Map.keys(number), &[&1])}
    end
  end

  defp compile_format_field(key, value) do
    with {:ok, converted} <- format_value(key, value), do: {:ok, converted, [[]]}
  end

  defp compile_borders(edges) do
    Enum.reduce_while(edges, {:ok, %{}}, fn {edge, value}, {:ok, acc} ->
      with {:ok, border} <- format_object(value, ["style", "color"]),
           {:ok, style} <- format_value("style", Map.get(border, "style")),
           {:ok, color} <- border_color(border) do
        {:cont,
         {:ok,
          Map.put(acc, Map.fetch!(@border_edges, edge), Map.merge(%{"style" => style}, color))}}
      else
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp border_color(%{"color" => color}) do
    with {:ok, color_style} <- color_style(color), do: {:ok, %{"colorStyle" => color_style}}
  end

  defp border_color(_), do: {:ok, %{}}

  defp validate_pattern(%{"pattern" => pattern}) when not is_binary(pattern),
    do: {:error, :invalid_sheet_format}

  defp validate_pattern(_), do: :ok

  defp format_value(key, value) when key in ["background_color", "text_color"],
    do: color_style(value)

  defp format_value(key, value) when key in ["bold", "italic"] and is_boolean(value),
    do: {:ok, value}

  defp format_value("font_size", value) when is_integer(value) and value > 0, do: {:ok, value}

  defp format_value("font_family", value) when is_binary(value) do
    if String.trim(value) != "", do: {:ok, value}, else: {:error, :invalid_sheet_format}
  end

  defp format_value(key, value) do
    if value in Map.get(@format_enums, key, []),
      do: {:ok, value},
      else: {:error, :invalid_sheet_format}
  end

  defp color_style(value) when is_binary(value) do
    if Regex.match?(~r/\A#[0-9A-Fa-f]{6}\z/, value) do
      <<?#, red::binary-size(2), green::binary-size(2), blue::binary-size(2)>> = value

      {:ok,
       %{
         "rgbColor" => %{
           "red" => String.to_integer(red, 16) / 255,
           "green" => String.to_integer(green, 16) / 255,
           "blue" => String.to_integer(blue, 16) / 255
         }
       }}
    else
      {:error, :invalid_sheet_format}
    end
  end

  defp color_style(_), do: {:error, :invalid_sheet_format}

  defp put_format_path(format, [key], value), do: Map.put(format, key, value)

  defp put_format_path(format, [key | rest], value),
    do: Map.put(format, key, put_format_path(Map.get(format, key, %{}), rest, value))

  defp cell_format_requests(_grid, cell_format, _masks) when map_size(cell_format) == 0, do: []

  defp cell_format_requests(grid, cell_format, masks) do
    [
      %{
        "repeatCell" => %{
          "range" => grid,
          "cell" => %{"userEnteredFormat" => cell_format},
          "fields" => masks |> Enum.sort() |> Enum.join(",")
        }
      }
    ]
  end

  defp border_requests(_grid, borders) when map_size(borders) == 0, do: []
  defp border_requests(grid, borders), do: [%{"updateBorders" => Map.put(borders, "range", grid)}]

  @spec normalize_all(atom() | String.t(), String.t() | nil, map()) :: map()
  def normalize_all(provider, action_id, fields_map) when is_map(fields_map) do
    Enum.reduce(fields_map, %{}, fn {field, value}, acc ->
      {normalized_field, normalized_value} =
        normalize_entry(provider, action_id, fields_map, field, value)

      if is_nil(normalized_field) do
        acc
      else
        Map.put(acc, normalized_field, normalized_value)
      end
    end)
  end

  defp normalize_entry(provider, action_id, fields_map, field, value)

  defp normalize_entry(provider, action_id, fields_map, field, value)
       when field in [:parent_id, "parent_id"] do
    cond do
      not google_drive_create_action?(provider, action_id) ->
        {field, value}

      map_has_parents?(fields_map) ->
        {nil, nil}

      parent_id = normalize_parent_id(value) ->
        {normalize_parents_key(field), [parent_id]}

      true ->
        {nil, nil}
    end
  end

  defp normalize_entry(provider, action_id, fields_map, field, value)
       when field in [:export_mime_type, "export_mime_type"] and is_binary(value) do
    if google_drive_export_file_action?(provider, action_id) and
         not map_has_mime_type?(fields_map) do
      {normalize_mime_key(field), value}
    else
      {field, value}
    end
  end

  defp normalize_entry(provider, action_id, _fields_map, field, value) do
    {field, normalize(provider, action_id, field, value)}
  end

  @spec normalize(atom() | String.t(), String.t() | nil, atom() | String.t(), any()) :: any()
  def normalize(provider, action_id, field, value)

  def normalize(provider, action_id, field, value)
      when field in [:query, "query", :q, "q"] and is_binary(value) do
    if google_drive_list_files_action?(provider, action_id) and plain_text_query?(value) do
      "name contains '#{escape_query_value(value)}'"
    else
      value
    end
  end

  def normalize(_provider, _action_id, _field, value), do: value

  defp google_drive_list_files_action?(provider, action_id) do
    provider_match? = to_string(provider) in ["google_drive", "google", "google.drive"]
    provider_match? and action_id == "google.drive.files.list"
  end

  defp google_drive_export_file_action?(provider, action_id) do
    provider_match? = to_string(provider) in ["google_drive", "google", "google.drive"]
    provider_match? and action_id == "google.drive.file.export"
  end

  defp google_drive_create_action?(provider, action_id) do
    provider_match? = to_string(provider) in ["google_drive", "google", "google.drive"]

    provider_match? and
      action_id in [
        "google.drive.file.create",
        "google.drive.file.upload",
        "google.drive.folder.create"
      ]
  end

  defp normalize_mime_key(field) when is_atom(field), do: :mime_type
  defp normalize_mime_key(_field), do: "mime_type"

  defp normalize_parents_key(field) when is_atom(field), do: :parents
  defp normalize_parents_key(_field), do: "parents"

  defp normalize_parent_id(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      parent_id -> parent_id
    end
  end

  defp normalize_parent_id(_value), do: nil

  defp map_has_mime_type?(fields_map) when is_map(fields_map) do
    Map.has_key?(fields_map, :mime_type) or Map.has_key?(fields_map, "mime_type")
  end

  defp map_has_parents?(fields_map) when is_map(fields_map) do
    Map.has_key?(fields_map, :parents) or Map.has_key?(fields_map, "parents")
  end

  defp plain_text_query?(query) when is_binary(query) do
    trimmed = String.trim(query)

    trimmed != "" and not drive_dsl_query?(trimmed)
  end

  defp drive_dsl_query?(query) when is_binary(query) do
    lowered = String.downcase(query)

    Enum.any?(
      [
        " contains ",
        " in parents",
        " and ",
        " or ",
        " not ",
        "mimeType",
        "trashed",
        "modifiedTime",
        "createdTime",
        "="
      ],
      &String.contains?(lowered, String.downcase(&1))
    )
  end

  defp escape_query_value(value) when is_binary(value), do: String.replace(value, "'", "\\'")
end
