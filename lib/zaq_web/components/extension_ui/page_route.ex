defmodule ZaqWeb.Components.ExtensionUI.PageRoute do
  @moduledoc """
  Maps registered extension pages to local Back Office URLs. Path and query
  values can address only public scalar parameters declared for that page.
  """

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{UiArgument, UiTarget, UiValue}
  alias ZaqWeb.Components.ExtensionUI.BrowserScalar

  @base "/bo/extensions"
  @page :DECLARATION_ROLE_PAGE
  @max_query_bytes 8192
  @scalar_tags ~w(boolean_value integer_value number_value string_value utc_seconds date_iso)a

  @doc "Resolves request segments and a raw query against the authorized catalog."
  def resolve(catalog, %{"provider" => provider, "path" => [page | path]}, query) do
    with true <- route_segment?(provider) and route_segment?(page),
         {:ok, declaration} <- Map.fetch(catalog.declarations, {provider, @page, page}),
         {:ok, query} <- query_arguments(query),
         {:ok, supplied} <- path_arguments(path, query, declaration.parameters),
         {:ok, arguments} <- typed_arguments(supplied, declaration.parameters) do
      {:ok, declaration.title,
       %UiTarget{provider_id: provider, destination: {:page_id, page}, parameters: arguments}}
    else
      _invalid_page -> :error
    end
  end

  def resolve(_catalog, _params, _query), do: :error

  @doc "Returns a local URL for a previously validated page target."
  def path(%UiTarget{
        provider_id: provider,
        destination: {:page_id, page},
        parameters: parameters
      }) do
    with true <- route_segment?(provider) and route_segment?(page),
         {:ok, query} <- target_query(parameters) do
      segments =
        Enum.map_join([provider, page], "/", fn segment ->
          URI.encode(segment, &URI.char_unreserved?/1)
        end)

      {:ok, @base <> "/" <> segments <> query}
    else
      _invalid_target -> :error
    end
  end

  def path(_target), do: :error

  defp route_segment?(segment) when is_binary(segment) and byte_size(segment) in 1..128 do
    String.valid?(segment) and segment not in [".", ".."] and
      not Regex.match?(~r/[%\/\\\x00-\x1f\x7f]/, segment)
  end

  defp route_segment?(_segment), do: false

  defp query_arguments(nil), do: {:ok, %{}}

  defp query_arguments(query) when is_binary(query) and byte_size(query) <= @max_query_bytes do
    if Regex.match?(~r/%(?![[:xdigit:]]{2})/, query) do
      :error
    else
      query
      |> URI.query_decoder()
      |> Enum.reduce_while({:ok, %{}}, &unique_argument/2)
    end
  end

  defp query_arguments(_query), do: :error

  defp unique_argument({key, value}, {:ok, arguments}) do
    if map_size(arguments) < 32 and not Map.has_key?(arguments, key) do
      {:cont, {:ok, Map.put(arguments, key, value)}}
    else
      {:halt, :error}
    end
  end

  defp path_arguments([], query, _parameters), do: {:ok, query}

  defp path_arguments([segment], query, [%{id: id, required: true}]) do
    if route_segment?(segment) and map_size(query) == 0,
      do: {:ok, %{id => segment}},
      else: :error
  end

  defp path_arguments(_path, _query, _parameters), do: :error

  defp typed_arguments(supplied, parameters) do
    required = for %{id: id, required: true} <- parameters, do: id
    declared = Map.new(parameters, &{&1.id, &1.value_kind})

    if Enum.all?(required, &Map.has_key?(supplied, &1)) do
      convert_arguments(supplied, declared)
    else
      :error
    end
  end

  defp convert_arguments(supplied, declared) do
    Enum.reduce_while(supplied, {:ok, []}, fn {id, raw}, {:ok, arguments} ->
      case BrowserScalar.parse(Map.get(declared, id), raw) do
        {:ok, scalar} ->
          argument = %UiArgument{id: id, value: %UiValue{value: scalar}}
          {:cont, {:ok, [argument | arguments]}}

        :error ->
          {:halt, :error}
      end
    end)
  end

  defp target_query([]), do: {:ok, ""}

  defp target_query(parameters) do
    pairs =
      for %UiArgument{id: id, value: %UiValue{value: {tag, value}}} <- parameters,
          tag in @scalar_tags,
          do: {id, to_string(value)}

    if length(pairs) == length(parameters) do
      query = pairs |> Enum.sort() |> URI.encode_query()
      if byte_size(query) <= @max_query_bytes, do: {:ok, "?" <> query}, else: :error
    else
      :error
    end
  end
end
