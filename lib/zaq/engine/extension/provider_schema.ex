defmodule Zaq.Engine.Extension.ProviderSchema do
  @moduledoc """
  Bounded, local JSON schema profile for Gateway Action arguments and results.

  A declaration describes data only. It cannot resolve references, run casts,
  add defaults or coerce a business value.
  """

  alias Zaq.Engine.Extension.ActionJson

  @max_exact_integer 9_007_199_254_740_991
  @max_params_bytes 262_144
  @property ~r/\A[a-z][a-z0-9_]{0,63}\z/
  @control ~r/[\x{0000}-\x{001F}\x{007F}-\x{009F}]/u

  @doc "Decodes and checks one bounded object schema."
  def decode(bytes) when is_binary(bytes) and byte_size(bytes) in 1..8_192 do
    with {:ok, %{"type" => "object"} = schema} <- ActionJson.decode_object(bytes, 12),
         {:ok, count} when count <= 128 <- schema_nodes(schema) do
      {:ok, schema}
    else
      _ -> {:error, :invalid_schema}
    end
  end

  def decode(_), do: {:error, :invalid_schema}

  @doc "Checks a JSON value without coercion or injecting defaults."
  def valid?(%{"type" => "object", "properties" => properties, "required" => required}, value)
      when is_map(value) and not is_struct(value) do
    Enum.all?(required, &Map.has_key?(value, &1)) and
      Enum.all?(value, fn {key, item} ->
        case Map.fetch(properties, key) do
          {:ok, schema} -> valid?(schema, item)
          :error -> false
        end
      end)
  end

  def valid?(%{"type" => "array", "items" => items}, value) when is_list(value),
    do: Enum.all?(value, &valid?(items, &1))

  def valid?(%{"type" => "string", "enum" => choices}, value),
    do: value in choices

  def valid?(%{"type" => "string"}, value), do: is_binary(value) and String.valid?(value)

  def valid?(%{"type" => "integer"}, value),
    do: is_integer(value) and abs(value) <= @max_exact_integer

  def valid?(%{"type" => "number"}, value),
    do: is_number(value) and abs(value) <= @max_exact_integer

  def valid?(%{"type" => "boolean"}, value), do: is_boolean(value)
  def valid?(%{"type" => "null"}, value), do: is_nil(value)
  def valid?(_, _), do: false

  @doc "Converts mapped BEAM keys to JSON keys and validates without coercing values."
  def prepare_params(schema, params) do
    with {:ok, json} <- ActionJson.encode(params, 32, @max_params_bytes),
         {:ok, normalized} <- ActionJson.decode_object(json, 32),
         true <- valid?(schema, normalized) do
      {:ok, normalized}
    else
      _ -> {:error, :invalid_argument}
    end
  end

  @doc "Canonical structural contract; display text and set ordering do not change a version."
  def contract(%{"type" => "object", "properties" => properties, "required" => required} = schema) do
    schema
    |> Map.delete("description")
    |> Map.put("properties", Map.new(properties, fn {key, child} -> {key, contract(child)} end))
    |> Map.put("required", Enum.sort(required))
  end

  def contract(%{"type" => "array", "items" => child} = schema),
    do: schema |> Map.delete("description") |> Map.put("items", contract(child))

  def contract(%{"enum" => choices} = schema),
    do: schema |> Map.delete("description") |> Map.put("enum", Enum.sort(choices))

  def contract(schema), do: Map.delete(schema, "description")

  @doc "Checks a bounded plain-text field without altering its spelling."
  def text?(value, limit) do
    is_binary(value) and byte_size(value) in 1..limit and String.valid?(value) and
      String.trim(value) != "" and not Regex.match?(@control, value)
  end

  defp schema_nodes(
         %{
           "type" => "object",
           "properties" => fields,
           "required" => required,
           "additionalProperties" => false
         } = schema
       )
       when is_map(fields) and map_size(fields) <= 64 and is_list(required) and
              length(required) <= 64 do
    if keywords?(schema, ~w(type properties required additionalProperties)) and
         Enum.all?(Map.keys(fields), &Regex.match?(@property, &1)) and
         Enum.uniq(required) == required and Enum.all?(required, &Map.has_key?(fields, &1)) do
      count_children(Map.values(fields))
    else
      :error
    end
  end

  defp schema_nodes(%{"type" => "array", "items" => items} = schema) do
    if keywords?(schema, ~w(type items)), do: count_children([items]), else: :error
  end

  defp schema_nodes(%{"type" => "string", "enum" => choices} = schema)
       when is_list(choices) and length(choices) in 1..64 do
    if keywords?(schema, ~w(type enum)) and Enum.uniq(choices) == choices and
         Enum.all?(choices, &text?(&1, 128)),
       do: {:ok, 1},
       else: :error
  end

  defp schema_nodes(%{"type" => type} = schema)
       when type in ~w(string number integer boolean null) do
    if keywords?(schema, ["type"]), do: {:ok, 1}, else: :error
  end

  defp schema_nodes(_), do: :error

  defp keywords?(schema, allowed) do
    case Map.pop(schema, "description") do
      {description, fields} when map_size(fields) == length(allowed) ->
        Enum.all?(allowed, &Map.has_key?(fields, &1)) and
          (not Map.has_key?(schema, "description") or text?(description, 256))

      _ ->
        false
    end
  end

  defp count_children(children) do
    Enum.reduce_while(children, {:ok, 1}, fn child, {:ok, total} ->
      case schema_nodes(child) do
        {:ok, count} when total + count <= 128 -> {:cont, {:ok, total + count}}
        _ -> {:halt, :error}
      end
    end)
  end
end
