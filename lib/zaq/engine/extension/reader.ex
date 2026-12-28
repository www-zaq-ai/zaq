defmodule Zaq.Engine.Extension.Reader do
  @moduledoc "Owns blocking gRPC stream reads and hands off one decoded envelope at a time."

  alias Zaq.Engine.Extension.{Protocol, ProviderFraming}
  alias Zaq.Engine.Extension.Rpc.Gateway.V1.GatewayEnvelope

  @doc "Reads until disconnect or rejection. The runtime owns deadlines and connection cleanup."
  @spec run(pid(), reference(), struct(), pos_integer()) :: {:error, atom()}
  def run(owner, generation, stream, limit) do
    case GRPC.Stub.recv(stream, timeout: :infinity) do
      {:ok, replies} -> read(replies, owner, generation, stream, limit)
      {:error, _} -> {:error, :rpc_error}
    end
  rescue
    _ -> {:error, :rpc_error}
  catch
    :exit, _ -> {:error, :unreachable}
  end

  defp read(replies, owner, generation, stream, limit) do
    replies
    |> Enum.reduce_while({:reading, limit}, fn
      {:ok, _frame}, {:rejected, reason} ->
        {:cont, {:rejected, reason}}

      {:error, _error}, {:rejected, reason} ->
        {:halt, {:error, reason}}

      {:ok, bytes}, {:reading, limit} ->
        handle_message(bytes, owner, generation, stream, limit)

      {:error, %GRPC.RPCError{status: 8}}, _acc ->
        {:halt, {:error, :resource_exhausted}}

      {:error, _}, _acc ->
        {:halt, {:error, :rpc_error}}
    end)
    |> case do
      {:rejected, reason} -> {:error, reason}
      {:reading, _limit} -> {:error, :unreachable}
      result -> result
    end
  end

  defp handle_message(bytes, owner, generation, stream, limit) when byte_size(bytes) > limit do
    {:reject, reason} = GenServer.call(owner, {:oversized_extension_frame, generation}, :infinity)
    reject(stream, "", reason)
  end

  defp handle_message(bytes, owner, generation, stream, limit) do
    received_at = System.monotonic_time(:millisecond)
    classification = ProviderFraming.classify(bytes)

    {message, request_id} =
      classify_message(bytes, classification, generation, received_at, limit)

    case GenServer.call(owner, message, :infinity) do
      :continue -> {:cont, {:reading, limit}}
      {:continue, selected_limit} -> {:cont, {:reading, selected_limit}}
      {:reject, reason} -> reject(stream, request_id, reason)
    end
  end

  defp classify_message(bytes, :provider_catalog, generation, _received_at, _limit)
       when byte_size(bytes) > 65_536,
       do: {{:oversized_extension_frame, generation}, ""}

  defp classify_message(bytes, :invalid_provider, generation, received_at, _limit),
    do: {{:provider_frame, generation, nil, received_at, byte_size(bytes)}, ""}

  defp classify_message(bytes, classification, generation, received_at, limit) do
    frame = GatewayEnvelope.decode(bytes)

    {stream_message(frame, classification, generation, received_at, byte_size(bytes), limit),
     frame.request_id}
  end

  defp stream_message(frame, classification, generation, received_at, size, limit) do
    cond do
      ui_frame?(frame) and size > Protocol.ui_frame_limit(limit) ->
        {:oversized_extension_frame, generation}

      classification in [:provider_catalog, :provider_reply] or provider_frame?(frame) ->
        {:provider_frame, generation, frame, received_at, size}

      true ->
        {:extension_frame, generation, frame, received_at}
    end
  end

  defp ui_frame?(%GatewayEnvelope{payload: {kind, _}}),
    do: kind in [:ui_reply, :ui_manifest_invalidated]

  defp ui_frame?(_), do: false

  defp provider_frame?(%GatewayEnvelope{payload: {kind, _}}),
    do: kind in [:gateway_action_catalog, :provider_action_reply]

  defp provider_frame?(_), do: false

  defp reject(stream, id, reason) do
    stream
    |> GRPC.Stub.send_request(Protocol.reject(id, reason))
    |> GRPC.Stub.end_stream()

    # Gun acknowledges queueing, not peer receipt. The runtime bounds the wait for trailers.
    {:cont, {:rejected, reason}}
  end
end
