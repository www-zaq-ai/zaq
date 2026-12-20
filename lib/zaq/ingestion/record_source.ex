defmodule Zaq.Ingestion.RecordSource do
  @moduledoc """
  Resolves canonical data-source records into content sources usable by ingestion.

  Ingestion receives records from Channels. These helpers fetch metadata and
  child pages, and decode downloaded bytes within the input limit. Channels and
  Storage retain ownership of provider routes and mounted volumes.

  Binary downloads use a safe, lowercase downloaded filename suffix when compatible
  with the downloaded MIME type, or when that MIME is missing, blank, octet-stream
  or unmapped.
  Otherwise the downloaded MIME's canonical suffix wins. Only nonspecific downloaded
  MIME permits fallback to the original filename; unmapped specific types without
  a safe downloaded suffix use `.bin`.
  Original MIME never determines the staged extension. Source metadata stays intact,
  and row/plain-text downloads continue to use Markdown.
  """

  alias Zaq.Agent.Tools.ActionContract
  alias Zaq.Agent.Tools.General.DecodeBase64
  alias Zaq.Contracts.Record
  alias Zaq.Event
  alias Zaq.Ingestion.{ArtifactType, ExternalSource}

  @max_input_bytes 20 * 1024 * 1024

  @doc "Returns the shared decoded-source limit in bytes."
  def max_input_bytes, do: @max_input_bytes

  @doc "Checks materialized input size before staging or decoding it."
  def check_input_size(%Record{content: nil}), do: :ok

  def check_input_size(%Record{content: content} = record) when is_binary(content) do
    check_download_size(content, download_encoding(record), @max_input_bytes)
  end

  @doc """
  Reads text or decodes standard Base64 within the configured byte limit.
  """
  @spec download_bytes(Record.t(), pos_integer(), map()) :: {:ok, binary()} | {:error, atom()}
  def download_bytes(%Record{content: content} = record, max_bytes, context)
      when is_binary(content) do
    encoding = download_encoding(record)

    with :ok <- check_download_size(content, encoding, max_bytes),
         do: decode_download(content, encoding, max_bytes, context)
  end

  defp decode_download(content, "base64", max_bytes, context) do
    with {:ok, bytes} <- decode_base64(content, context),
         :ok <- check_size(bytes, max_bytes),
         do: {:ok, bytes}
  end

  defp decode_download(content, encoding, _max_bytes, _context) when encoding in [nil, "utf-8"],
    do: {:ok, content}

  defp decode_download(_content, _encoding, _max_bytes, _context),
    do: {:error, :invalid_document_encoding}

  defp check_download_size(content, "base64", max_bytes),
    do: check_size(content, div(max_bytes + 2, 3) * 4)

  defp check_download_size(content, _encoding, max_bytes), do: check_size(content, max_bytes)

  defp download_encoding(record), do: attr(record, "encoding") || attr(record, :encoding)

  defp decode_base64(content, context) do
    case ActionContract.execute(DecodeBase64, %{data: content, variant: "standard"}, context,
           trace_payload: false
         ) do
      {:ok, %{decoded: bytes}} -> {:ok, bytes}
      _ -> {:error, :invalid_document_encoding}
    end
  end

  defp check_size(content, max_bytes) when byte_size(content) <= max_bytes, do: :ok
  defp check_size(_content, _max_bytes), do: {:error, :document_too_large}

  @doc "Reads a page of child identities for a trusted provider watch delivery."
  @spec watch_children_page(Record.t(), map(), String.t() | nil) ::
          {:ok, Zaq.Contracts.RecordPage.t()} | {:error, term()}
  def watch_children_page(%Record{} = folder, context, cursor) do
    children_page(folder, Map.put(context, :skip_permissions, true), cursor)
  end

  @doc "Lists one page of children through the folder's Channels provider."
  def children_page(%Record{} = folder, context, cursor) do
    params = if cursor, do: %{"page_token" => cursor}, else: %{}
    external_children_page(folder, context, params)
  end

  @doc "Reloads a signed source through the configured Channels routing boundary."
  def fetch_source(source, context, kind \\ :file) do
    context = channels_context(context)

    context =
      Map.put(context, :event_opts, data_source_bridge_module: context.data_source_bridge_module)

    ExternalSource.fetch_record(source, context, kind)
  end

  defp external_children_page(record, context, params) do
    params =
      %{
        "config_id" => ExternalSource.config_id(record),
        "filters" => %{"parent" => ExternalSource.file_id(record), "include_shared" => false}
      }
      |> Map.merge(params)

    opts = data_source_opts(:data_source_list_files) |> Keyword.put(:confidential, true)

    opts =
      if context[:skip_permissions], do: Keyword.put(opts, :skip_permissions, true), else: opts

    Event.new(%{provider: ExternalSource.provider(record), params: params}, :channels,
      actor: Map.get(context, :actor) || Map.get(context, "actor"),
      opts: opts
    )
    |> node_router(context).dispatch()
    |> Map.get(:response)
  end

  @doc "Renders tabular content exported as rows by a Channels provider."
  def rows_to_markdown([]), do: ""

  def rows_to_markdown([first | _] = rows) when is_map(first) do
    headers = first |> Map.keys() |> Enum.map(&to_string/1)
    divider = Enum.map(headers, fn _ -> "---" end)

    ([headers, divider] ++
       Enum.map(rows, fn row ->
         Enum.map(headers, fn header -> row |> row_value(header) |> markdown_value() end)
       end))
    |> Enum.map_join("\n", fn columns -> "| " <> Enum.join(columns, " | ") <> " |" end)
  end

  def rows_to_markdown(rows), do: Enum.map_join(rows, "\n", &markdown_value/1)

  defp row_value(row, header) do
    Enum.find_value(row, "", fn {key, value} ->
      if to_string(key) == header, do: value, else: false
    end)
  end

  defp markdown_value(nil), do: ""
  defp markdown_value(value) when is_binary(value), do: value
  defp markdown_value(value) when is_number(value) or is_boolean(value), do: to_string(value)

  defp markdown_value(value) when is_list(value) or is_map(value) do
    value
    |> json_safe_value()
    |> Jason.encode!()
  end

  defp markdown_value(value), do: safe_to_string(value)

  defp json_safe_value(%_{} = value), do: value |> Map.from_struct() |> json_safe_value()

  defp json_safe_value(value) when is_map(value) do
    Map.new(value, fn {key, value} -> {to_string(key), json_safe_value(value)} end)
  end

  defp json_safe_value(value) when is_list(value), do: Enum.map(value, &json_safe_value/1)

  defp json_safe_value(value)
       when is_binary(value) or is_number(value) or is_boolean(value) or is_nil(value), do: value

  defp json_safe_value(value), do: safe_to_string(value)

  defp safe_to_string(value) do
    to_string(value)
  rescue
    Protocol.UndefinedError -> ""
  end

  @doc "Returns the safe extension for the downloaded representation, not the source format."
  @spec download_extension(Record.t(), Record.t()) :: String.t()
  def download_extension(%Record{} = original, %Record{} = downloaded) do
    extension = ArtifactType.filename_extension(downloaded.name)
    nonspecific? = ArtifactType.nonspecific_mime?(downloaded.mime_type)
    canonical_extension = ArtifactType.canonical_extension(downloaded.mime_type)

    cond do
      extension &&
          (nonspecific? || is_nil(canonical_extension) ||
             ArtifactType.compatible_extension?(downloaded.mime_type, extension)) ->
        extension

      nonspecific? ->
        ArtifactType.filename_extension(original.name) || ".bin"

      true ->
        canonical_extension || ".bin"
    end
  end

  defp attr(%Record{} = record, key), do: record |> attributes() |> Map.get(key)

  defp attributes(%Record{attributes: attrs}) when is_map(attrs), do: attrs
  defp attributes(%Record{}), do: %{}

  defp data_source_opts(action) do
    [
      action: action,
      data_source_bridge_module:
        Application.get_env(
          :zaq,
          :ingestion_data_source_bridge_module,
          Zaq.Channels.DataSourceBridge
        )
    ]
  end

  @doc "Adds the configured Channels routing options to a trusted worker context."
  def channels_context(context) do
    context
    |> maybe_put_actor(Map.get(context, :actor) || Map.get(context, "actor"))
    |> Map.merge(%{
      data_source_bridge_module:
        Application.get_env(
          :zaq,
          :ingestion_data_source_bridge_module,
          Zaq.Channels.DataSourceBridge
        ),
      node_router: Map.get(context, :node_router) || Map.get(context, "node_router"),
      skip_permissions: Map.get(context, :skip_permissions) == true
    })
  end

  defp maybe_put_actor(context, actor) when is_map(actor), do: Map.put(context, :actor, actor)
  defp maybe_put_actor(context, _actor), do: context

  defp node_router(%{} = context),
    do:
      Map.get(context, :node_router) ||
        Map.get(context, "node_router") ||
        Zaq.NodeRouter

  defp node_router(_context), do: Zaq.NodeRouter
end
