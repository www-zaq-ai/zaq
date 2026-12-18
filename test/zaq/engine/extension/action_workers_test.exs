defmodule Zaq.Engine.Extension.ActionWorkersTest do
  use ExUnit.Case, async: false

  alias Zaq.Engine.Extension.ActionWorkers
  alias Zaq.Event

  test "a duplicate active invocation is rejected until the worker exits" do
    pool = start_supervised!({Task.Supervisor, []})
    id = Ecto.UUID.generate()
    gate = make_ref()
    event = event(id, gate)
    deadline = System.monotonic_time(:millisecond) + 60_000

    assert {:ok, worker} = ActionWorkers.dispatch(pool, event, deadline)
    assert_receive {:worker_started, ^gate, ^worker}, 1_000
    assert ActionWorkers.active?(pool, id)

    assert ActionWorkers.dispatch(pool, event, deadline) == {:error, :invalid_envelope}
    assert Task.Supervisor.children(pool) == [worker]

    monitor = Process.monitor(worker)
    send(worker, {:release_worker, gate})
    assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}, 1_000
    refute ActionWorkers.active?(pool, id)
  end

  test "a caller that dies before admission receives unavailable and starts no worker" do
    pool = start_supervised!({Task.Supervisor, []})
    id = Ecto.UUID.generate()
    gate = make_ref()
    event = event(id, gate)
    deadline = System.monotonic_time(:millisecond) + 60_000
    owner = self()

    tracker =
      start_supervised!(%{
        id: :isolated_action_workers,
        start: {GenServer, :start_link, [ActionWorkers, %{}]}
      })

    :sys.log(tracker, true)
    :sys.suspend(tracker)

    caller_pid =
      try do
        caller =
          Task.Supervisor.async_nolink(pool, fn ->
            receive do
              :dispatch ->
                :gen_server.send_request(tracker, {:dispatch, pool, event, deadline})
                send(owner, {:dispatch_queued, self()})
                :ok
            end
          end)

        caller_pid = caller.pid
        monitor = Process.monitor(caller_pid)
        send(caller_pid, :dispatch)
        assert_receive {:dispatch_queued, ^caller_pid}, 1_000
        assert_receive {:DOWN, ^monitor, :process, ^caller_pid, :normal}, 1_000
        caller_pid
      after
        :sys.resume(tracker)
      end

    assert GenServer.call(tracker, {:active?, {pool, id}}) == false
    {:ok, events} = :sys.log(tracker, :get)

    assert Enum.any?(
             events,
             &match?({:out, {:error, :unavailable}, {^caller_pid, _tag}, _state}, &1)
           )

    assert Task.Supervisor.children(pool) == []
  end

  test "an already expired deadline starts no worker" do
    pool = start_supervised!({Task.Supervisor, []})
    id = Ecto.UUID.generate()
    gate = make_ref()
    event = event(id, gate)
    deadline = System.monotonic_time(:millisecond) - 1

    assert ActionWorkers.dispatch(pool, event, deadline) == {:error, :deadline_exceeded}
    refute ActionWorkers.active?(pool, id)
    assert Task.Supervisor.children(pool) == []
  end

  def await_release(owner, gate) do
    send(owner, {:worker_started, gate, self()})

    receive do
      {:release_worker, ^gate} -> :ok
    end
  end

  defp event(id, gate) do
    Event.new(
      %{module: __MODULE__, function: :await_release, args: [self(), gate]},
      :engine,
      type: :async,
      trace_id: id,
      opts: [action: :invoke, track_dispatch: true, confidential: true]
    )
  end
end
