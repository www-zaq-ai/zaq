defmodule Zaq.Engine.Extension.RustInteroperabilityTest do
  use Zaq.DataCase, async: false

  import Zaq.AccountsFixtures

  alias GRPC.Client.Connection
  alias Zaq.Accounts
  alias Zaq.Agent.Tools.ActionContract
  alias Zaq.Engine.Extension
  alias Zaq.Engine.Extension.Client
  alias Zaq.Engine.Extension.HttpCredentials.{SaveCredential, SaveProvider}

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    GatewayEnvelope,
    UiArgument,
    UiDiscover,
    UiFormValues,
    UiManifestInvalidated,
    UiTarget,
    UiValue,
    UiVersionedKey
  }

  alias Zaq.Event
  alias Zaq.ExtensionGateway.ControlledHttp
  alias Zaq.ExtensionGateway.Rust
  alias Zaq.NodeRouter
  alias Zaq.System, as: SystemConfig
  alias Zaq.System.SecretConfig
  alias ZaqWeb.Components.ExtensionUI.Client, as: BOClient

  @tag :commercial_gateway
  test "the existing Rust probe discovers and reads scoped HTTP credentials over the unchanged wire" do
    assert {:ok, ["GatewayEnrollment"]} =
             SystemConfig.replace_http_authorization_schemes(["GatewayEnrollment"])

    context = %{extension: true, event_opts: [confidential: true]}

    assert {:ok, %{id: provider_id}} =
             ActionContract.execute(
               SaveProvider,
               %{
                 name: "Interop provider",
                 authorization_scheme: "GatewayEnrollment",
                 host_patterns: ["portal.example.com"],
                 enabled: true
               },
               context
             )

    assert {:ok, %{id: id, name: name}} =
             ActionContract.execute(
               SaveCredential,
               %{name: "Interop token", provider_id: provider_id, token: "fixture-token"},
               context
             )

    root = Path.join(System.tmp_dir!(), "zgh-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    arguments = Path.join(root, "arguments.json")
    File.write!(arguments, Jason.encode!(%{provider_id: provider_id}))

    gateway =
      Rust.start!(root,
        binary: System.fetch_env!("GATEWAY_ACTION_PROBE_BINARY"),
        args: ["http.list_credentials", arguments],
        notify: self()
      )

    on_exit(fn -> Rust.stop(gateway) end)
    supervisor = start_supervised!({Task.Supervisor, []})

    start_supervised!(
      {Extension, name: nil, settings: [shared_root: root], action_supervisor: supervisor}
    )

    output = await_probe(gateway, "")

    expected_size =
      byte_size(Jason.encode!(%{items: [%{id: id, name: name, provider_id: provider_id}]}))

    assert output =~ "output schema present true"
    assert output =~ "SYNC: result JSON #{expected_size} bytes"
    assert output =~ "ASYNC: result JSON #{expected_size} bytes"
  end

  @tag :commercial_gateway
  test "real Rust settings Actions use the authenticated stream and private ZAQ settings" do
    binary = System.fetch_env!("GATEWAY_ACTION_PROBE_BINARY")
    portal_url = "https://example.test/portal"
    previous_url = Application.fetch_env(:zaq, :user_portal_base_url)
    Application.put_env(:zaq, :user_portal_base_url, portal_url)

    on_exit(fn ->
      case previous_url do
        {:ok, value} -> Application.put_env(:zaq, :user_portal_base_url, value)
        :error -> Application.delete_env(:zaq, :user_portal_base_url)
      end
    end)

    root = Path.join(System.tmp_dir!(), "zgs-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    gateway =
      Rust.start!(root,
        binary: binary,
        args: ["--system-settings", portal_url],
        notify: self()
      )

    on_exit(fn -> Rust.stop(gateway) end)
    action_supervisor = start_supervised!({Task.Supervisor, []})

    start_supervised!(
      {Extension, name: nil, settings: [shared_root: root], action_supervisor: action_supervisor}
    )

    await_probe(gateway, "")

    stored = SystemConfig.get_config("system.extension.gateway_state.installation_state")
    assert {:ok, value} = SecretConfig.decrypt_strict(stored)
    refute value == ""
  end

  @tag :commercial_gateway
  test "real Rust Connect lists and describes Actions and executes concurrent SYNC and ASYNC over mTLS UDS" do
    binary =
      System.get_env("GATEWAY_ACTION_PROBE_BINARY") ||
        raise "Set GATEWAY_ACTION_PROBE_BINARY to the built action_probe diagnostic"

    directory = Path.join(System.tmp_dir!(), "zap-#{System.unique_integer([:positive])}")
    File.mkdir_p!(directory)
    settings = [shared_root: directory]
    on_exit(fn -> File.rm_rf!(directory) end)
    arguments = Path.join(directory, "arguments.json")
    File.write!(arguments, ~s({"value":2.0,"amount":3.0}))

    gateway =
      Rust.start!(directory, binary: binary, args: ["arithmetic.add", arguments], notify: self())

    on_exit(fn -> Rust.stop(gateway) end)
    action_supervisor = start_supervised!({Task.Supervisor, []})

    start_supervised!(
      {Extension, name: nil, settings: settings, action_supervisor: action_supervisor}
    )

    output = await_probe(gateway, "")
    assert output =~ "ListActions:"
    assert output =~ "DescribeAction:"
    assert output =~ "ASYNC RELAYED consumed and receipted"
    assert output =~ "Action exchange succeeded"
  end

  defp await_probe(gateway, output) do
    receive do
      {:gateway_binary_output, ^gateway, bytes} -> await_probe(gateway, output <> bytes)
      {:gateway_binary_exit, ^gateway, 0} -> output
      {:gateway_binary_exit, ^gateway, status} -> flunk("Rust probe exited #{status}: #{output}")
    after
      15_000 -> flunk("Rust Action probe did not complete: #{output}")
    end
  end

  @tag :commercial_gateway
  test "real Rust Health interoperates with the checked-in protobuf bindings over secure UDS" do
    directory = Path.join(System.tmp_dir!(), "zr-#{System.unique_integer([:positive])}")
    settings = [shared_root: directory]
    on_exit(fn -> File.rm_rf!(directory) end)
    gateway = Rust.start!(directory)
    on_exit(fn -> Rust.stop(gateway) end)

    name = make_ref()
    assert {:ok, :healthy} = Client.health(settings: settings, connection_name: name)
    assert {:error, :not_started} = Connection.get_channel(name)
    assert {:ok, :healthy} = Client.health(settings: settings)
  end

  @tag :commercial_gateway
  test "the running Engine discovers fresh TLS credentials after a Gateway restart" do
    root = Path.join(System.tmp_dir!(), "zr-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(root) end)
    first = Rust.start!(root)
    on_exit(fn -> Rust.stop(first) end)

    runtime =
      start_supervised!(
        {Extension, name: nil, settings: [shared_root: root], poll_interval_ms: 50}
      )

    old = await_state(runtime, &(&1.health.status == :healthy))
    Rust.stop(first)
    restarted = Rust.start!(root)
    on_exit(fn -> Rust.stop(restarted) end)

    current =
      await_state(runtime, fn state ->
        state.health.status == :healthy and
          state.managed.credential_generation != old.managed.credential_generation
      end)

    assert current.alternate == nil
    assert current.managed.stream_id != old.managed.stream_id
  end

  @tag :handover_fixture
  test "real Rust and ZAQ hot-renew leaf and CA credentials while the Engine stays up" do
    fixture = System.fetch_env!("GATEWAY_HANDOVER_FIXTURE")
    cli = System.fetch_env!("GATEWAY_CTL_BINARY")
    {:ok, _} = SystemConfig.set_config("outbound_http.enabled", true)
    {:ok, _} = SystemConfig.set_config("outbound_http.block_loopback", false)
    listener = start_supervised!({Bandit, plug: {ControlledHttp, self()}, port: 0})
    {:ok, {_address, port}} = ThousandIsland.listener_info(listener)

    for {mode, roots} <- [{"leaf", 1}, {"ca", 2}] do
      root = Path.join(System.tmp_dir!(), "zh-#{System.unique_integer([:positive])}")

      gateway =
        Rust.start!(root,
          binary: fixture,
          args: ["--ignored", "--exact", "zaq_#{mode}_handover_fixture", "--nocapture"],
          notify: self()
        )

      on_exit(fn ->
        Rust.stop(gateway)
        File.rm_rf!(root)
      end)

      worker_pool = start_supervised!({Task.Supervisor, []}, id: make_ref())

      runtime =
        start_supervised!(
          {Extension, name: nil, settings: [shared_root: root], action_supervisor: worker_pool},
          id: make_ref()
        )

      old = await_state(runtime, fn state -> state.health.status == :healthy end)
      socket = Path.join(root, "service.control.sock")
      arguments = Path.join(root, "arguments.json")

      File.write!(
        arguments,
        Jason.encode!(%{method: "GET", url: "http://127.0.0.1:#{port}/private"})
      )

      mode_arg = if mode == "leaf", do: "sync", else: "async"

      operation =
        Task.async(fn ->
          System.cmd(cli, [
            "actions",
            "execute",
            "general.http_request",
            "--args",
            arguments,
            "--mode",
            mode_arg,
            "--socket",
            socket
          ])
        end)

      assert_receive {:http_waiting, worker}, 2_000
      assert true == Rust.rotate(gateway)

      current =
        await_state(runtime, fn state ->
          state.health.status == :healthy and
            state.managed.stream_id != old.managed.stream_id and
            state.alternate != nil
        end)

      assert current.managed.credential_generation != old.managed.credential_generation
      assert current.alternate.managed == old.managed

      assert {_error, 3} =
               System.cmd(
                 cli,
                 ["actions", "list", "--session", old.managed.stream_id, "--socket", socket],
                 stderr_to_stdout: true
               )

      assert {_actions, 0} = System.cmd(cli, ["actions", "list", "--socket", socket])
      send(worker, :release)
      assert {result, 0} = Task.await(operation)
      assert result =~ "response-marker"
      refute_receive {:http_waiting, _}, 100
      await_state(runtime, &is_nil(&1.alternate))

      manifest = root |> Path.join("current/manifest") |> File.read!() |> Jason.decode!()
      assert manifest["credential_generation"] == current.managed.credential_generation
      assert length(manifest["ca_cert_paths"]) == roots
      {sessions, 0} = System.cmd(cli, ["sessions", "--socket", socket])
      assert [%{"id" => id, "state" => "active"}] = Jason.decode!(sessions)["sessions"]
      assert id == current.managed.stream_id
      assert {_actions, 0} = System.cmd(cli, ["actions", "list", "--socket", socket])
    end
  end

  @tag :ui_catalog_fixture
  test "real Rust discovery refreshes the ZAQ catalog on invalidation, handover and reconnect" do
    fixture = System.fetch_env!("GATEWAY_UI_CATALOG_FIXTURE")
    root = Path.join(System.tmp_dir!(), "zu-#{System.unique_integer([:positive])}")

    gateway =
      Rust.start!(root,
        binary: fixture,
        args: ["--ignored", "--exact", "zaq_ui_catalog_fixture", "--nocapture"]
      )

    on_exit(fn ->
      Rust.stop(gateway)
      File.rm_rf!(root)
    end)

    discover = %UiDiscover{
      renderer_offers: [%UiVersionedKey{key: "zaq.display.text", version: 1}]
    }

    placement = [sections: ["system"], icons: ["settings"]]
    topic = Extension.ui_catalog_topic()
    Phoenix.PubSub.subscribe(Zaq.PubSub, topic)

    runtime =
      start_supervised!(
        {Extension, name: nil, settings: [shared_root: root], ui_catalog: {discover, placement}}
      )

    assert_receive {:extension_ui_catalog_changed, ^runtime}, 5_000
    assert {:ok, {generation, 0}, initial} = Extension.ui_catalog(server: runtime)
    assert [%{provider_id: "checkpoint.inventory"}] = initial.providers

    assert Map.has_key?(
             initial.declarations,
             {"checkpoint.inventory", :DECLARATION_ROLE_PAGE, "home"}
           )

    assert Map.has_key?(
             initial.declarations,
             {"checkpoint.inventory", :DECLARATION_ROLE_MENU, "home"}
           )

    assert Map.has_key?(initial.renderers, "zaq.display.text")

    observe_invalidation(runtime)
    assert Rust.invalidate_catalog(gateway)
    assert_receive {:catalog_invalidated, id, revision}, 5_000
    assert {:ok, _} = Ecto.UUID.cast(id)
    assert_receive {:extension_ui_catalog_changed, ^runtime}, 5_000
    assert_receive {:extension_ui_catalog_changed, ^runtime}, 5_000
    assert {:ok, {^generation, 1}, refreshed} = Extension.ui_catalog(server: runtime)
    assert [%{provider_id: "checkpoint.audit"}] = refreshed.providers
    assert refreshed.revision == revision
    refute refreshed.revision == initial.revision

    assert Rust.rotate(gateway)
    assert_receive {:extension_ui_catalog_changed, ^runtime}, 5_000
    assert_receive {:extension_ui_catalog_changed, ^runtime}, 5_000
    assert {:ok, {successor, 0}, rotated} = Extension.ui_catalog(server: runtime)
    assert [%{provider_id: "checkpoint.audit"}] = rotated.providers
    refute successor == generation
    refute rotated.revision == refreshed.revision

    assert {:error, :stale} =
             Extension.ui_exchange({generation, 1}, :discover, discover, server: runtime)

    %{reader: reader} = await_state(runtime, &is_nil(&1.alternate))
    Process.exit(reader.pid, :kill)
    assert_receive {:extension_ui_catalog_changed, ^runtime}, 5_000
    assert_receive {:extension_ui_catalog_changed, ^runtime}, 5_000
    assert {:ok, {reconnected, 0}, latest} = Extension.ui_catalog(server: runtime)
    assert [%{provider_id: "checkpoint.audit"}] = latest.providers
    refute reconnected == successor
    refute latest.revision == rotated.revision
  end

  @tag :ui_inventory_fixture
  test "real inventory interactions stay bound to the BO session and the opened drawer" do
    runtime = start_inventory_peer()
    user = super_admin_fixture(%{must_change_password: false})
    actor = BOClient.actor(user, Ecto.UUID.generate())
    other_session = %{actor | ui_session: Ecto.UUID.generate()}
    operation = fn request, identity -> dispatch_inventory(runtime, request, identity) end

    assert {:ok, %{instance: inventory}} = operation.(inventory_page(), actor)

    open = %{operation: :interact, instance: inventory, gesture: {:node, 5}}
    assert {:error, :stale} = operation.(open, other_session)
    assert {:error, :stale} = operation.(%{open | gesture: {:node, 4}}, actor)

    assert {:ok, %{effect: {:drawer_open, %{parent: ^inventory, grant: grant}}}} =
             operation.(open, actor)

    drawer = %{operation: :render, surface: :drawer, parent: inventory, grant: grant}
    assert {:error, :stale} = operation.(drawer, other_session)
    assert {:ok, %{instance: editing}} = operation.(drawer, actor)
    assert {:error, :stale} = operation.(drawer, actor)

    values = %UiFormValues{
      fields: [%UiArgument{id: "show-low-stock", value: %UiValue{value: {:boolean_value, false}}}]
    }

    save = %{
      operation: :interact,
      instance: editing,
      gesture: {:node, 4},
      submission: {:values, values}
    }

    assert {:ok, %{receipt: %{status: :MUTATION_STATUS_UNCHANGED}}} = operation.(save, actor)
    assert {:error, :stale} = operation.(save, actor)

    staff = user_fixture(%{must_change_password: false})
    assert {:ok, downgraded} = Accounts.update_user(user, %{role_id: staff.role_id})
    assert {:error, :unauthorized} = operation.(open, actor)
    assert {:ok, _} = Accounts.update_user(downgraded, %{role_id: user.role_id})
    assert {:error, :stale} = operation.(open, actor)
  end

  @tag :ui_split_node_fixture
  test "a remote BO client reads and opens a drawer through the Engine and the real Rust peer" do
    runtime = start_inventory_peer()
    {peer, bo_node} = start_bo_peer()
    assert :peer.call(peer, Process, :whereis, [Zaq.Engine.Supervisor]) == nil
    assert is_pid(Process.whereis(Zaq.Engine.Supervisor))

    view_pid = :peer.call(peer, :erlang, :spawn, [:timer, :sleep, [:infinity]])
    assert node(view_pid) == bo_node
    user = super_admin_fixture(%{must_change_password: false})
    actor = BOClient.actor(user, Ecto.UUID.generate())

    dispatch = fn request, identity ->
      :peer.call(peer, BOClient, :request, [request, identity, runtime, view_pid], 10_000)
    end

    assert {:ok, _context, _catalog} = dispatch.(%{operation: :catalog}, actor)
    assert {:ok, %{instance: inventory}} = dispatch.(inventory_page(), actor)
    open = %{operation: :interact, instance: inventory, gesture: {:node, 5}}
    assert {:error, :stale} = dispatch.(open, %{actor | ui_session: Ecto.UUID.generate()})

    assert {:ok, %{effect: {:drawer_open, %{parent: ^inventory, grant: grant}}}} =
             dispatch.(open, actor)

    drawer = %{operation: :render, surface: :drawer, parent: inventory, grant: grant}
    assert {:ok, %{instance: _drawer}} = dispatch.(drawer, actor)

    assert :ok = :peer.stop(peer)
    await_state(runtime, &(&1.ui_scopes == %{}))
    assert {:error, :stale} = dispatch_inventory(runtime, open, actor)
  end

  defp start_bo_peer do
    unless Node.alive?() do
      assert {_, 0} = System.cmd("epmd", ["-daemon"])
      name = String.to_atom("extension_engine_#{System.unique_integer([:positive])}")
      assert {:ok, _} = :net_kernel.start([name, :shortnames])
      on_exit(fn -> if Node.alive?(), do: :net_kernel.stop() end)
    end

    paths = Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
    name = String.to_atom("extension_bo_#{System.unique_integer([:positive])}")

    {:ok, peer, bo_node} =
      :peer.start_link(%{
        name: name,
        connection: :standard_io,
        args: [~c"+S", ~c"2", ~c"-setcookie", Atom.to_charlist(Node.get_cookie()) | paths]
      })

    Process.unlink(peer)
    on_exit(fn -> if Process.alive?(peer), do: :peer.stop(peer) end)
    assert Node.connect(bo_node)
    {peer, bo_node}
  end

  defp start_inventory_peer do
    fixture = System.fetch_env!("GATEWAY_UI_INVENTORY_FIXTURE")
    root = Path.join(System.tmp_dir!(), "zi-#{System.unique_integer([:positive])}")

    gateway =
      Rust.start!(root,
        binary: fixture,
        args: ["--ignored", "--exact", "zaq_ui_inventory_fixture", "--nocapture"]
      )

    on_exit(fn ->
      Rust.stop(gateway)
      File.rm_rf!(root)
    end)

    discover = %UiDiscover{
      slots: [%UiVersionedKey{key: "addons.drawer", version: 1}],
      renderer_offers:
        for key <- ~w(zaq.group.stack zaq.display.heading zaq.display.icon zaq.link.named
                      zaq.button.standard zaq.form.standard zaq.field.checkbox) do
          %UiVersionedKey{key: key, version: 1}
        end
    }

    placement = [sections: ["system"], icons: ["settings"], drawer_slots: ["addons.drawer"]]

    runtime =
      start_supervised!(
        {Extension, name: nil, settings: [shared_root: root], ui_catalog: {discover, placement}}
      )

    await_state(runtime, &match?({:ok, _}, &1.ui_catalog.result))
    runtime
  end

  defp inventory_page do
    target = %UiTarget{
      provider_id: "checkpoint.inventory-b",
      destination: {:page_id, "inventory"}
    }

    %{operation: :render, surface: :page, target: target}
  end

  defp dispatch_inventory(runtime, request, actor) do
    request
    |> Event.new(:engine,
      actor: actor,
      opts: [action: :extension_ui, confidential: true, server: runtime]
    )
    |> NodeRouter.dispatch()
    |> Map.fetch!(:response)
  end

  defp observe_invalidation(runtime) do
    hook = fn owner, event, _state ->
      case event do
        {:in,
         {:"$gen_call", _from,
          {:extension_frame, _generation,
           %GatewayEnvelope{
             request_id: id,
             payload:
               {:ui_manifest_invalidated, %UiManifestInvalidated{manifest_revision: revision}}
           }, _received_at}}} ->
          send(owner, {:catalog_invalidated, id, revision})

        _ ->
          :ok
      end

      owner
    end

    :ok = :sys.install(runtime, {make_ref(), hook, self()})
  end

  defp await_state(runtime, predicate, attempts \\ 250)
  defp await_state(_runtime, _predicate, 0), do: flunk("managed handover did not settle")

  defp await_state(runtime, predicate, attempts) do
    state = :sys.get_state(runtime)

    if predicate.(state) do
      state
    else
      Process.sleep(20)
      await_state(runtime, predicate, attempts - 1)
    end
  end
end
