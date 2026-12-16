defmodule Zaq.Engine.ResourceLifecycleTest do
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Zaq.Agent.Tools.Web.CloseBrowserSession
  alias Zaq.Engine.ResourceLifecycle
  alias Zaq.NodeRouter
  alias Zaq.ResourceLifecycle.Events
  alias Zaq.TestSupport.ResourceLifecyclePeer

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
