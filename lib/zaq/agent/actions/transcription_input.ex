defmodule Zaq.Agent.Actions.TranscriptionInput do
  @moduledoc false

  alias Jido.Action.Error, as: ActionError
  alias Zaq.Agent.Tools.ActionContract
  alias Zaq.Agent.Tools.DataSource.DownloadDocument
  alias Zaq.Contracts.Record
  alias Zaq.Materialization.Handle

  @download_context_keys [
    :actor,
    :incoming,
    :skip_permissions,
    :node_router,
    :config,
    :event_opts,
    :data_source_bridge_module,
    :communication_bridge_module,
    :materialization_handle_opts,
    :tool_call_id,
    :tool_invocation_path,
    :on_tool_event,
    :tool_event_sink,
    :request_id,
    :run_id
  ]
  @lazy_record_schema Record.zoi_type(verify_provenance: false, allow_handle_only: true)

  def record_schema do
    Zoi.union([
      Zoi.object(%{materialization_handle: Handle.zoi_type()},
        coerce: true,
        unrecognized_keys: :error
      ),
      Zoi.any(metadata: [zaq_semantic_type: Record.semantic_type()])
      |> Zoi.transform({__MODULE__, :parse_record_input, []})
    ])
  end

  def parse_record_input(%Record{} = record, _opts), do: {:ok, record}

  def parse_record_input(%{} = input, _opts) do
    # Provenance authenticates Record identity, not bytes supplied in JSON.
    with nil <- Map.get(input, "content"),
         nil <- Map.get(input, :content),
         {:ok, record} <- Zoi.parse(@lazy_record_schema, input) do
      {:ok, record}
    else
      _ -> {:error, "expected a lazy file Record or a signed materialization handle"}
    end
  end

  def parse_record_input(_input, _opts), do: {:error, "expected a file Record"}

  def materialize(%Record{kind: :file, content: content} = record, _context, _max_bytes)
      when not is_nil(content),
      do: {:ok, record}

  def materialize(%Record{kind: :file, materialization_handle: handle}, context, max_bytes),
    do: download(handle, context, max_bytes)

  def materialize(%{materialization_handle: handle} = input, context, max_bytes)
      when map_size(input) == 1,
      do: download(handle, context, max_bytes)

  def materialize(_record, _context, _max_bytes), do: {:error, :invalid_record}

  defp download(handle, context, max_bytes) when is_binary(handle) and handle != "" do
    action_context =
      context
      |> Map.take(@download_context_keys)
      |> Map.put(:materialization_max_bytes, max_bytes)

    case ActionContract.execute(
           DownloadDocument,
           %{materialization_handle: handle},
           action_context,
           timeout: 0,
           max_retries: 0,
           trace_payload: false
         ) do
      {:ok, %{record: %Record{kind: :file} = record}} ->
        {:ok, record}

      {:error, %ActionError.ExecutionFailureError{details: %{reason: :file_too_large}}} ->
        {:error, :file_too_large}

      _ ->
        {:error, :unavailable_record}
    end
  end

  defp download(_handle, _context, _max_bytes), do: {:error, :unavailable_record}

  def decode(%Record{content: content, attributes: attrs}, limit) when is_binary(content) do
    encoding = Map.get(attrs || %{}, "encoding") || Map.get(attrs || %{}, :encoding)

    case encoding do
      "base64" when byte_size(content) <= div(limit + 2, 3) * 4 ->
        decode_base64(content, limit)

      raw_encoding when raw_encoding in [nil, "binary"] and byte_size(content) <= limit ->
        {:ok, content}

      _ ->
        {:error, :invalid_content}
    end
  end

  def decode(_record, _limit), do: {:error, :invalid_content}

  defp decode_base64(content, limit) do
    case Base.decode64(content) do
      {:ok, bytes} when byte_size(bytes) <= limit -> {:ok, bytes}
      _ -> {:error, :invalid_content}
    end
  end
end
