defmodule Zaq.Engine.Extension.WriterTest do
  use ExUnit.Case, async: true

  alias GRPC.Client.Connection
  alias Zaq.Engine.Extension.{Client, Protocol, Writer}
  alias Zaq.ExtensionGateway

  @moduletag capture_log: true

  setup do
    directory = Path.join(System.tmp_dir!(), "zx-writer-#{System.unique_integer([:positive])}")
    settings = ExtensionGateway.certificates!(directory)
    gateway = ExtensionGateway.start!(directory, notify: self())
    task_supervisor = start_supervised!({Task.Supervisor, []})

    on_exit(fn ->
      ExtensionGateway.stop(gateway)
      File.rm_rf!(directory)
    end)

    %{
      directory: directory,
      settings: settings,
      gateway: gateway,
      task_supervisor: task_supervisor
    }
  end

  test "serialization failures return rpc_error and release the named connection", context do
    {writer, monitor, generation, name, gate} = start_writer(context)
    release_writer(gate, writer, generation)

    send(writer, {:write, Protocol.health_request(<<255>>)})
    assert_receive {:writer_result, ^writer, ^generation, {:error, :rpc_error}}, 2_000
    assert_receive {:DOWN, ^monitor, :process, ^writer, :normal}, 2_000
    refute_received {:extension_sent, ^generation}
    assert {:error, :not_started} = Connection.get_channel(name)
  end

  test "unconfigured settings return without opening a connection", context do
    owner = self()
    generation = make_ref()
    name = make_ref()

    task =
      Task.Supervisor.async_nolink(context.task_supervisor, fn ->
        result =
          Writer.run(owner, generation, Protocol.hello("hello"),
            connection_name: name,
            settings: []
          )

        send(owner, {:result, result})
      end)

    monitor = Process.monitor(task.pid)

    assert_receive {:result, {:error, :unconfigured}}, 2_000
    assert_receive {:DOWN, ^monitor, :process, pid, :normal}, 2_000
    assert pid == task.pid
    assert {:error, :not_started} = Connection.get_channel(name)
  end

  test "an owner already dead before writer entry does not send a hello", context do
    owner =
      Task.Supervisor.async_nolink(context.task_supervisor, fn ->
        receive do
          :stop -> :ok
        end
      end).pid

    owner_monitor = Process.monitor(owner)
    send(owner, :stop)
    assert_receive {:DOWN, ^owner_monitor, :process, ^owner, :normal}, 2_000

    generation = make_ref()
    name = make_ref()
    telemetry = attach_connection_events(name)
    on_exit(fn -> Client.disconnect(name) end)

    task =
      Task.Supervisor.async_nolink(context.task_supervisor, fn ->
        Writer.run(owner, generation, Protocol.hello(<<255>>),
          settings: context.settings,
          connection_name: name
        )
      end)

    assert :ok = Task.await(task, 5_000)
    assert_connection_event(telemetry, :connected, name)
    assert_connection_event(telemetry, :disconnected, name)
    detach_connection_events(telemetry)
    gateway = context.gateway
    refute_received {:gateway_hello, ^gateway, _}
    assert {:error, :not_started} = Connection.get_channel(name)
  end

  test "a queued stop before writer entry prevents stream announcement", context do
    owner = self()
    generation = make_ref()
    name = make_ref()
    gate = make_ref()
    telemetry = attach_connection_events(name)
    on_exit(fn -> Client.disconnect(name) end)

    task =
      Task.Supervisor.async_nolink(context.task_supervisor, fn ->
        receive do
          {:run, ^gate} ->
            send(
              owner,
              {:writer_result, self(), generation,
               Writer.run(owner, generation, Protocol.hello(<<255>>),
                 settings: context.settings,
                 connection_name: name
               )}
            )
        end
      end)

    writer = task.pid
    monitor = Process.monitor(writer)
    send(writer, :stop)
    send(writer, {:run, gate})

    assert_receive {:writer_result, ^writer, ^generation, :ok}, 5_000
    assert_receive {:DOWN, ^monitor, :process, ^writer, :normal}, 2_000
    assert_connection_event(telemetry, :connected, name)
    assert_connection_event(telemetry, :disconnected, name)
    detach_connection_events(telemetry)
    refute_received {:extension_stream, ^generation, _}
    assert {:error, :not_started} = Connection.get_channel(name)
  end

  test "a negotiated writer forwards a valid probe and acknowledges its generation", context do
    {writer, monitor, generation, name, gate} = start_writer(context)
    release_writer(gate, writer, generation)

    send(writer, {:write, Protocol.health_request("probe-1")})
    assert_receive {:gateway_request, gateway, _handler, request}, 2_000
    assert gateway == context.gateway
    assert request == %Zaq.Engine.Extension.Rpc.Gateway.V1.HealthRequest{}
    assert_receive {:extension_sent, ^generation}, 2_000

    send(writer, :stop)
    assert_receive {:DOWN, ^monitor, :process, ^writer, :normal}, 2_000
    assert {:error, :not_started} = Connection.get_channel(name)
  end

  test "a timed-out adapter write returns unreachable and releases the connection", context do
    {writer, monitor, generation, name, gate} = start_writer(context)
    stream = release_writer(gate, writer, generation)
    assert {:ok, _channel} = Connection.get_channel(name)
    adapter = stream.channel.adapter_payload.conn_pid
    assert :ok = :sys.suspend(adapter)

    try do
      send(writer, {:write, Protocol.health_request("blocked-probe")})
      assert_receive {:writer_result, ^writer, ^generation, {:error, :unreachable}}, 12_000
      refute_received {:extension_sent, ^generation}
    after
      if Process.alive?(adapter), do: :sys.resume(adapter)
      _ = Client.disconnect(name)
    end

    assert_receive {:DOWN, ^monitor, :process, ^writer, :normal}, 2_000
    assert {:error, :not_started} = Connection.get_channel(name)
  end

  test "a negotiated writer exits when its forwarding owner dies", context do
    observer = self()

    owner =
      Task.Supervisor.async_nolink(context.task_supervisor, fn ->
        forward_messages(observer)
      end).pid

    owner_monitor = Process.monitor(owner)
    generation = make_ref()
    name = make_ref()
    gate = make_ref()

    writer =
      Task.Supervisor.async_nolink(context.task_supervisor, fn ->
        receive do
          {:run, ^gate} ->
            Writer.run(owner, generation, Protocol.hello("hello"),
              settings: context.settings,
              connection_name: name
            )
        end
      end).pid

    writer_monitor = Process.monitor(writer)
    send(writer, {:run, gate})
    assert_receive {:extension_stream, ^generation, _}, 5_000
    send(owner, :die)
    assert_receive {:DOWN, ^owner_monitor, :process, ^owner, :normal}, 2_000
    assert_receive {:DOWN, ^writer_monitor, :process, ^writer, :normal}, 2_000
    assert {:error, :not_started} = Connection.get_channel(name)
  end

  defp start_writer(context) do
    owner = self()
    generation = make_ref()
    name = make_ref()
    gate = make_ref()

    on_exit(fn -> Client.disconnect(name) end)

    writer =
      Task.Supervisor.async_nolink(context.task_supervisor, fn ->
        receive do
          {:run, ^gate} ->
            result =
              Writer.run(owner, generation, Protocol.hello("hello"),
                settings: context.settings,
                connection_name: name
              )

            send(owner, {:writer_result, self(), generation, result})
        end
      end).pid

    monitor = Process.monitor(writer)
    {writer, monitor, generation, name, gate}
  end

  defp release_writer(gate, writer, generation) do
    send(writer, {:run, gate})
    assert_receive {:extension_stream, ^generation, stream}, 5_000
    assert_receive {:gateway_connected, _gateway, _handler}, 2_000
    assert_receive {:gateway_hello, _gateway, _hello}, 2_000
    stream
  end

  defp forward_messages(observer) do
    receive do
      {:extension_stream, _generation, _stream} = message ->
        send(observer, message)
        forward_messages(observer)

      :die ->
        :ok

      _message ->
        forward_messages(observer)
    end
  end

  defp attach_connection_events(name) do
    id = make_ref()

    handler = fn event, measurements, metadata, pid ->
      if metadata[:name] == name,
        do: send(pid, {:connection_event, id, event, measurements, metadata})
    end

    :ok =
      :telemetry.attach(
        id,
        [:grpc, :client, :connection, :connected],
        handler,
        self()
      )

    :ok =
      :telemetry.attach(
        {id, :disconnected},
        [:grpc, :client, :connection, :disconnected],
        handler,
        self()
      )

    on_exit(fn -> detach_connection_events(id) end)
    id
  end

  defp assert_connection_event(id, event, name) do
    assert_receive {:connection_event, ^id, [:grpc, :client, :connection, ^event], _measurements,
                    %{name: ^name}},
                   5_000
  end

  defp detach_connection_events(id) do
    :telemetry.detach(id)
    :telemetry.detach({id, :disconnected})
  end
end
