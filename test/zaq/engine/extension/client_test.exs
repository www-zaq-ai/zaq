defmodule Zaq.Engine.Extension.ClientTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias GRPC.Client.Connection
  alias Zaq.Engine.Extension.Client

  defmodule SettingsProvider do
    def get(:zaq, Zaq.Engine.Extension.Client, [], opts) do
      read_settings = Keyword.fetch!(opts, :read_settings)
      read_settings.()
    end
  end

  test "no configuration is optional; partial configuration is an error" do
    assert {:error, :unconfigured} = Client.health(settings: [])

    assert {:error, :invalid_configuration} =
             Client.health(settings: [socket_path: "/run/gateway/gateway.sock"])
  end

  test "a configured shared root waits for its publisher without static credentials" do
    root = Path.join(System.tmp_dir!(), "extension-missing-#{System.unique_integer([:positive])}")
    assert {:ok, [shared_root: ^root]} = Client.settings(settings: [shared_root: root])
    assert {:error, :unreachable} = Client.health(settings: [shared_root: root])
  end

  test "configuration provider exceptions are reduced to safe client errors" do
    opts = [
      config: SettingsProvider,
      read_settings: fn -> raise "provider failed" end
    ]

    connection_name = make_ref()

    assert {:error, :invalid_configuration} = Client.health(opts)

    assert {:error, :rpc_error} =
             Client.connect(Keyword.put(opts, :connection_name, connection_name))

    assert {:error, :not_started} = Connection.get_channel(connection_name)
  end

  test "configuration provider exits are reduced to unreachable errors" do
    agent = start_supervised!({Agent, fn -> [shared_root: "/unused"] end})
    monitor = Process.monitor(agent)
    opts = [config: SettingsProvider, read_settings: fn -> Agent.get(agent, & &1) end]
    connection_name = make_ref()

    Agent.stop(agent)
    assert_receive {:DOWN, ^monitor, :process, ^agent, _reason}, 1_000

    assert {:error, :unreachable} = Client.health(opts)

    assert {:error, :unreachable} =
             Client.connect(Keyword.put(opts, :connection_name, connection_name))

    assert {:error, :not_started} = Connection.get_channel(connection_name)
  end

  property "incomplete configuration never attempts or reports a successful Health call" do
    check all(socket_path <- string(:printable), max_runs: 30) do
      assert {:error, :invalid_configuration} =
               Client.health(settings: [socket_path: socket_path])
    end
  end
end
