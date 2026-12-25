defmodule Zaq.Engine.Workflows.ResultCheckpoint do
  @moduledoc """
  Tracks native Records separately from a completed step's JSON results.

  Version 1 records paths to native Records and flags output keys that collide
  during JSON serialization. Only the server-written checkpoint supplies type
  information; result fields are never tags.
  """

  alias Zaq.Contracts.Record

  @terminal_bookkeeping [:__cascade__, "__cascade__", :__map_index__, "__map_index__"]

  @doc "Captures information that JSON serialization would otherwise lose."
  @spec metadata(term()) :: map() | nil
  def metadata(results) when is_map(results) do
    records = record_locations(results)

    case terminal_output(results, nil) do
      {:error, {:ambiguous_terminal_output_key, key}} ->
        %{"version" => 1, "records" => records, "ambiguous_output_key" => key}

      _output when map_size(records) > 0 ->
        %{"version" => 1, "records" => records}

      _output ->
        nil
    end
  end

  def metadata(_results), do: nil

  @doc "Returns a caller-facing step result after removing executor bookkeeping."
  def terminal_output(_results, %{"ambiguous_output_key" => key}),
    do: {:error, {:ambiguous_terminal_output_key, key}}

  def terminal_output(results, _metadata) do
    results
    |> Map.drop(@terminal_bookkeeping)
    |> normalize_output()
  end

  defp normalize_output(%Record{} = record), do: {:ok, record}

  defp normalize_output(values) when is_map(values) and not is_struct(values) do
    Enum.reduce_while(values, {:ok, %{}}, fn {key, value}, {:ok, normalized} ->
      key = to_string(key)

      with false <- Map.has_key?(normalized, key),
           {:ok, value} <- normalize_output(value) do
        {:cont, {:ok, Map.put(normalized, key, value)}}
      else
        true -> {:halt, {:error, {:ambiguous_terminal_output_key, key}}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp normalize_output(values) when is_list(values) do
    Enum.reduce_while(values, {:ok, []}, fn value, {:ok, normalized} ->
      case normalize_output(value) do
        {:ok, value} -> {:cont, {:ok, [value | normalized]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, normalized} -> {:ok, Enum.reverse(normalized)}
      error -> error
    end
  end

  defp normalize_output(value), do: {:ok, value}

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
