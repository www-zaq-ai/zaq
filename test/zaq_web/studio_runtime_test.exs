defmodule ZaqWeb.StudioRuntimeTest do
  use ExUnit.Case, async: false

  alias Zaq.Accounts.{Role, User}
  alias ZaqWeb.StudioRuntime

  setup do
    refute Process.whereis(JidoStudio.Runtime)

    on_exit(fn ->
      Supervisor.terminate_child(JidoStudio.Supervisor, JidoStudio.Runtime)
      Supervisor.delete_child(JidoStudio.Supervisor, JidoStudio.Runtime)
      :telemetry.detach("jido-studio-trace-buffer")
    end)

    %{admin: %User{role: %Role{name: "admin"}}}
  end

  test "Studio is off at boot", %{admin: admin} do
    assert Application.get_env(:jido_studio, :auto_start_runtime) == false
    refute StudioRuntime.running?()
    assert StudioRuntime.authorized?(admin)
    assert :ets.info(:jido_studio_traces) == :undefined
    assert :ets.info(:jido_studio_persistence_docs) == :undefined
  end

  test "starts under the Studio supervisor and repeated starts reuse the runtime", %{admin: admin} do
    assert :ok = StudioRuntime.start(admin)
    pid = Process.whereis(JidoStudio.Runtime)
    assert StudioRuntime.running?()

    assert {JidoStudio.Runtime, ^pid, :supervisor, _} =
             List.keyfind(Supervisor.which_children(JidoStudio.Supervisor), JidoStudio.Runtime, 0)

    assert :ok = StudioRuntime.start(admin)
    assert Process.whereis(JidoStudio.Runtime) == pid
  end

  test "concurrent starts converge on one supervised runtime", %{admin: admin} do
    results =
      1..8
      |> Task.async_stream(fn _ -> StudioRuntime.start(admin) end)
      |> Enum.to_list()

    assert Enum.all?(results, &(&1 == {:ok, :ok}))
    assert StudioRuntime.running?()
    assert length(Supervisor.which_children(JidoStudio.Supervisor)) == 1
  end

  test "rejects absent and non-admin identities" do
    for user <- [nil, %User{}, %User{role: %Role{name: "staff"}}] do
      refute StudioRuntime.authorized?(user)
      assert {:error, :forbidden} = StudioRuntime.start(user)
    end

    refute StudioRuntime.running?()
  end

  test "super-admins can start Studio" do
    assert :ok = StudioRuntime.start(%User{role: %Role{name: "super_admin"}})
  end

  test "reports startup errors without claiming Studio is running", %{admin: admin} do
    start_supervised!(JidoStudio.TraceBuffer)
    assert {:error, _reason} = StudioRuntime.start(admin)
    refute StudioRuntime.running?()
  end

  test "restarts a supervised runtime after its child has stopped", %{admin: admin} do
    original_pid = stop_runtime_child(admin)

    assert :ok = StudioRuntime.start(admin)
    restarted_pid = Process.whereis(JidoStudio.Runtime)

    assert is_pid(restarted_pid)
    assert restarted_pid != original_pid
    assert StudioRuntime.running?()

    assert {JidoStudio.Runtime, ^restarted_pid, :supervisor, _} =
             List.keyfind(Supervisor.which_children(JidoStudio.Supervisor), JidoStudio.Runtime, 0)
  end

  test "reports an unavailable supervisor without stopping it", %{admin: admin} do
    supervisor_pid = Process.whereis(JidoStudio.Supervisor)
    assert is_pid(supervisor_pid)
    assert true = Process.unregister(JidoStudio.Supervisor)

    try do
      assert {:error, :unavailable} = StudioRuntime.start(admin)
      refute StudioRuntime.running?()
    after
      assert true = Process.register(supervisor_pid, JidoStudio.Supervisor)
      assert Process.whereis(JidoStudio.Supervisor) == supervisor_pid
    end
  end

  test "restarts when a competing supervisor restart succeeds first", %{admin: admin} do
    _original_pid = stop_runtime_child(admin)
    supervisor_pid = Process.whereis(JidoStudio.Supervisor)
    owner = self()
    ref = make_ref()
    hook_id = make_ref()

    hook = fn hook_state, event, _process_state ->
      case event do
        {:in, {:"$gen_call", _from, {:start_child, %{id: JidoStudio.Runtime}}}} ->
          send(owner, {:studio_start_received, ref})

          receive do
            {:release_studio_start, ^ref} -> :done
          after
            5_000 -> :done
          end

        _ ->
          hook_state
      end
    end

    assert :ok = :sys.install(supervisor_pid, {hook_id, hook, supervisor_pid})
    task = Task.async(fn -> StudioRuntime.start(admin) end)

    request_id =
      try do
        assert_receive {:studio_start_received, ^ref}, 2_000
        :gen_server.send_request(supervisor_pid, {:restart_child, JidoStudio.Runtime})
      after
        send(supervisor_pid, {:release_studio_start, ref})
        :sys.remove(supervisor_pid, hook_id)
      end

    assert {:reply, {:ok, competing_pid}} = :gen_server.receive_response(request_id, 2_000)
    assert :ok = Task.await(task, 2_000)
    assert Process.whereis(JidoStudio.Runtime) == competing_pid

    assert {JidoStudio.Runtime, ^competing_pid, :supervisor, _} =
             List.keyfind(
               Supervisor.which_children(JidoStudio.Supervisor),
               JidoStudio.Runtime,
               0
             )
  end

  test "propagates a failure while restarting a stopped runtime", %{admin: admin} do
    _original_pid = stop_runtime_child(admin)
    trace_buffer_pid = start_supervised!(JidoStudio.TraceBuffer)

    assert {:error,
            {:shutdown,
             {:failed_to_start_child, JidoStudio.TraceBuffer,
              {:already_started, ^trace_buffer_pid}}}} = StudioRuntime.start(admin)

    refute StudioRuntime.running?()

    assert {JidoStudio.Runtime, :undefined, :supervisor, _} =
             List.keyfind(Supervisor.which_children(JidoStudio.Supervisor), JidoStudio.Runtime, 0)
  end

  defp stop_runtime_child(admin) do
    assert :ok = StudioRuntime.start(admin)
    runtime_pid = Process.whereis(JidoStudio.Runtime)
    assert is_pid(runtime_pid)
    assert :ok = Supervisor.terminate_child(JidoStudio.Supervisor, JidoStudio.Runtime)
    refute StudioRuntime.running?()

    assert {JidoStudio.Runtime, :undefined, :supervisor, _} =
             List.keyfind(Supervisor.which_children(JidoStudio.Supervisor), JidoStudio.Runtime, 0)

    runtime_pid
  end
end
