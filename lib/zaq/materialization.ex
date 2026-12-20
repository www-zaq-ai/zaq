defmodule Zaq.Materialization do
  @moduledoc """
  Issues and redeems JSON-safe materialization handles.
  """

  use Boundary, top_level?: true, check: [out: false]

  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.MapUtils
  alias Zaq.Materialization.{Handle, Registry}

  @max_nested_materializations 3
  @document_mime_options ["document_mime_type", "export_mime_type"]

  @spec issue(String.t(), map(), keyword()) :: {:ok, String.t()} | {:error, term()}
  defdelegate issue(type, locator, opts \\ []), to: Handle

  @doc "Returns the shared request-time MIME option names for document materializers."
  def document_mime_options, do: @document_mime_options

  @doc "Redeems a signed handle. Trusted callers can set `:materialization_max_bytes` for Disk reads."
  @spec materialize(String.t(), map(), String.t(), map()) ::
          {:ok, map()} | {:error, String.t() | :file_too_large}
  def materialize(
        handle,
        context \\ %{},
        error_prefix \\ "Materialization failed",
        options \\ %{}
      )
      when is_binary(handle) and is_map(context) and is_map(options) do
    materialize_handle(handle, context, error_prefix, 0, options)
  end

  @doc "Downloads content for a signed source Record, retaining its metadata and provenance."
  @spec materialize_record(Record.t(), map(), String.t(), map()) ::
          {:ok, map()} | {:error, term()}
  def materialize_record(
        %Record{kind: :file, materialization_handle: handle} = record,
        context,
        prefix,
        options
      ) do
    with {:ok, claims} <- Provenance.verify(record),
         {:ok, locator} <-
           Handle.verify(handle, Map.get(context, :materialization_handle_opts, [])),
         :ok <- match_source(claims, locator),
         {:ok, %{record: downloaded}} <-
           materialize_verified(locator, context, prefix, 0, options),
         :ok <- match_download(downloaded, locator) do
      record = merge_record(record, downloaded)
      {:ok, %{record: %{record | mime_type: downloaded.mime_type || record.mime_type}}}
    end
  end

  def materialize_record(_record, _context, _prefix, _options),
    do: {:error, :materialized_source_record_required}

  defp match_source(claims, %{type: "disk_document", locator: locator}),
    do: match_locator(claims, "disk", locator)

  defp match_source(claims, %{type: "data_source_document", locator: locator}),
    do: match_locator(claims, locator["provider"], locator)

  defp match_source(_claims, _verified), do: {:error, :download_source_mismatch}

  defp match_download(_record, %{type: "disk_document"}), do: :ok

  defp match_download(record, locator) do
    with {:ok, claims} <- Provenance.verify_ref(record.provenance_ref),
         do: match_source(claims, locator)
  end

  defp match_locator(
         %{"provider" => provider, "config_id" => config, "provider_record_id" => file},
         provider,
         %{"config_id" => locator_config, "file_id" => file}
       )
       when is_binary(provider) and (is_integer(config) or is_binary(config)) and
              (is_integer(locator_config) or is_binary(locator_config)) do
    if to_string(config) == to_string(locator_config),
      do: :ok,
      else: {:error, :download_source_mismatch}
  end

  defp match_locator(_claims, _provider, _locator), do: {:error, :download_source_mismatch}

  defp materialize_handle(_handle, _context, error_prefix, depth, _options)
       when depth >= @max_nested_materializations do
    {:error, "#{error_prefix}: materialization depth exceeded"}
  end

  defp materialize_handle(handle, context, error_prefix, depth, options) do
    handle_opts = Map.get(context, :materialization_handle_opts, [])

    case Handle.verify(handle, handle_opts) do
      {:ok, verified} -> materialize_verified(verified, context, error_prefix, depth, options)
      {:error, reason} -> {:error, "#{error_prefix}: #{format_reason(reason)}"}
    end
  end

  defp materialize_verified(
         %{type: type, locator: locator},
         context,
         error_prefix,
         depth,
         options
       ) do
    case Registry.resolve(type, locator, options) do
      {:ok, handler, locator, options} ->
        case materialize_with_handler(handler, locator, context, options) do
          {:ok, payload} -> normalize_payload(payload, context, error_prefix, depth)
          {:error, :file_too_large} = error -> error
          {:error, reason} -> {:error, "#{error_prefix}: #{format_reason(reason)}"}
          other -> {:error, "#{error_prefix}: unexpected materialize response #{inspect(other)}"}
        end

      {:error, reason} ->
        {:error, "#{error_prefix}: #{format_reason(reason)}"}
    end
  end

  @doc "Validates string-keyed materialization options before calling a registered handler."
  @spec materialize_with_handler(module(), map(), map(), map()) :: {:ok, map()} | {:error, term()}
  def materialize_with_handler(handler, locator, context, options)
      when is_atom(handler) and is_map(locator) and is_map(context) and is_map(options) do
    with {:ok, options} <- validate_options(options, materialization_options(handler)) do
      handler.do_materialize(locator, context, options)
    end
  end

  def materialize_with_handler(_handler, _locator, _context, _options),
    do: {:error, :invalid_materialization_locator}

  defp materialization_options(handler) do
    if Code.ensure_loaded?(handler) and function_exported?(handler, :materialization_options, 0),
      do: handler.materialization_options(),
      else: []
  end

  defp validate_options(options, allowed_options) do
    allowed_options = Enum.map(allowed_options, &to_string/1)

    cond do
      Enum.any?(Map.keys(options), &(not is_binary(&1))) ->
        {:error, :invalid_materialization_options}

      Map.keys(options) -- allowed_options != [] ->
        {:error, :invalid_materialization_options}

      true ->
        {:ok, options}
    end
  end

  defp normalize_payload(%{record: %Record{} = record}, context, prefix, depth),
    do: normalize_record(record, context, prefix, depth)

  defp normalize_payload(%{record: %{} = record}, context, prefix, depth),
    do: normalize_record(record, context, prefix, depth)

  defp normalize_payload(%{"record" => %{} = record}, context, prefix, depth),
    do: normalize_record(record, context, prefix, depth)

  defp normalize_payload(%{content: content} = payload, _context, _prefix, _depth),
    do: normalize_content(content, payload)

  defp normalize_payload(%{"content" => content} = payload, _context, _prefix, _depth),
    do: normalize_content(content, payload)

  defp normalize_payload(other, _context, error_prefix, _depth),
    do: {:error, "#{error_prefix}: unexpected materialize response #{inspect(other)}"}

  defp normalize_content(content, payload) do
    record = %Record{
      id: "materialized",
      kind: :file,
      content: content,
      name: MapUtils.fetch(payload, :name),
      mime_type: MapUtils.fetch(payload, :mime_type)
    }

    {:ok, %{record: put_encoding(record, payload)}}
  end

  defp normalize_record(
         %Record{content: nil, materialization_handle: handle} = record,
         context,
         prefix,
         depth
       )
       when is_binary(handle) do
    with {:ok, %{record: nested}} <-
           materialize_handle(handle, context, prefix, depth + 1, %{}) do
      {:ok, %{record: merge_record(record, nested)}}
    end
  end

  defp normalize_record(%Record{} = record, _context, _prefix, _depth),
    do: {:ok, %{record: clear_handle(record)}}

  defp normalize_record(%{} = map, context, prefix, depth) do
    with {:ok, record} <- Record.from_map(map) do
      normalize_record(record, context, prefix, depth)
    end
  end

  defp merge_record(%Record{} = original, %Record{} = materialized) do
    clear_handle(%{
      original
      | content: materialized.content,
        attributes: merge_encoding(original.attributes, materialized)
    })
  end

  defp clear_handle(%Record{materialization_handle: handle} = record) when is_binary(handle) do
    with {:ok, _claims} <- Provenance.verify(record),
         {:ok, ref} <- Provenance.without_materialization_handle(record.provenance_ref) do
      %{record | materialization_handle: nil, provenance_ref: ref}
    else
      _ -> %{record | materialization_handle: nil}
    end
  end

  defp clear_handle(%Record{} = record), do: %{record | materialization_handle: nil}

  defp put_encoding(%Record{} = record, payload) do
    case encoding(payload) do
      nil -> record
      value -> %{record | attributes: Map.put(record.attributes || %{}, "encoding", value)}
    end
  end

  defp merge_encoding(attrs, materialized) do
    case encoding(materialized) do
      nil -> attrs || %{}
      value -> Map.put(attrs || %{}, "encoding", value)
    end
  end

  defp encoding(%Record{attributes: attrs}), do: encoding_from_attrs(attrs)

  defp encoding(%{} = map) do
    MapUtils.fetch(map, :encoding) || encoding_from_attrs(MapUtils.fetch(map, :attributes))
  end

  defp encoding_from_attrs(attrs) when is_map(attrs),
    do: Map.get(attrs, "encoding") || Map.get(attrs, :encoding)

  defp encoding_from_attrs(_attrs), do: nil

  defp format_reason(reason) when is_binary(reason), do: reason
  defp format_reason(reason), do: inspect(reason)
end
