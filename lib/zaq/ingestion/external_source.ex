defmodule Zaq.Ingestion.ExternalSource do
  @moduledoc """
  Stable source identifiers for external data-source records.
  """

  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Events.{Helper, TrustedContext}

  @prefix "data_source"

  @spec external?(Record.t()) :: boolean()
  def external?(%Record{} = record) do
    provider = provider(record)

    is_binary(provider) and provider not in ["", "local"] and
      not is_nil(config_id(record))
  end

  @spec provider(Record.t()) :: String.t() | nil
  def provider(%Record{} = record), do: attr(record, "provider") || attr(record, :provider)

  @spec config_id(Record.t()) :: String.t() | nil
  def config_id(%Record{} = record) do
    case attr(record, "config_id") || attr(record, :config_id) do
      nil -> nil
      value -> to_string(value)
    end
  end

  @spec file_id(Record.t()) :: String.t()
  def file_id(%Record{id: id} = record),
    do: to_string(attr(record, "provider_record_id") || attr(record, :provider_record_id) || id)

  @spec source(Record.t()) :: String.t()
  def source(%Record{} = record) do
    Enum.join([@prefix, provider(record), config_id(record), file_id(record)], "/")
  end

  @doc "Parses a canonical source path into the coordinates used by Channels."
  @spec coordinates(String.t()) :: {:ok, {String.t(), String.t(), String.t()}} | :error
  def coordinates(source) when is_binary(source) do
    case String.split(source, "/", parts: 4) do
      [@prefix, provider, config_id, id] when provider != "" and config_id != "" and id != "" ->
        {:ok, {provider, config_id, id}}

      _ ->
        :error
    end
  end

  def coordinates(_source), do: :error

  @doc "Gets a fresh file Record through the source's read-authorization boundary."
  @spec fetch_record(String.t(), map(), :file | :folder) :: {:ok, Record.t()} | {:error, term()}
  def fetch_record(source, context, kind \\ :file) do
    case coordinates(source) do
      {:ok, coordinates} -> fetch_entry(coordinates, context, kind)
      :error -> {:error, :not_found}
    end
  end

  defp fetch_entry({provider, config_id, id} = coordinates, context, kind) do
    params =
      context
      |> Map.take([:required_record_fields])
      |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)
      |> Map.merge(%{"config_id" => config_id, "file_id" => id})

    request = %{provider: provider, params: params}

    :channels
    |> Helper.build_and_dispatch_invoke_event(
      request,
      :data_source_get_file,
      TrustedContext.event_builder_opts(context, event_opts: [confidential: true])
    )
    |> Map.fetch!(:response)
    |> case do
      {:ok, %{record: %Record{kind: ^kind} = record}} ->
        verify_source(record, coordinates)

      {:error, _reason} = error ->
        error

      _ ->
        {:error, :not_found}
    end
  end

  defp verify_source(record, {provider, config_id, id}) do
    with {:ok, %{"provider" => ^provider, "config_id" => config, "provider_record_id" => ^id}} <-
           Provenance.verify(record),
         true <- (is_binary(config) or is_integer(config)) and to_string(config) == config_id do
      identity = %{"provider" => provider, "config_id" => config_id, "provider_record_id" => id}
      {:ok, %{record | attributes: Map.merge(record.attributes || %{}, identity)}}
    else
      _ -> {:error, :not_found}
    end
  end

  @doc "Reads persisted provider coordinates, preserving slashes in the native file identity."
  @spec parse_source(term()) :: {:ok, map()} | {:error, atom()}
  def parse_source(@prefix <> "/" <> _ = source) do
    case coordinates(source) do
      {:ok, {provider, config_id, file_id}} ->
        {:ok, %{provider: provider, config_id: config_id, file_id: file_id}}

      :error ->
        {:error, :invalid_source_reference}
    end
  end

  def parse_source(_source), do: {:error, :not_external_source}

  @spec metadata(Record.t()) :: map()
  def metadata(%Record{} = record) do
    %{
      "provider" => provider(record),
      "provider_config_id" => config_id(record),
      "provider_file_id" => file_id(record),
      "provider_parent_id" => record.parent_id,
      "provider_parent_ids" => record.parent_ids || [],
      "provider_url" => record.url,
      "provider_mime_type" => record.mime_type,
      "provider_name" => record.name
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) or value in ["", []] end)
    |> Map.new()
  end

  defp attr(%Record{attributes: attrs}, key) when is_map(attrs), do: Map.get(attrs, key)
  defp attr(%Record{}, _key), do: nil
end
