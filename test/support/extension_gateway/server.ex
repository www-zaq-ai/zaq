defmodule Zaq.ExtensionGateway.Server do
  @moduledoc false

  use GRPC.Server, service: Zaq.Engine.Extension.Rpc.Gateway.V1.Gateway.Service

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    GatewayEnvelope,
    GatewayHello,
    HealthRequest,
    HealthResponse,
    ZaqEnvelope
  }

  def health(%HealthRequest{} = request, stream) do
    {response, notify} = GenServer.call(stream.local, :response)
    notify_base(notify, {:gateway_unary_health, stream.local})
    notify_base(notify, {:gateway_request, stream.local, self(), request})
    reply(response, stream.local)
  end

  def connect(requests, stream) do
    :ok = GenServer.call(stream.local, {:stream, stream})
    {_, notify} = GenServer.call(stream.local, :response)
    notify_base(notify, {:gateway_connected, stream.local, self()})

    Enum.each(requests, &handle_frame(&1, stream))
  end

  defp handle_frame(%ZaqEnvelope{payload: {:hello, _}} = frame, stream) do
    {_, notify} = GenServer.call(stream.local, :response)
    notify_base(notify, {:gateway_hello, stream.local, elem(frame.payload, 1)})

    notify_handover(
      notify,
      {:gateway_client_hello, stream.local, self(), frame.request_id, elem(frame.payload, 1)}
    )

    hello = GenServer.call(stream.local, :hello)
    send_hello(hello, frame.request_id, stream, notify)
  end

  defp handle_frame(%ZaqEnvelope{request_id: id, payload: {kind, pair}}, stream)
       when kind in [
              :handover_ready,
              :handover_cutover_ack,
              :handover_drained,
              :handover_close_ack
            ] do
    {_, notify} = GenServer.call(stream.local, :response)
    notify_handover(notify, {:gateway_control, stream.local, self(), id, kind, pair})
  end

  defp handle_frame(%ZaqEnvelope{payload: {:health_request, request}} = frame, stream) do
    received_at = System.monotonic_time(:millisecond)
    {response, notify} = GenServer.call(stream.local, :response)
    notify_base(notify, {:gateway_request, stream.local, self(), request})

    notify_handover(
      notify,
      {:gateway_probe, stream.local, self(), frame.request_id, received_at, response == :manual}
    )

    case response do
      :manual ->
        :ok

      _ ->
        GRPC.Server.send_reply(stream, stream_response(response, frame.request_id, stream.local))
    end
  end

  defp handle_frame(%ZaqEnvelope{request_id: id, payload: {:action_reply, reply}}, stream) do
    {_, notify} = GenServer.call(stream.local, :response)
    notify_base(notify, {:gateway_action_reply, stream.local, id, reply})
  end

  defp handle_frame(%ZaqEnvelope{payload: {kind, _}} = frame, stream)
       when kind in [:provider_action_request, :provider_action_receipt] do
    {_, notify} = GenServer.call(stream.local, :response)
    notify_base(notify, {:gateway_provider_frame, stream.local, frame})
  end

  defp handle_frame(%ZaqEnvelope{request_id: id, payload: {:enrollment_request, request}}, stream) do
    {_, notify} = GenServer.call(stream.local, :response)
    notify_base(notify, {:gateway_enrollment_request, stream.local, id, request.operation})
  end

  defp handle_frame(%ZaqEnvelope{request_id: id, payload: {:ui_request, request}}, stream) do
    {_, notify} = GenServer.call(stream.local, :response)
    notify_base(notify, {:gateway_ui_request, stream.local, id, request})
  end

  defp handle_frame(%ZaqEnvelope{request_id: id, payload: {:error, error}}, stream) do
    {_, notify} = GenServer.call(stream.local, :response)
    notify_base(notify, {:gateway_rejection, stream.local, error})
    notify_handover(notify, {:gateway_rejected_frame, stream.local, self(), id, error.code})
  end

  defp send_hello(:unimplemented, _id, _stream, _notify),
    do: raise(GRPC.RPCError, status: :unimplemented)

  defp send_hello({:await, hello}, id, stream, notify) do
    receive do
      {:release, gateway} when gateway == stream.local -> send_hello(hello, id, stream, notify)
    after
      5_000 -> raise GRPC.RPCError, status: :deadline_exceeded
    end
  end

  defp send_hello({:hello, %GatewayHello{} = hello} = payload, id, stream, notify) do
    notify_handover(notify, {:gateway_server_hello, stream.local, self(), id, hello})
    GRPC.Server.send_reply(stream, envelope(id, payload))
  end

  defp send_hello(payload, id, stream, _notify),
    do: GRPC.Server.send_reply(stream, envelope(id, payload))

  defp stream_response({:frame, frame}, _id, _gateway), do: frame

  defp stream_response({:health_version, version}, id, gateway),
    do: %GatewayEnvelope{
      request_id: id,
      protocol_version: version,
      payload: {:health_response, reply({:ok, "ok"}, gateway)}
    }

  defp stream_response(response, id, gateway),
    do: envelope(id, {:health_response, reply(response, gateway)})

  defp envelope(id, {:hello, %GatewayHello{} = hello}),
    do: %GatewayEnvelope{request_id: id, protocol_version: 1, payload: {:hello, hello}}

  defp envelope(id, payload),
    do: %GatewayEnvelope{request_id: id, protocol_version: 1, payload: payload}

  defp reply(%HealthResponse{} = response, _gateway), do: response
  defp reply({:ok, status}, _gateway), do: %HealthResponse{status: status}
  defp reply({:error, status}, _gateway), do: raise(GRPC.RPCError, status: status)

  defp reply({:await, response}, gateway) do
    receive do
      {:release, ^gateway} -> reply(response, gateway)
    after
      5_000 -> raise GRPC.RPCError, status: :deadline_exceeded
    end
  end

  defp notify_base({:handover, pid}, event) when is_pid(pid), do: send(pid, event)

  defp notify_base(notify, event) do
    if notify, do: send(notify, event)
  end

  defp notify_handover({:handover, pid}, event) when is_pid(pid), do: send(pid, event)
  defp notify_handover(_, _event), do: :ok
end
