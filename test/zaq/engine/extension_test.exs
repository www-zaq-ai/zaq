defmodule Zaq.Engine.ExtensionTest do
  use ExUnit.Case, async: true

  alias Zaq.Engine.Extension
  alias Zaq.Engine.Extension.Health

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    EnrollmentRequest,
    EnrollmentStatus,
    GatewayEnvelope,
    HealthResponse
  }

  test "a missing runtime returns unavailable for a valid enrollment request" do
    runtime = start_supervised!({Extension, name: nil, settings: []})
    monitor = Process.monitor(runtime)
    stop_supervised!(Extension)
    assert_receive {:DOWN, ^monitor, :process, ^runtime, _reason}

    assert Extension.enrollment(:status, %{}, server: runtime) == {:error, :unavailable}
  end

  test "a runtime that exits after accepting an enrollment call leaves the outcome unknown" do
    owner = self()
    pool = start_supervised!({Task.Supervisor, []})

    peer =
      Task.Supervisor.async_nolink(pool, fn ->
        receive do
          {:"$gen_call", _from,
           {:enrollment, _deadline, %EnrollmentRequest{operation: {:status, %EnrollmentStatus{}}}}} ->
            send(owner, {:enrollment_accepted, self()})
            exit(:runtime_lost)
        after
          1_000 -> exit(:call_not_received)
        end
      end)

    peer_pid = peer.pid
    monitor = Process.monitor(peer_pid)

    assert Extension.enrollment(:status, %{}, server: peer_pid) == {:error, :outcome_unknown}
    assert_receive {:enrollment_accepted, ^peer_pid}
    assert_receive {:DOWN, ^monitor, :process, ^peer_pid, :runtime_lost}
  end

  test "a disconnected runtime rejects a valid enrollment without changing its snapshot" do
    runtime = start_supervised!({Extension, name: nil, settings: []})
    initial = Extension.snapshot(server: runtime)
    assert initial.status == :unconfigured

    assert Extension.enrollment(:status, %{}, server: runtime) == {:error, :unavailable}
    assert Extension.snapshot(server: runtime) == initial
  end

  test "a reader frame without a generation is rejected without changing the snapshot" do
    runtime = start_supervised!({Extension, name: nil, settings: []})
    initial = Extension.snapshot(server: runtime)

    frame = %GatewayEnvelope{
      protocol_version: 1,
      request_id: Ecto.UUID.generate(),
      payload: {:health_response, %HealthResponse{status: "ok"}}
    }

    assert GenServer.call(runtime, {
             :extension_frame,
             nil,
             frame,
             System.monotonic_time(:millisecond)
           }) == {:reject, :invalid_envelope}

    assert GenServer.call(runtime, {:oversized_extension_frame, nil}) ==
             {:reject, :resource_exhausted}

    assert Extension.snapshot(server: runtime) == initial
  end

  test "unconfigured runtime is immediately readable and does not start probes" do
    runtime = start_supervised!({Extension, name: nil, settings: []})
    assert %{status: :unconfigured, checked_at: nil} = Extension.snapshot(server: runtime)
    assert %{response_time_us: nil} = Extension.snapshot(server: runtime)
  end

  test "a missing runtime has the exact unavailable health snapshot" do
    runtime = start_supervised!({Extension, name: nil, settings: []})
    monitor = Process.monitor(runtime)
    stop_supervised!(Extension)
    assert_receive {:DOWN, ^monitor, :process, ^runtime, _reason}

    assert %Health{
             status: :unreachable,
             reason: :runtime_unavailable,
             checked_at: nil,
             response_time_us: nil
           } = Extension.snapshot(server: runtime)
  end

  test "invalid configuration cannot prevent runtime startup" do
    runtime = start_supervised!({Extension, name: nil, settings: [socket_path: "relative.sock"]})
    assert %{status: :error, reason: :invalid_configuration} = Extension.snapshot(server: runtime)
    assert %{response_time_us: nil} = Extension.snapshot(server: runtime)
  end

  test "a stalled external peer cannot block snapshot reads or outlive the probe deadline" do
    directory = Path.join(System.tmp_dir!(), "ze-#{System.unique_integer([:positive])}")
    settings = Zaq.ExtensionGateway.certificates!(directory)
    path = Path.join(directory, "gateway.sock")
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ifaddr: {:local, path}])
    File.chmod!(path, 0o600)

    on_exit(fn ->
      :gen_tcp.close(listener)
      File.rm_rf!(directory)
    end)

    runtime = start_supervised!({Extension, name: nil, settings: settings, probe_timeout_ms: 500})
    assert Extension.snapshot(server: runtime).status in [:checking, :unreachable]
    {:ok, socket} = :gen_tcp.accept(listener, 2_000)
    assert Extension.snapshot(server: runtime).status in [:checking, :unreachable]
    assert %{reason: :timeout} = assert_snapshot(runtime, :unreachable)
    assert %{response_time_us: nil} = Extension.snapshot(server: runtime)
    assert {:ok, _client_hello} = :gen_tcp.recv(socket, 0, 2_000)
    assert {:error, :closed} = :gen_tcp.recv(socket, 0, 2_000)
  end

  defp assert_snapshot(runtime, status, attempts \\ 100)
  defp assert_snapshot(_runtime, _status, 0), do: flunk("health snapshot did not settle")

  defp assert_snapshot(runtime, status, attempts) do
    snapshot = Extension.snapshot(server: runtime)

    if snapshot.status == status do
      snapshot
    else
      Process.sleep(10)
      assert_snapshot(runtime, status, attempts - 1)
    end
  end
end
