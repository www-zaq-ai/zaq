defmodule Zaq.Contracts.FolderPath do
  @moduledoc "The path syntax shared by document move requests."

  @max_depth 16

  @doc "Splits a move path into literal names and maps `/` to the source root."
  @spec segments(String.t()) :: {:ok, [String.t()]} | {:error, :invalid_destination_path}
  def segments("/"), do: {:ok, []}

  def segments(path) when is_binary(path) do
    segments = path |> String.trim_leading("/") |> String.split("/", parts: @max_depth + 1)

    if length(segments) > @max_depth or Enum.any?(segments, &invalid_segment?/1),
      do: {:error, :invalid_destination_path},
      else: {:ok, segments}
  end

  defp invalid_segment?(segment) do
    not String.valid?(segment) or String.trim(segment) in ["", ".", ".."] or
      String.contains?(segment, <<0>>)
  end
end
