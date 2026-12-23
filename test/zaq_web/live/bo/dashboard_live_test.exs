defmodule ZaqWeb.Live.BO.DashboardLiveTest do
  use ZaqWeb.ConnCase
  import Phoenix.LiveViewTest
  import Zaq.AccountsFixtures

  import Ecto.Query

  alias Zaq.Accounts
  alias Zaq.Accounts.User
  alias Zaq.Engine.Extension
  alias Zaq.Engine.Extension.ActionProtocol
  alias Zaq.Engine.Extension.Health

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    GatewayHello,
    LicenseDetail,
    LicenseEntitlement,
    LicensePage,
    LicenseSummary
  }

  alias Zaq.Event
  alias Zaq.ExtensionGateway
  alias Zaq.Repo
  alias Zaq.TestSupport.DashboardServicePeer

  setup %{conn: conn} do
    Zaq.PortalStubs.stub_portal_reachable()

    user = user_fixture(%{username: "testadmin"})
    {:ok, user} = Accounts.change_password(user, %{password: "StrongPass1!"})
    conn = conn |> init_test_session(%{user_id: user.id})
    %{conn: conn, user: user}
  end

  @tag timeout: 120_000
  test "discovers a running ingestion supervisor on a real peer and refreshes after node down",
       %{conn: conn} do
    original_distribution? = Node.alive?()
    original_node = node()

    on_exit(fn ->
      if not original_distribution? and Node.alive?() do
        assert :ok = :net_kernel.stop()
      end
    end)

    original_discovery_overrides = %{
      node_list_fun: Application.get_env(:zaq, :dashboard_live_node_list_fun),
      supervisor_running_on_node_fun:
        Application.get_env(:zaq, :dashboard_live_supervisor_running_on_node_fun)
    }

    Application.delete_env(:zaq, :dashboard_live_node_list_fun)
    Application.delete_env(:zaq, :dashboard_live_supervisor_running_on_node_fun)

    on_exit(fn ->
      restore_dashboard_runtime_env(original_discovery_overrides)
    end)

    if not original_distribution? do
      {_output, 0} = System.cmd("epmd", ["-daemon"])
      name = String.to_atom("dashboard_origin_#{System.unique_integer([:positive])}")
      {:ok, _} = :net_kernel.start([name, :shortnames])
    end

    assert Node.alive?()
    assert Node.list() == []

    peer_name = String.to_atom("dashboard_peer_#{System.unique_integer([:positive])}")
    paths = Enum.flat_map(:code.get_path(), &[~c"-pa", &1])

    {:ok, peer, peer_node} =
      :peer.start_link(%{
        name: peer_name,
        connection: :standard_io,
        args: [~c"+S", ~c"2", ~c"-setcookie", Atom.to_charlist(Node.get_cookie()) | paths]
      })

    Process.unlink(peer)

    on_exit(fn ->
      try do
        if Process.alive?(peer), do: :peer.stop(peer)
      after
        Node.monitor(peer_node, false)
        flush_peer_node_down(peer_node)

        try do
          unless Process.whereis(Zaq.Ingestion.Supervisor) do
            assert {:ok, _pid} =
                     Supervisor.restart_child(Zaq.Supervisor, Zaq.Ingestion.Supervisor)
          end

          assert is_pid(Process.whereis(Zaq.Ingestion.Supervisor))
        after
          if original_distribution? do
            assert node() == original_node
          end
        end
      end
    end)

    assert true = Node.connect(peer_node)
    assert [^peer_node] = Node.list()

    assert is_pid(:peer.call(peer, DashboardServicePeer, :start_ingestion, [], 30_000))
    assert is_pid(:peer.call(peer, :erlang, :whereis, [Zaq.Ingestion.Supervisor], 30_000))

    assert is_pid(Process.whereis(Zaq.Ingestion.Supervisor))

    assert :ok = Supervisor.terminate_child(Zaq.Supervisor, Zaq.Ingestion.Supervisor)
    refute Process.whereis(Zaq.Ingestion.Supervisor)

    {:ok, view, _html} = live(conn, ~p"/bo/dashboard")
    assert_dashboard_ingestion_row(view, peer_node, "Running")

    assert true = Node.monitor(peer_node, true)
    assert :ok = :peer.stop(peer)
    assert_receive {:nodedown, ^peer_node}, 30_000
    refute peer_node in Node.list()
    Phoenix.PubSub.local_broadcast(Zaq.PubSub, "node:events", {:node_down, peer_node})
    render(view)
    assert_dashboard_ingestion_row(view, nil, "Disabled")
  end

  defp assert_dashboard_ingestion_row(view, peer_node, status) do
    node_text = if peer_node, do: Atom.to_string(peer_node), else: "—"

    row_pattern =
      ~r/<td[^>]*>.*?Ingestion.*?<\/td>.*?<td[^>]*>.*?#{Regex.escape(node_text)}.*?<\/td>.*?<td[^>]*>.*?#{Regex.escape(status)}.*?<\/td>/s

    assert Enum.any?(Regex.scan(~r/<tr\b[^>]*>.*?<\/tr>/s, render(view)), fn [row] ->
             Regex.match?(row_pattern, row)
           end)
  end

  defp flush_peer_node_down(peer_node) do
    receive do
      {:nodedown, ^peer_node} -> flush_peer_node_down(peer_node)
    after
      0 -> :ok
    end
  end

  describe "extension health recovery" do
    test "a failed Engine read clears previously healthy timing", %{conn: conn, user: user} do
      start_extension_health_fixture()
      {:ok, view, _html} = live(conn, ~p"/bo/dashboard")
      assert_healthy_extension_health(view)

      {:ok, _user} = Accounts.update_user(user, %{must_change_password: true})
      :erlang.trace(view.pid, true, [:receive])

      on_exit(fn ->
        safely_disable_receive_trace(view.pid)
      end)

      send(view.pid, :refresh_extension_health)

      assert_receive {:trace, view_pid, :receive,
                      {:phoenix, :async_result,
                       {:start,
                        {_async_ref, nil, :extension_health,
                         {:ok, %Event{response: {:error, :unauthorized}}}}}}},
                     3_000

      assert view_pid == view.pid
      :sys.get_state(view.pid)
      assert_unreachable_extension_health(view)
      assert has_element?(view, "#dashboard-metric-documents-ingested[href='/bo/ingestion']")
    end

    test "a cancelled deadline cannot erase a later healthy result", %{conn: conn, user: user} do
      start_extension_health_fixture()
      {:ok, view, _html} = live(conn, ~p"/bo/dashboard")
      assert_healthy_extension_health(view)

      parent = self()
      gate_token = make_ref()
      handler_id = {:dashboard_extension_query_gate, make_ref()}

      :ok =
        :telemetry.attach(
          handler_id,
          [:zaq, :repo, :query],
          fn _event, _measurements, metadata, _config ->
            if extension_health_user_query?(metadata, user.id, view.pid) do
              worker = self()
              owner_ref = Process.monitor(parent)
              send(parent, {:extension_health_query_gated, gate_token, worker})

              try do
                receive do
                  {:release_extension_health_query, ^gate_token} -> :ok
                  {:DOWN, ^owner_ref, :process, ^parent, _reason} -> :ok
                after
                  10_000 -> :ok
                end
              after
                Process.demonitor(owner_ref, [:flush])
              end
            end
          end,
          nil
        )

      :erlang.trace(view.pid, true, [:receive])

      on_exit(fn ->
        :telemetry.detach(handler_id)
        safely_disable_receive_trace(view.pid)
      end)

      send(view.pid, :refresh_extension_health)
      :sys.get_state(view.pid)
      first_worker = await_gated_extension_health_read(gate_token)
      first_monitor = Process.monitor(first_worker)

      assert has_element?(view, "#dashboard-metric-documents-ingested[href='/bo/ingestion']")

      assert_receive {:trace, view_pid, :receive, {:extension_health_timeout, timed_out_ref}},
                     3_000

      assert view_pid == view.pid

      assert_receive {:DOWN, ^first_monitor, :process, ^first_worker, {:shutdown, :cancel}},
                     3_000

      assert_receive {:trace, ^view_pid, :receive,
                      {{Phoenix.LiveView.Async, :extension_health, nil, :start}, _async_ref,
                       :process, ^first_worker, {:shutdown, :cancel}}},
                     3_000

      :sys.get_state(view.pid)
      assert_unreachable_extension_health(view)

      send(view.pid, :refresh_extension_health)
      :sys.get_state(view.pid)
      recovery_worker = await_gated_extension_health_read(gate_token)
      refute recovery_worker == first_worker
      recovery_monitor = Process.monitor(recovery_worker)

      send(view.pid, {:extension_health_timeout, timed_out_ref})
      :sys.get_state(view.pid)
      send(recovery_worker, {:release_extension_health_query, gate_token})

      assert_receive {:trace, ^view_pid, :receive,
                      {:phoenix, :async_result,
                       {:start,
                        {_async_ref, nil, :extension_health,
                         {:ok,
                          %Event{
                            response: {:ok, %Health{status: :healthy, response_time_us: 17_000}}
                          }}}}}},
                     3_000

      :sys.get_state(view.pid)
      assert_healthy_extension_health(view)
      Process.demonitor(recovery_monitor, [:flush])
    end
  end

  defp start_extension_health_fixture(gateway_opts \\ []) do
    directory =
      Path.join(System.tmp_dir!(), "dashboard-extension-#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf!(directory) end)

    settings = ExtensionGateway.certificates!(directory)
    gateway = ExtensionGateway.start!(directory, gateway_opts)
    on_exit(fn -> ExtensionGateway.stop(gateway) end)
    owner = self()
    calls = :atomics.new(1, [])

    response_clock = fn ->
      case :atomics.add_get(calls, 1, 1) do
        1 ->
          0

        2 ->
          17_000

        3 ->
          send(owner, {:extension_health_snapshot_committed, self()})
          17_000

        _ ->
          17_000
      end
    end

    clock = fn -> div(response_clock.(), 1_000) end

    runtime =
      start_supervised!(
        {Extension,
         name: nil,
         settings: settings,
         clock: clock,
         response_clock: response_clock,
         poll_interval_ms: 30_000}
      )

    assert_receive {:extension_health_snapshot_committed, ^runtime}, 3_000
    assert %{status: :healthy, response_time_us: 17_000} = Extension.snapshot(server: runtime)

    original_runtime = Application.fetch_env(:zaq, :extension_runtime)

    on_exit(fn ->
      case original_runtime do
        {:ok, value} -> Application.put_env(:zaq, :extension_runtime, value)
        :error -> Application.delete_env(:zaq, :extension_runtime)
      end
    end)

    Application.put_env(:zaq, :extension_runtime, runtime)
    gateway
  end

  defp assert_healthy_extension_health(view) do
    render_async(view, 3_000)
    assert has_element?(view, "#dashboard-extension-health[data-status='healthy']")
    refute has_element?(view, "#dashboard-extension-health time")
    assert has_element?(view, "#dashboard-extension-health", "17 ms")
  end

  defp assert_unreachable_extension_health(view) do
    assert has_element?(
             view,
             "#dashboard-extension-health[data-status='unreachable'] .zaq-pill",
             "Unreachable"
           )

    refute has_element?(view, "#dashboard-extension-health time")
    refute has_element?(view, "#dashboard-extension-health", " ms")
  end

  defp await_gated_extension_health_read(gate_token) do
    assert_receive {:extension_health_query_gated, ^gate_token, worker}, 3_000
    worker
  end

  defp extension_health_user_query?(metadata, user_id, live_view_pid) do
    query = Map.get(metadata, :query, "")
    params = Map.get(metadata, :params, [])
    callers = Process.get(:"$callers", [])

    is_binary(query) and
      String.contains?(query, "FROM \"users\"") and
      user_id in params and
      live_view_pid in callers
  end

  defp safely_disable_receive_trace(pid) do
    if Process.alive?(pid), do: :erlang.trace(pid, false, [:receive])
    :ok
  end

  describe "mount" do
    test "loads Gateway health and links to Add-ons without exposing license details",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/bo/dashboard")
      render_async(view)

      assert has_element?(
               view,
               "#dashboard-extension-health[data-status='unconfigured']",
               "Unconfigured"
             )

      assert has_element?(view, "[data-testid='dashboard-addons-section'] h2", "Add-ons")
      assert has_element?(view, "[data-testid='dashboard-addons-section']", "No Add-ons")

      assert has_element?(
               view,
               "[data-testid='dashboard-addons-section']",
               "Running in basic mode"
             )

      assert has_element?(
               view,
               "[data-testid='dashboard-addons-section'] #dashboard-extension-health"
             )

      assert has_element?(
               view,
               "[data-testid='dashboard-addons-section'] a[href='/bo/addons']",
               "View Add-ons"
             )

      refute has_element?(view, "#gateway-licenses")
      assert has_element?(view, "#header-settings-license-link[href='/bo/addons']")
    end

    test "shows the effective Gateway license summary and keeps health inside the card",
         %{conn: conn} do
      gateway = start_licensing_gateway()
      {:ok, view, _html} = live(super_admin_conn(conn), ~p"/bo/dashboard")
      now = System.os_time(:second)

      active = %LicenseSummary{
        license_id: Ecto.UUID.generate(),
        state: :ACTIVE,
        not_before: now - 86_400,
        expires_at: now + 46 * 86_400 - 60,
        effective: true
      }

      upcoming = %{active | license_id: Ecto.UUID.generate(), state: :SCHEDULED, effective: false}

      assert_receive {:gateway_license_request, ^gateway, call, %{operation: {:list, _}}}, 2_000

      ExtensionGateway.reply_to_license(
        gateway,
        call,
        {:list, %LicensePage{snapshot: "snapshot", items: [upcoming], next_cursor: "next"}}
      )

      assert_receive {:gateway_license_request, ^gateway, call,
                      %{operation: {:list, %{snapshot: "snapshot", cursor: "next"}}}},
                     2_000

      ExtensionGateway.reply_to_license(
        gateway,
        call,
        {:list, %LicensePage{snapshot: "snapshot", items: [active]}}
      )

      assert_receive {:gateway_license_request, ^gateway, call,
                      %{operation: {:inspect, %{snapshot: "snapshot", license_id: id}}}},
                     2_000

      assert id == active.license_id

      detail = %LicenseDetail{
        snapshot: "snapshot",
        item: active,
        entitlements: %{"gateway.offline" => %LicenseEntitlement{version: 1}}
      }

      ExtensionGateway.reply_to_license(gateway, call, {:inspect, detail})
      assert render_async(view) =~ "Active Gateway license"
      assert has_element?(view, "#dashboard-addons-card", id)
      assert has_element?(view, "#dashboard-addons-card dt", "Entitlements")
      assert has_element?(view, "#dashboard-addons-card dd", "1")
      assert has_element?(view, "#dashboard-addons-card dd[style*='body-warning']", "45")
      assert has_element?(view, "#dashboard-addons-card #dashboard-extension-health")
      assert has_element?(view, "[data-testid='addon-summary-cta'][href='/bo/addons']")
    end

    test "a configured Gateway does not reveal license details to a non-super-admin", %{
      conn: conn
    } do
      gateway = start_licensing_gateway()
      {:ok, view, _html} = live(conn, ~p"/bo/dashboard")

      assert render_async(view) =~ "License details are available to super admins."
      refute has_element?(view, "#dashboard-addons-card")
      refute_receive {:gateway_license_request, ^gateway, _, _}
    end

    test "an available Gateway without licensing is not shown as having no add-ons", %{conn: conn} do
      start_extension_health_fixture()
      {:ok, view, _html} = live(super_admin_conn(conn), ~p"/bo/dashboard")

      assert render_async(view) =~ "License status unavailable"
      refute has_element?(view, "[data-testid='dashboard-addons-section']", "No Add-ons")
      assert has_element?(view, "[data-testid='addon-upsell-cta'][href='/bo/addons']")
    end

    test "renders the dashboard", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/bo/dashboard")
      assert html =~ "Engine"
      assert html =~ "Agent"
      assert html =~ "Ingestion"
      assert html =~ "Channels"
      assert html =~ "Back Office"
    end

    test "renders the 'user portal' phrase in an info flash as a link to the portal", %{
      conn: conn
    } do
      conn =
        conn
        |> Phoenix.Controller.fetch_flash([])
        |> Phoenix.Controller.put_flash(
          :info,
          "Your email is already registered in the user portal — get your key and set it in the ZAQ Router credential."
        )

      {:ok, _view, html} = live(conn, ~p"/bo/dashboard")

      assert html =~ ~r{<a href="[^"]+" target="_blank"[^>]*>user portal</a>}
      assert html =~ "already registered in the"
      assert html =~ "ZAQ Router credential"
    end

    test "renders KPI metric cards with expected labels and routes", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/bo/dashboard")

      assert has_element?(view, "#dashboard-metric-documents-ingested[href='/bo/ingestion']")

      assert has_element?(
               view,
               "#dashboard-metric-documents-ingested",
               "Documents ingested"
             )

      assert has_element?(view, "#dashboard-metric-llm-api-calls[href='/bo/ai-diagnostics']")

      assert has_element?(
               view,
               "#dashboard-metric-llm-api-calls",
               "LLM API calls"
             )

      assert has_element?(
               view,
               "#dashboard-llm-performance-link[href='/bo/dashboard/llm-performance']"
             )

      assert has_element?(
               view,
               "#dashboard-conversations-metrics-link[href='/bo/dashboard/conversations-metrics']"
             )

      assert has_element?(
               view,
               "#dashboard-knowledge-base-metrics-link[href='/bo/dashboard/knowledge-base-metrics']"
             )

      assert has_element?(view, "#dashboard-metric-qa-response-time[href='/bo/chat']")
      assert has_element?(view, "#dashboard-metric-qa-response-time-card")

      assert has_element?(view, "#dashboard-metric-documents-ingested", "range: 30d")
    end

    test "shows bo service as active since endpoint is running", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/bo/dashboard")
      # ZaqWeb.Endpoint is running in test, so bo should be active
      assert html =~ "Back Office"
    end
  end

  describe "portal consent email capture" do
    setup %{conn: conn} do
      # An "old" account: declined portal consent and has no email on file.
      user = user_fixture(%{username: "oldadmin"})
      {:ok, user} = Accounts.change_password(user, %{password: "StrongPass1!"})

      Repo.update_all(from(u in User, where: u.id == ^user.id),
        set: [email: nil, portal_consent: "declined"]
      )

      user = Accounts.get_user!(user.id)
      conn = conn |> init_test_session(%{user_id: user.id})

      %{conn: conn, user: user}
    end

    test "omits email input and enables accept when user already has an email", %{conn: conn} do
      # Override the no-email setup with an account that has an email on file.
      user = user_fixture(%{username: "hasemail", email: "has@example.com"})
      {:ok, user} = Accounts.change_password(user, %{password: "StrongPass1!"})
      set_portal_consent(user, "declined")
      conn = conn |> init_test_session(%{user_id: user.id})

      {:ok, view, _html} = live(conn, ~p"/bo/dashboard")
      open_portal_consent(view)

      refute has_element?(view, "#portal-consent-email")
      refute has_element?(view, "button[disabled]", "Accept")
    end

    test "renders email input and disables accept when user has no email", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/bo/dashboard")

      html = open_portal_consent(view)

      assert html =~ "enter it to continue"
      assert has_element?(view, "#portal-consent-email")
      assert has_element?(view, "button[disabled]", "Accept")
    end

    test "enables accept once a non-blank email is entered", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/bo/dashboard")
      open_portal_consent(view)

      change_portal_email(view, "new@example.com")

      refute has_element?(view, "button[disabled]", "Accept")
    end

    test "shows a validation error when the entered email is invalid", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/bo/dashboard")
      open_portal_consent(view)
      change_portal_email(view, "not-an-email")

      html = accept_portal_consent(view)

      assert html =~ "Email must be a valid email address."
    end

    test "provisions the portal with the entered email for old users", %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, ~p"/bo/dashboard")
      open_portal_consent(view)
      change_portal_email(view, "claimed@example.com")

      view
      |> element("button[phx-click='accept_portal_consent']")
      |> render_click()

      view |> element("[phx-click='close_post_accept_modal']") |> render_click()

      flash = assert_redirect(view, ~p"/bo/ingestion")
      assert flash["info"] =~ "drop your files"
      assert Accounts.get_user!(user.id).email == "claimed@example.com"
    end

    test "provisions the portal without changing an existing user email", %{conn: conn} do
      user = user_fixture(%{username: "portalready", email: "ready@example.com"})
      {:ok, user} = Accounts.change_password(user, %{password: "StrongPass1!"})
      set_portal_consent(user, "declined")
      conn = conn |> init_test_session(%{user_id: user.id})

      {:ok, view, _html} = live(conn, ~p"/bo/dashboard")
      open_portal_consent(view)

      view
      |> element("button[phx-click='accept_portal_consent']")
      |> render_click()

      view |> element("[phx-click='close_post_accept_modal']") |> render_click()

      flash = assert_redirect(view, ~p"/bo/ingestion")
      assert flash["info"] =~ "drop your files"
      assert Accounts.get_user!(user.id).email == "ready@example.com"
    end

    test "closes the portal consent modal when close event is fired", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/bo/dashboard")

      open_portal_consent(view)
      assert has_element?(view, "#portal-consent-email")

      close_portal_consent(view)
      refute has_element?(view, "#portal-consent-email")
    end

    test "shows network error when portal HTTP call fails", %{conn: conn} do
      # Portal metadata loads (reachable), but the provisioning POST fails.
      Mox.stub(Zaq.UserPortal.ClientMock, :onboard_user, fn _email ->
        {:error, :econnrefused}
      end)

      {:ok, view, _html} = live(conn, ~p"/bo/dashboard")
      open_portal_consent(view)
      change_portal_email(view, "retry@example.com")

      html = accept_portal_consent(view)

      assert html =~ "Could not reach the ZAQ portal"
    end
  end

  describe "node events via PubSub" do
    test "refreshes services on node_up", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/bo/dashboard")

      # Simulate PeerConnector broadcasting a node_up event
      Phoenix.PubSub.broadcast(Zaq.PubSub, "node:events", {:node_up, :ai@localhost})

      # render/1 flushes pending messages before returning HTML
      assert render(view) =~ "Engine"
    end

    test "refreshes services on node_down", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/bo/dashboard")

      Phoenix.PubSub.broadcast(Zaq.PubSub, "node:events", {:node_down, :ai@localhost})

      assert render(view) =~ "Engine"
    end

    test "does not crash on unknown node events", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/bo/dashboard")

      Phoenix.PubSub.broadcast(Zaq.PubSub, "node:events", {:node_up, :unknown@localhost})

      assert render(view) =~ "Engine"
    end
  end

  describe "service detection and telemetry fallback" do
    # Later: If these tests become order-sensitive, move the dashboard runtime
    # seams off Application env and onto a LiveView-local or gateway seam like
    # SystemConfigLive's router injection.
    setup do
      original = %{
        node_list_fun: Application.get_env(:zaq, :dashboard_live_node_list_fun),
        supervisor_running_on_node_fun:
          Application.get_env(:zaq, :dashboard_live_supervisor_running_on_node_fun),
        node_router_module: Application.get_env(:zaq, :dashboard_live_node_router_module)
      }

      on_exit(fn ->
        restore_dashboard_runtime_env(original)
      end)

      :ok
    end

    test "detects a remote supervisor when only a peer reports it", %{conn: conn} do
      remote_node = :remote@localhost

      Application.put_env(:zaq, :dashboard_live_node_list_fun, fn -> [remote_node] end)

      Application.put_env(
        :zaq,
        :dashboard_live_supervisor_running_on_node_fun,
        fn
          node, Zaq.Engine.Supervisor when node == node() -> nil
          ^remote_node, Zaq.Engine.Supervisor -> {true, remote_node}
          _node, _supervisor -> nil
        end
      )

      {:ok, view, _html} = live(conn, ~p"/bo/dashboard")

      state = :sys.get_state(view.pid)
      engine_service = Enum.find(state.socket.assigns.services, &(&1.role == :engine))

      assert engine_service.active
      assert engine_service.node == remote_node
    end

    test "falls back to default telemetry cards when the router returns an unexpected payload", %{
      conn: conn
    } do
      Application.put_env(
        :zaq,
        :dashboard_live_node_router_module,
        ZaqWeb.Live.BO.DashboardLiveTest.UnexpectedTelemetryRouter
      )

      {:ok, view, _html} = live(conn, ~p"/bo/dashboard")

      state = :sys.get_state(view.pid)

      assert length(state.socket.assigns.metric_cards) == 3
      assert Enum.at(state.socket.assigns.metric_cards, 0).label == "Documents ingested"
    end

    test "falls back to default telemetry cards when the router raises", %{conn: conn} do
      Application.put_env(
        :zaq,
        :dashboard_live_node_router_module,
        ZaqWeb.Live.BO.DashboardLiveTest.RaisingTelemetryRouter
      )

      {:ok, view, _html} = live(conn, ~p"/bo/dashboard")

      state = :sys.get_state(view.pid)

      assert length(state.socket.assigns.metric_cards) == 3
      assert Enum.at(state.socket.assigns.metric_cards, 1).label == "LLM API calls"
    end
  end

  defp restore_dashboard_runtime_env(original) do
    Enum.each(original, fn
      {key, nil} ->
        Application.delete_env(:zaq, key)

      {key, value} ->
        Application.put_env(:zaq, key, value)
    end)
  end

  defp open_portal_consent(view) do
    # The Activate banner only appears once the async portal fetch resolves.
    render_async(view)

    view
    |> element("#portal-consent button", "Activate")
    |> render_click()
  end

  defp change_portal_email(view, email) do
    view
    |> element("form[phx-change='portal_consent_email_change']")
    |> render_change(%{"email" => email})
  end

  defp accept_portal_consent(view) do
    view
    |> element("button[phx-click='accept_portal_consent']")
    |> render_click()

    render(view)
  end

  defp close_portal_consent(view) do
    view
    |> element("button[phx-click='close_portal_consent_modal']")
    |> render_click()
  end

  defp set_portal_consent(user, consent) do
    Repo.update_all(from(u in User, where: u.id == ^user.id), set: [portal_consent: consent])
  end

  defp start_licensing_gateway do
    hello = %GatewayHello{
      selected_version: 1,
      capabilities: ~w(health.v1 actions.v1 actions.execution-timeout.v1 licensing.v1),
      max_envelope_bytes: 262_144,
      action_limits: ActionProtocol.offer(262_144)
    }

    start_extension_health_fixture(hello: {:hello, hello})
  end

  defp super_admin_conn(conn) do
    user = super_admin_fixture(%{must_change_password: false})
    init_test_session(conn, %{user_id: user.id})
  end
end

defmodule ZaqWeb.Live.BO.DashboardLiveTest.UnexpectedTelemetryRouter do
  def invoke(:engine, Zaq.Engine.Telemetry, :load_main_dashboard_metrics, [_params]) do
    %{unexpected: :payload}
  end
end

defmodule ZaqWeb.Live.BO.DashboardLiveTest.RaisingTelemetryRouter do
  def invoke(:engine, Zaq.Engine.Telemetry, :load_main_dashboard_metrics, [_params]) do
    raise "telemetry unavailable"
  end
end
