defmodule Zaq.Engine.Workflows.ResultCheckpoint do
  @moduledoc """
  Tracks native Records separately from a completed step's JSON results.

  Version 1 mirrors the paths to Records as a tree of JSON object keys and
  stringified list indices. A `true` leaf marks a Record. Only the server-written
  checkpoint column supplies type information; result fields are never tags.
  """

  alias Zaq.Contracts.Record

  @doc "Captures Record locations before the step results are serialized."
  @spec metadata(map()) :: map() | nil
  def metadata(results) do
    case record_locations(results) do
      locations when map_size(locations) > 0 -> %{"version" => 1, "records" => locations}
      _ -> nil
    end
  end

  @doc "Restores marked Records in JSON results read from a completed step."
  @spec restore(map(), map() | nil) :: map()
  def restore(results, %{"version" => 1, "records" => records}) when is_map(records) do
    restore_value(results, records)
  end

  def restore(results, _metadata), do: results

  defp record_locations(%Record{}), do: true

  defp record_locations(values) when is_map(values) and not is_struct(values) do
    locations =
      Enum.reduce(values, %{}, fn {key, value}, locations ->
        put_location(locations, key, value)
      end)

    unique_json_locations(locations, values)
  end

  defp record_locations(values) when is_list(values) do
    values
    |> Enum.with_index()
    |> Enum.reduce(%{}, fn {value, index}, locations ->
      put_location(locations, Integer.to_string(index), value)
    end)
  end

  defp record_locations(_value), do: %{}

  defp put_location(locations, key, value) do
    case record_locations(value) do
      children when map_size(children) == 0 -> locations
      children -> Map.put(locations, key, children)
    end
  end

  defp unique_json_locations(locations, _values) when map_size(locations) == 0, do: %{}

  defp unique_json_locations(locations, values) do
    counts = values |> Map.keys() |> Enum.frequencies_by(&to_string/1)

    # JSONB cannot distinguish keys that serialize to the same spelling.
    for {key, children} <- locations,
        json_key = to_string(key),
        counts[json_key] == 1,
        into: %{} do
      {json_key, children}
    end
  end

  defp restore_value(%{} = value, true) do
    case Record.from_trusted_snapshot(value) do
      {:ok, record} -> record
      {:error, :invalid_record} -> value
    end
  end

  defp restore_value(%{} = values, locations) when is_map(locations) do
    Enum.reduce(locations, values, fn {key, children}, acc ->
      Map.replace_lazy(acc, key, &restore_value(&1, children))
    end)
  end

  defp restore_value(values, locations) when is_list(values) and is_map(locations) do
    Enum.with_index(values, fn value, index ->
      restore_value(value, Map.get(locations, Integer.to_string(index)))
    end)
  end

  defp restore_value(value, _location), do: value
end
