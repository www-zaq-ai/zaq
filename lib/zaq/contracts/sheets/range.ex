defmodule Zaq.Contracts.Sheets.Range do
  @moduledoc "Helpers to normalize and validate A1-style ranges."

  @a1_regex ~r/^[^!]+![A-Z]+\d+(?::[A-Z]+\d+)?$/

  @spec normalize(term()) :: String.t() | nil
  def normalize(value) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed == "", do: nil, else: trimmed
  end

  def normalize(_), do: nil

  @spec valid_a1?(term()) :: boolean()
  def valid_a1?(value) when is_binary(value), do: Regex.match?(@a1_regex, String.trim(value))
  def valid_a1?(_), do: false

  @doc """
  Parses a sheet-qualified finite cell or rectangle into zero-based, exclusive bounds.

  Titles containing spaces, apostrophes or `!` must be quoted, with apostrophes
  doubled inside the quotes. Unqualified, open-ended and reversed ranges fail.
  """
  @spec parse_a1(term()) :: {:ok, map()} | {:error, :invalid_sheet_range}
  def parse_a1(value) when is_binary(value) do
    pattern =
      ~r/\A(?:'((?:[^']|'')+)'|([\p{L}\p{N}_]+))!([A-Z]+)([1-9][0-9]*)(?::([A-Z]+)([1-9][0-9]*))?\z/u

    case Regex.run(pattern, String.trim(value), capture: :all_but_first) do
      [quoted, title, column, row | rest] ->
        [last_column, last_row] = if rest == [], do: [column, row], else: rest
        start_column = column_index(column)
        end_column = column_index(last_column) + 1
        start_row = String.to_integer(row) - 1
        end_row = String.to_integer(last_row)

        if start_column < end_column and start_row < end_row do
          {:ok,
           %{
             sheet_title: if(quoted == "", do: title, else: String.replace(quoted, "''", "'")),
             start_row: start_row,
             end_row: end_row,
             start_column: start_column,
             end_column: end_column
           }}
        else
          {:error, :invalid_sheet_range}
        end

      _ ->
        {:error, :invalid_sheet_range}
    end
  end

  def parse_a1(_), do: {:error, :invalid_sheet_range}

  @doc "Parses finite source and destination ranges with equal row and column counts."
  @spec parse_matching_ranges(term(), term()) :: {:ok, map()} | {:error, atom()}
  def parse_matching_ranges(source_range, destination_range) do
    with {:ok, source} <- parse_a1(source_range),
         {:ok, destination} <- parse_a1(destination_range) do
      if dimensions(source) == dimensions(destination),
        do: {:ok, %{source: source, destination: destination}},
        else: {:error, :sheet_range_dimension_mismatch}
    end
  end

  defp dimensions(bounds),
    do: {bounds.end_row - bounds.start_row, bounds.end_column - bounds.start_column}

  defp column_index(column) do
    column
    |> String.to_charlist()
    |> Enum.reduce(0, fn letter, index -> index * 26 + letter - ?A + 1 end)
    |> Kernel.-(1)
  end
end
