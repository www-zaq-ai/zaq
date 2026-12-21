defmodule Zaq.Engine.Extension.ReaderTest do
  use ExUnit.Case, async: true

  alias Zaq.Engine.Extension.ConnectCodec
  alias Zaq.Engine.Extension.Reader
  alias Zaq.Engine.Extension.ReaderTest.{ReaderOwner, TestAdapter}

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    GatewayEnvelope,
    HealthResponse,
    ProtocolError,
    ZaqEnvelope
  }

  test "a missing owner returns unreachable without writing or half-closing" do
    {owner, monitor} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^monitor, :process, ^owner, :normal}

    generation = make_ref()
    ref = make_ref()
    encoded = encoded_frame(frame())
    assert GatewayEnvelope.decode(encoded) == frame()
    stream = stream([{:ok, encoded}], ref)
    assert Reader.run(owner, generation, stream, 1_024) == {:error, :unreachable}
    refute_receive {:reader_sent, ^ref, _bytes}
    refute_receive {:reader_half_closed, ^ref}
  end

  test "a terminal transport error after rejection preserves the owner reason" do
    generation = make_ref()
    ref = make_ref()

    owner =
      start_supervised!(
        {ReaderOwner, decision: {:reject, :unsupported_operation}, notify: self()}
      )

    replies = [
      {:ok, encoded_frame(frame())},
      {:error, %GRPC.RPCError{status: 8, message: "resource exhausted"}}
    ]

    assert Reader.run(owner, generation, stream(replies, ref), 1_024) ==
             {:error, :unsupported_operation}

    assert_receive {:reader_frame, ^generation, %GatewayEnvelope{} = received, received_at}
    assert received == frame()
    assert is_integer(received_at)

    assert_receive {:reader_sent, ^ref, encoded}

    assert %ZaqEnvelope{
             protocol_version: 1,
             request_id: "reader-health",
             payload: {:error, %ProtocolError{code: :UNSUPPORTED_OPERATION}}
           } = ZaqEnvelope.decode(encoded)

    assert_receive {:reader_half_closed, ^ref}
  end

  test "clean EOF while still reading returns unreachable" do
    generation = make_ref()
    ref = make_ref()
    owner = start_supervised!({ReaderOwner, decision: :continue, notify: self()})

    assert Reader.run(owner, generation, stream([{:ok, encoded_frame(frame())}], ref), 1_024) ==
             {:error, :unreachable}

    assert_receive {:reader_frame, ^generation, %GatewayEnvelope{} = received, received_at}
    assert received == frame()
    assert is_integer(received_at)
    refute_receive {:reader_sent, ^ref, _bytes}
    refute_receive {:reader_half_closed, ^ref}
  end

  defp frame do
    %GatewayEnvelope{
      protocol_version: 1,
      request_id: "reader-health",
      payload: {:health_response, %HealthResponse{status: "ok"}}
    }
  end

  defp encoded_frame(frame), do: frame |> GatewayEnvelope.encode() |> IO.iodata_to_binary()

  defp stream(replies, ref) do
    %GRPC.Client.Stream{
      grpc_type: :bidirectional_stream,
      channel: %GRPC.Channel{adapter: TestAdapter},
      codec: ConnectCodec,
      payload: %{
        replies: Stream.map(replies, &Function.identity/1),
        notify: self(),
        ref: ref
      }
    }
  end

  defmodule ReaderOwner do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl true
    def init(opts), do: {:ok, opts}

    @impl true
    def handle_call({:extension_frame, generation, frame, received_at}, _from, state) do
      send(state[:notify], {:reader_frame, generation, frame, received_at})
      {:reply, state[:decision], state}
    end
  end

  defmodule TestAdapter do
    def receive_data(stream, _opts), do: {:ok, stream.payload.replies}

    def send_data(stream, bytes, _opts) do
      send(stream.payload.notify, {
        :reader_sent,
        stream.payload.ref,
        IO.iodata_to_binary(bytes)
      })

      stream
    end

    def end_stream(stream) do
      send(stream.payload.notify, {:reader_half_closed, stream.payload.ref})
      stream
    end
  end
end
