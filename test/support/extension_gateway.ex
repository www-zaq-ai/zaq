defmodule Zaq.ExtensionGateway do
  @moduledoc "Test-only protobuf gateway with an isolated TLS/UDS listener and programmable stream replies."

  use GenServer, restart: :temporary

  alias GRPC.Server.Adapters.Cowboy.{Handler, Router}
  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{GatewayEnvelope, GatewayHello, LicenseReply}
  alias Zaq.ExtensionGateway.{Certificates, Server}

  defdelegate certificates!(directory), to: Certificates, as: :generate!

  def start!(directory, opts \\ []) do
    opts = Keyword.put_new(opts, :notify, self())
    ExUnit.Callbacks.start_supervised!({__MODULE__, {directory, opts}}, id: make_ref())
  end

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  def stop(owner) do
    GenServer.stop(owner)
  catch
    :exit, _ -> :ok
  end

  def respond(gateway, response), do: GenServer.call(gateway, {:respond, response})

  def push(gateway, frame) do
    stream = GenServer.call(gateway, :stream)
    GRPC.Server.send_reply(stream, frame)
  end

  def reply_to_license(gateway, id, outcome) do
    push(gateway, %GatewayEnvelope{
      request_id: id,
      protocol_version: 1,
      payload: {:license_reply, %LicenseReply{outcome: outcome}}
    })
  end

  def push_wire(gateway, bytes) do
    %{payload: %{pid: pid}} = GenServer.call(gateway, :stream)
    # Bypass framing only in this hostile peer fixture, not the production client.
    Handler.stream_body(pid, bytes, [], :nofin, true)
  end

  @impl true
  def init({directory, opts}) do
    Process.flag(:trap_exit, true)
    reference = make_ref()
    socket = Path.join(directory, "gateway.sock")

    routes =
      for {:grpc, path} <- Server.__meta__(:routes) do
        {path, Handler,
         {nil, {Server.__meta__(:service).__meta__(:name), Server}, path, %{local: self()}}}
      end

    transport = %{
      connection_type: :supervisor,
      num_acceptors: 2,
      socket_opts: [
        ip: {:local, socket},
        port: 0,
        versions: [:"tlsv1.3"],
        verify: :verify_peer,
        fail_if_no_peer_cert: true,
        cacertfile: Path.join(directory, "ca.pem"),
        certfile: Path.join(directory, "server.pem"),
        keyfile: Path.join(directory, "server.key"),
        alpn_preferred_protocols: ["h2"]
      ]
    }

    # grpc_server's wrapper names listeners by module and logs an IP address.
    # Its wire handler works over UDS; own the Ranch listener to isolate fixtures.
    protocol = %{
      connection_type: :supervisor,
      env: %{dispatch: Router.compile([{:_, routes}])},
      stream_handlers: [:grpc_stream_h],
      idle_timeout: 60_000
    }

    case start_listener(reference, socket, transport, protocol) do
      {:ok, listener} ->
        case File.chmod(socket, 0o600) do
          :ok ->
            monitor = Process.monitor(listener)

            {:ok,
             %{
               reference: reference,
               monitor: monitor,
               socket: socket,
               stream: nil,
               response: Keyword.get(opts, :response, {:ok, "ok"}),
               hello:
                 Keyword.get(
                   opts,
                   :hello,
                   {:hello,
                    %GatewayHello{
                      selected_version: 1,
                      capabilities: ["health.v1"],
                      max_envelope_bytes: 262_144
                    }}
                 ),
               notify: opts[:notify],
               managed?: Keyword.get(opts, :managed, true),
               credential_generation:
                 directory
                 |> Path.join("current/manifest")
                 |> File.read!()
                 |> Jason.decode!()
                 |> Map.fetch!("credential_generation")
             }}

          {:error, reason} ->
            :ranch.stop_listener(reference)
            File.rm(socket)
            {:stop, reason}
        end

      {:error, :socket_exists} ->
        {:stop, :socket_exists}

      {:error, reason} ->
        File.rm(socket)
        {:stop, reason}
    end
  end

  defp start_listener(reference, socket, transport, protocol) do
    case File.lstat(socket) do
      {:error, :enoent} ->
        :ranch.start_listener(reference, :ranch_ssl, transport, :cowboy_tls, protocol)

      _ ->
        {:error, :socket_exists}
    end
  end

  @impl true
  def handle_call(:response, _from, state), do: {:reply, {state.response, state.notify}, state}

  def handle_call(:hello, _from, state),
    do: {:reply, managed_hello(state.hello, state), state}

  def handle_call(:stream, _from, state), do: {:reply, state.stream, state}

  def handle_call({:stream, stream}, _from, state),
    do: {:reply, :ok, %{state | stream: stream}}

  def handle_call({:respond, response}, _from, state),
    do: {:reply, :ok, %{state | response: response}}

  @impl true
  def handle_info({:DOWN, monitor, :process, _pid, reason}, %{monitor: monitor} = state),
    do: {:stop, reason, state}

  @impl true
  def terminate(_reason, state) do
    :ranch.stop_listener(state.reference)
    File.rm(state.socket)
    :ok
  end

  defp managed_hello({:await, hello}, state), do: {:await, managed_hello(hello, state)}

  defp managed_hello({:hello, %GatewayHello{} = hello}, %{managed?: true} = state) do
    {:hello,
     %{
       hello
       | capabilities: hello.capabilities ++ ["tls-handover.v1"],
         managed_tls: %Zaq.Engine.Extension.Rpc.Gateway.V1.ManagedTlsHello{
           stream_id: Ecto.UUID.generate(),
           credential_generation: state.credential_generation
         }
     }}
  end

  defp managed_hello(hello, _state), do: hello
end
