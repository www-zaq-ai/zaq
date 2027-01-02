defmodule Zaq.ExtensionGateway.Rust do
  @moduledoc "Explicitly opt-in commercial binary launcher; never started by ordinary tests."

  use GenServer, restart: :temporary

  def start!(directory, opts \\ []) do
    binary =
      opts[:binary] || System.get_env("GATEWAY_BINARY") ||
        raise "Set GATEWAY_BINARY to a built commercial gateway to run --include commercial_gateway"

    config_path = Path.join(directory, "gateway.toml")
    socket_path = Keyword.get(opts, :socket_path, "service.sock")
    File.mkdir_p!(directory)
    File.chmod!(directory, 0o700)

    File.write!(config_path, """
    shared_root = "#{directory}"
    socket_path = "#{socket_path}"
    log_filter = "off"
    server_name = "extension.example.test"
    """)

    owner =
      ExUnit.Callbacks.start_supervised!({__MODULE__, {Path.expand(binary), config_path, opts}},
        id: make_ref()
      )

    await_socket!(Path.join(directory, socket_path), 100)
    await_socket!(Path.join(directory, "current/manifest"), 100)
    owner
  end

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  def rotate(owner), do: GenServer.call(owner, {:command, "rotate\n"})
  def invalidate_catalog(owner), do: GenServer.call(owner, {:command, "invalidate\n"})
  def release_interaction(owner), do: GenServer.call(owner, {:command, "release\n"})
  def revoke_audit(owner), do: GenServer.call(owner, {:command, "revoke-audit\n"})
  def toggle_providers(owner), do: GenServer.call(owner, {:signal, "-USR1"})
  def rotate_providers(owner), do: GenServer.call(owner, {:signal, "-USR2"})
  def advance_provider_permissions(owner), do: GenServer.call(owner, {:signal, "-HUP"})

  def stop(owner) do
    GenServer.stop(owner)
  catch
    :exit, _ -> :ok
  end

  @impl true
  def init({binary, config_path, opts}) do
    Process.flag(:trap_exit, true)

    removed =
      for {key, _} <- System.get_env(),
          String.starts_with?(key, "GATEWAY_"),
          key != "GATEWAY_CONFIG",
          do: {String.to_charlist(key), false}

    env =
      removed
      |> Map.new()
      |> Map.put(~c"GATEWAY_CONFIG", String.to_charlist(config_path))
      |> Map.merge(Map.new(Keyword.get(opts, :env, [])))
      |> Map.to_list()

    port =
      Port.open({:spawn_executable, binary}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        {:args, Keyword.get(opts, :args, [])},
        {:env, env}
      ])

    {:ok, %{port: port, notify: opts[:notify]}}
  end

  @impl true
  def handle_call({:command, command}, _from, state),
    do: {:reply, Port.command(state.port, command), state}

  def handle_call({:signal, signal}, _from, state) do
    {:os_pid, pid} = Port.info(state.port, :os_pid)

    {_output, status} =
      System.cmd("kill", [signal, Integer.to_string(pid)], stderr_to_stdout: true)

    {:reply, status == 0, state}
  end

  @impl true
  def handle_info({_port, {:exit_status, status}}, state) do
    if state.notify, do: send(state.notify, {:gateway_binary_exit, self(), status})
    {:stop, :normal, state}
  end

  def handle_info({_port, {:data, bytes}}, state) do
    if state.notify, do: send(state.notify, {:gateway_binary_output, self(), bytes})
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{port: port}) do
    if info = Port.info(port, :os_pid) do
      {:os_pid, pid} = info
      System.cmd("kill", ["-TERM", Integer.to_string(pid)], stderr_to_stdout: true)

      receive do
        {^port, {:exit_status, _status}} -> :ok
      after
        2_000 -> Port.close(port)
      end
    end

    :ok
  end

  defp await_socket!(path, attempts) when attempts > 0 do
    if File.exists?(path) do
      :ok
    else
      Process.sleep(20)
      await_socket!(path, attempts - 1)
    end
  end

  defp await_socket!(_path, 0), do: raise("commercial gateway did not create its socket")
end
