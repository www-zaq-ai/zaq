defmodule Zaq.Engine.ResourceLifecycleTest do
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Zaq.Agent.Tools.Web.CloseBrowserSession
  alias Zaq.Engine.ResourceLifecycle
  alias Zaq.NodeRouter
  alias Zaq.ResourceLifecycle.Events
  alias Zaq.TestSupport.ResourceLifecyclePeer

  test "lifecycle authority accepts its configured node and reports unavailable without a coordinator" do
    cookie = Ecto.UUID.generate() |> String.to_charlist()
    {peer, peer_node} = start_peer(cookie)
    event = Events.finish(holder())

    :peer.call(peer, Application, :put_env, [:zaq, :resource_lifecycle_engine_node, peer_node])

    assert {:error, :lifecycle_unavailable} =
             :peer.call(peer, ResourceLifecycle, :handle_event, [event, :finish_resource_holder]).response

    assert :ok = :peer.call(peer, ResourceLifecyclePeer, :start_engine, [])

    assert :ok =
             :peer.call(peer, ResourceLifecycle, :handle_event, [event, :finish_resource_holder]).response
  end

  test "malformed registration fields are rejected without poisoning the key" do
    cleanup = cleanup_event()

    for kind <- [:generation, :owner, :cleanup] do
      key = resource()
      holder = holder()

      {invalid, expected} =
        case kind do
          :generation ->
            {Events.register(put_elem(key, 2, nil), holder, cleanup, [self()]),
             :invalid_lifecycle_event}

          :owner ->
            {Events.register(key, holder, cleanup, [self(), :not_a_pid]), :invalid_owner}

          :cleanup ->
            {Events.register(key, holder, nil, [self()]), :invalid_cleanup_event}
        end

      assert {:error, ^expected} = dispatch(invalid)

      assert {:ok, %{resource: ^key}} =
               dispatch(Events.register(key, holder, cleanup, [self()]))

      assert :ok = dispatch(Events.finish(holder))
    end
  end

  test "disconnected remote owners are rejected" do
    cookie = Ecto.UUID.generate() |> String.to_charlist()
    {peer, peer_node} = start_peer(cookie)
    remote = :peer.call(peer, ResourceLifecyclePeer, :start_owner, [])
    refute peer_node in Node.list(:connected)

    assert {:error, :invalid_owner} =
             dispatch(Events.register(resource(), holder(), cleanup_event(), [remote]))

    :peer.call(peer, Process, :exit, [remote, :kill])
  end

  test "incarnations reject conflicting uses and settle before cleanup" do
    key = resource()
    holder = holder()
    token = make_ref()
    cleanup = test_cleanup_event(key)

    assert {:ok, %{resource: ^key}} =
             dispatch(Events.register(key, holder, cleanup, [self()], {token, self()}))

    assert {:error, :resource_conflict} =
             dispatch(Events.register(renew(key), holder, cleanup, [self()]))

    assert {:ok, %{resource: ^key}} =
             dispatch(Events.register(key, holder, cleanup, [self()], {token, self()}))

    other_pid = start_supervised!({Agent, fn -> :alive end}, restart: :temporary)

    assert {:error, :invalid_invocation} =
             dispatch(Events.register(key, holder, cleanup, [self()], {token, other_pid}))

    assert {:error, :invalid_invocation} =
             dispatch(Events.register(key, holder, cleanup, [self()], {nil, self()}))

    assert :ok = dispatch(Events.settle(renew(key), token, :keep))
    fresh_token = make_ref()
    assert :ok = dispatch(Events.settle(key, fresh_token, :keep))
    assert :ok = dispatch(Events.finish(holder))

    assert {:error, :resource_closing} =
             dispatch(Events.register(renew(key), holder(), cleanup, [self()]))

    assert :ok = dispatch(Events.settle(key, token, :keep))
    assert_receive {:cleanup_started, ^key, _cleanup_pid}, 5_000
    assert_receive {:cleanup_finished, ^key}, 5_000
  end

  test "invocation owner death settles use and starts cleanup" do
    key = resource()
    holder = holder()
    invocation_owner = start_supervised!({Agent, fn -> :alive end}, restart: :temporary)

    assert {:ok, %{resource: ^key}} =
             dispatch(
               Events.register(
                 key,
                 holder,
                 test_cleanup_event(key),
                 [self()],
                 {make_ref(), invocation_owner}
               )
             )

    monitor = Process.monitor(invocation_owner)
    Agent.stop(invocation_owner)
    assert_receive {:DOWN, ^monitor, :process, ^invocation_owner, _}, 5_000
    assert_receive {:cleanup_started, ^key, _pid}, 5_000
    assert_receive {:cleanup_finished, ^key}, 5_000
  end

  test "cleanup timeout kills attempt, retries, ignores stale messages and retires incarnation" do
    key = resource()
    holder = holder()
    cleanup = test_cleanup_event(key, block: true)
    assert {:ok, _} = dispatch(Events.register(key, holder, cleanup, [self()]))

    task_supervisor = start_supervised!(Task.Supervisor)

    close =
      Task.Supervisor.async(task_supervisor, fn ->
        dispatch(Events.close(identity(key), holder))
      end)

    assert_receive {:cleanup_started, ^key, first_pid}, 5_000
    lifecycle = Process.whereis(ResourceLifecycle)
    state = :sys.get_state(lifecycle)

    [{ref, %{pid: ^first_pid}}] =
      Enum.filter(state.jobs, fn {_ref, job} -> job.pid == first_pid end)

    send(lifecycle, {:cleanup, key})
    send(lifecycle, {make_ref(), :ok})
    assert :ok = dispatch(Events.release(key, holder))
    first_monitor = Process.monitor(first_pid)
    send(lifecycle, {:cleanup_timeout, ref})

    assert_receive {:DOWN, ^first_monitor, :process, ^first_pid, :killed}, 5_000
    assert_receive {:cleanup_started, ^key, retry_pid}, 5_000
    refute retry_pid == first_pid
    send(retry_pid, {:allow_cleanup, key})
    assert :ok = Task.await(close, 5_000)

    assert {:error, :stale_resource} =
             dispatch(Events.register(key, holder(), cleanup_event(), [self()]))
  end

  test "completion fences late registrations even when there were no resources" do
    holder = holder()
    assert :ok = dispatch(Events.finish(holder))
    assert :ok = dispatch(Events.finish(holder))
    assert {:error, :holder_closed} = dispatch(registration(resource(), holder))
  end

  test "a retired generation cannot register or release a reopened resource" do
    resource = resource()
    next = put_elem(resource, 2, make_ref())
    holder = holder()
    other = holder()
    cleanup = cleanup_event()
    invocation = make_ref()

    assert {:ok, _} =
             dispatch(Events.register(resource, holder, cleanup, [self()], {invocation, self()}))

    assert :ok = dispatch(Events.settle(resource, invocation, :keep))
    assert {:ok, _} = dispatch(Events.close(identity(resource), holder))
    assert {:ok, opened} = dispatch(Events.register(next, other, cleanup, [self()]))

    assert {:error, :stale_resource} =
             dispatch(Events.register(resource, other, cleanup, [self()]))

    assert :ok = dispatch(Events.release(resource, other))
    assert {:ok, ^opened} = dispatch(Events.register(next, other, cleanup, [self()]))
    assert :ok = dispatch(Events.finish(other))
  end

  test "remote owner death releases only that holder on the Engine node" do
    original_node = node()
    cookie = Ecto.UUID.generate() |> String.to_charlist()
    {engine, engine_node} = start_peer(cookie)
    {agent, _agent_node} = start_peer(cookie)
    assert :ok = :peer.call(engine, ResourceLifecyclePeer, :start_engine, [])
    assert :ok = :peer.call(agent, ResourceLifecyclePeer, :start_agent, [engine_node], 15_000)
    assert nil == :peer.call(agent, Process, :whereis, [ResourceLifecycle])

    remote = :peer.call(agent, ResourceLifecyclePeer, :start_owner, [])
    local = :peer.call(engine, ResourceLifecyclePeer, :start_owner, [])
    resource = resource()
    holder = holder()
    other = holder()
    cleanup = :peer.call(agent, ResourceLifecyclePeer, :cleanup_event, [absent_session()])
    remote_registration = Events.register(resource, holder, cleanup, [remote])
    local_registration = Events.register(resource, other, cleanup, [local])

    assert {:ok, %{resource: ^resource}} = dispatch(agent, remote_registration)
    assert {:ok, %{resource: ^resource}} = dispatch(engine, local_registration)
    assert true = :peer.call(agent, Process, :exit, [remote, :kill])

    assert_eventually(fn ->
      dispatch(agent, remote_registration) == {:error, :holder_closed}
    end)

    assert {:ok, %{resource: ^resource}} = dispatch(engine, local_registration)
    assert :ok = dispatch(engine, Events.finish(other))
    next = Events.register(renew(resource), holder(), cleanup, [local])

    assert_eventually(fn ->
      match?({:ok, _}, dispatch(engine, next))
    end)

    assert node() == original_node
  end

  test "closing fences admission but waits for both concurrent invocations" do
    resource = resource()
    holder = holder()
    first = make_ref()
    second = make_ref()

    assert {:ok, %{resource: ^resource}} =
             dispatch(
               Events.register(resource, holder, cleanup_event(), [self()], {first, self()})
             )

    assert {:ok, %{resource: ^resource}} =
             dispatch(
               Events.register(
                 renew(resource),
                 holder,
                 cleanup_event(),
                 [self()],
                 {second, self()}
               )
             )

    assert :ok = dispatch(Events.finish(holder))
    assert {:error, :holder_closed} = dispatch(registration(renew(resource), holder))
    assert :ok = dispatch(Events.settle(resource, first, :keep))
    assert {:error, :resource_closing} = dispatch(registration(renew(resource), holder()))
    assert :ok = dispatch(Events.settle(resource, second, :keep))

    assert_eventually(fn ->
      match?({:ok, _}, dispatch(registration(renew(resource), holder())))
    end)
  end

  test "explicit close detaches a shared holder and waits on the last holder's admitted use" do
    resource = resource()
    first = holder()
    last = holder()
    invocation = make_ref()
    cleanup = cleanup_event()

    assert {:ok, _} = dispatch(Events.register(resource, first, cleanup, [self()]))

    assert {:ok, _} =
             dispatch(Events.register(resource, last, cleanup, [self()], {invocation, self()}))

    assert :ok = dispatch(Events.close(identity(resource), first))
    closing = Task.async(fn -> dispatch(Events.close(identity(resource), last)) end)

    assert_eventually(fn ->
      dispatch(registration(renew(resource), holder())) == {:error, :resource_closing}
    end)

    refute Task.yield(closing, 0)
    assert :ok = dispatch(Events.settle(resource, invocation, :keep))
    assert {:ok, %{output: ""}} = Task.await(closing)
    assert :ok = dispatch(Events.close(identity(resource), last))
  end

  @tag :tmp_dir
  test "a failed cleanup is retried by Engine",
       %{tmp_dir: directory} do
    log = Path.join(directory, "attempts")
    permit = Path.join(directory, "permit")
    socket_dir = Path.join(directory, "socket")
    File.mkdir!(socket_dir)
    File.write!(Path.join(socket_dir, "test.pid"), "test")
    binary = Path.join(directory, "browser")

    File.write!(binary, """
    #!/bin/sh
    if [ ! -f "#{log}" ]; then
      echo retry > "#{log}"
      exit 42
    fi
    echo close >> "#{log}"
    while [ ! -f "#{permit}" ]; do sleep 0.02; done
    rm "$AGENT_BROWSER_SOCKET_DIR/test.pid"
    """)

    File.chmod!(binary, 0o700)
    resource = resource()
    holder = holder()
    cleanup = cleanup_event(%{socket_dir: socket_dir, name: "test", binary: binary})
    assert {:ok, _} = dispatch(Events.register(resource, holder, cleanup, [self()]))
    assert :ok = dispatch(Events.finish(holder))
    assert_eventually(fn -> File.read(log) == {:ok, "retry\nclose\n"} end)

    File.touch!(permit)
    assert_eventually(fn -> not File.exists?(socket_dir) end)
    assert File.read!(log) == "retry\nclose\n"

    assert_eventually(fn ->
      match?({:ok, _}, dispatch(registration(renew(resource), holder())))
    end)
  end

  property "releasing any strict subset of shared holders retains the resource" do
    check all(count <- integer(2..7), max_runs: 12) do
      resource = resource()
      cleanup = cleanup_event()
      holders = Enum.map(1..count, fn _ -> holder() end)
      {last, others} = List.pop_at(holders, -1)

      for holder <- holders do
        assert {:ok, _} = dispatch(Events.register(resource, holder, cleanup, [self()]))
        assert {:ok, _} = dispatch(Events.register(resource, holder, cleanup, [self()]))
      end

      for holder <- others do
        assert :ok = dispatch(Events.finish(holder))
        assert :ok = dispatch(Events.finish(holder))
      end

      assert {:ok, _} = dispatch(Events.register(resource, last, cleanup, [self()]))
      assert :ok = dispatch(Events.finish(last))
    end
  end

  defp holder, do: {:test_request, make_ref()}

  defp identity({type, id, _generation}), do: {type, id}
  defp resource, do: {:test_resource, make_ref(), make_ref()}
  defp renew(resource), do: put_elem(resource, 2, make_ref())

  defp registration(resource, holder) do
    Events.register(resource, holder, cleanup_event(), [self()])
  end

  defp cleanup_event, do: cleanup_event(absent_session())

  defp absent_session do
    socket_dir = Path.join(System.tmp_dir!(), "absent-browser-#{Ecto.UUID.generate()}")
    %{socket_dir: socket_dir, name: "test", binary: "agent-browser"}
  end

  defp cleanup_event(session), do: CloseBrowserSession.event(session)

  defp test_cleanup_event(key, opts \\ []) do
    Zaq.Event.new(
      %{action: :list, opts: [test_pid: self(), key: key, block: opts[:block]]},
      :engine,
      target_node: node(),
      opts: [
        action: :conversation,
        confidential: true,
        conversations_module: Zaq.TestSupport.ResourceLifecycleCleanup
      ]
    )
  end

  defp dispatch(event), do: NodeRouter.dispatch(event).response
  defp dispatch(peer, event), do: :peer.call(peer, NodeRouter, :dispatch, [event]).response

  defp start_peer(cookie) do
    paths = Enum.flat_map(:code.get_path(), &[~c"-pa", &1])

    {:ok, peer, name} =
      :peer.start_link(%{
        name: :peer.random_name(),
        connection: :standard_io,
        args: [~c"+S", ~c"2:2", ~c"-setcookie", cookie | paths]
      })

    Process.unlink(peer)
    on_exit(fn -> :peer.stop(peer) end)
    {peer, name}
  end

  defp assert_eventually(fun, attempts \\ 100)
  defp assert_eventually(fun, 0), do: assert(fun.())

  defp assert_eventually(fun, attempts) do
    unless fun.() do
      Process.sleep(20)
      assert_eventually(fun, attempts - 1)
    end
  end
end

defmodule Zaq.Engine.ResourceLifecycleAuthorityTest do
  use ExUnit.Case, async: false

  alias Zaq.Engine.ResourceLifecycle
  alias Zaq.ResourceLifecycle.Events

  test "configured authority accepts local node names and catches coordinator self-calls" do
    previous = Application.fetch_env(:zaq, :resource_lifecycle_engine_node)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:zaq, :resource_lifecycle_engine_node, value)
        :error -> Application.delete_env(:zaq, :resource_lifecycle_engine_node)
      end
    end)

    Application.put_env(:zaq, :resource_lifecycle_engine_node, node())
    holder = {:test_request, make_ref()}
    event = Events.close({:test_resource, make_ref()}, holder)
    assert :ok = ResourceLifecycle.handle_event(event, :close_resource_attachment).response

    Application.put_env(:zaq, :resource_lifecycle_engine_node, Atom.to_string(node()))
    assert :ok = ResourceLifecycle.handle_event(event, :close_resource_attachment).response

    Application.put_env(
      :zaq,
      :resource_lifecycle_engine_node,
      :nonmatching_resource_lifecycle_node
    )

    assert {:error, :lifecycle_unavailable} =
             ResourceLifecycle.handle_event(event, :close_resource_attachment).response

    Application.put_env(:zaq, :resource_lifecycle_engine_node, node())
    coordinator = Process.whereis(ResourceLifecycle)
    test_pid = self()
    ref = make_ref()

    # The coordinator's own synchronous call exits immediately; the handler turns it into an unavailable response.
    :sys.replace_state(coordinator, fn state ->
      response = ResourceLifecycle.handle_event(event, :close_resource_attachment).response
      send(test_pid, {ref, self(), response})
      state
    end)

    assert_receive {^ref, ^coordinator, {:error, :lifecycle_unavailable}}
    assert :ok = ResourceLifecycle.handle_event(event, :close_resource_attachment).response
    assert Process.whereis(ResourceLifecycle) == coordinator
  end
end

defmodule Zaq.TestSupport.ResourceLifecycleCleanup do
  def list_conversations(opts) do
    key = opts[:key]
    send(opts[:test_pid], {:cleanup_started, key, self()})

    if opts[:block] do
      receive do
        {:allow_cleanup, ^key} ->
          :ok
      after
        5_000 -> raise "timed out waiting for cleanup permission for #{inspect(key)}"
      end
    end

    send(opts[:test_pid], {:cleanup_finished, key})
    :ok
  end
end
