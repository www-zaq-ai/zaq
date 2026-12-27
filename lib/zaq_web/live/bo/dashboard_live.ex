# lib/zaq_web/live/bo/dashboard_live.ex

defmodule ZaqWeb.Live.BO.DashboardLive do
  use ZaqWeb, :live_view

  import ZaqWeb.Dashboard.MetricOverview, only: [metric_overview: 1]
  import ZaqWeb.Dashboard.ServicesStatusTable, only: [services_status_table: 1]
  import ZaqWeb.Components.ExtensionHealth, only: [extension_health: 1]

  alias Zaq.Engine.Telemetry
  alias Zaq.Engine.Telemetry.Contracts.DashboardChart
  alias Zaq.Event
  alias Zaq.NodeRouter
  alias ZaqWeb.Components.DesignSystem.{AddonUpsellCard, CardShell}
  alias ZaqWeb.Components.ExtensionUI.Host
  alias ZaqWeb.Live.BO.AI.BOActor
  alias ZaqWeb.Live.BO.ExtensionHealthPolling
  alias ZaqWeb.Live.BO.ExtensionLicensing

  @kpi_range "30d"
  @license_summary_lookup_ms 5_000
  @max_license_pages 13

  @supervisor_map %{
    engine: Zaq.Engine.Supervisor,
    agent: Zaq.Agent.Supervisor,
    ingestion: Zaq.Ingestion.Supervisor,
    channels: Zaq.Channels.Supervisor,
    bo: ZaqWeb.Endpoint
  }

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Phoenix.PubSub.subscribe(Zaq.PubSub, "node:events")

    telemetry_metrics = load_main_dashboard_metrics()

    socket =
      assign(socket,
        current_path: "/bo/dashboard",
        services: refresh_services(),
        metric_cards: telemetry_metrics
      )

    {:ok,
     socket
     |> ExtensionHealthPolling.attach()
     |> ExtensionLicensing.attach([{"dashboard-extension-addons", "dashboard.addons"}])
     |> load_addon_summary()}
  end

  # -- Node event handlers --

  @impl true
  def handle_info({event, _node}, socket) when event in [:node_up, :node_down] do
    {:noreply, assign(socket, :services, refresh_services())}
  end

  def handle_info({:extension_ui_catalog_changed, server}, socket),
    do: {:noreply, ExtensionLicensing.refresh(socket, server)}

  def handle_info({:bo_authorization_changed, _scope}, socket),
    do: {:noreply, ExtensionLicensing.refresh(socket, nil)}

  @impl true
  def handle_async(:dashboard_addon_summary, {:ok, {:ok, summary}}, socket),
    do: {:noreply, assign(socket, :addon_summary, summary)}

  def handle_async(:dashboard_addon_summary, {:ok, {:error, :unauthorized}}, socket),
    do: {:noreply, assign(socket, :addon_summary, :restricted)}

  def handle_async(:dashboard_addon_summary, _result, socket),
    do: {:noreply, assign(socket, :addon_summary, :unavailable)}

  # -- Private --

  defp load_addon_summary(%{assigns: %{declarative_licensing?: true}} = socket),
    do: assign(socket, :addon_summary, :unavailable)

  defp load_addon_summary(socket) do
    user = socket.assigns.current_user

    if connected?(socket) and BOActor.super_admin?(user) do
      socket
      |> assign(:addon_summary, :checking)
      |> start_async(:dashboard_addon_summary, fn ->
        deadline = System.monotonic_time(:millisecond) + @license_summary_lookup_ms
        find_active_license(user.id, %{}, deadline, @max_license_pages)
      end)
    else
      assign(socket, :addon_summary, :restricted)
    end
  end

  defp find_active_license(_user_id, _page, _deadline, 0), do: {:error, :page_limit}

  defp find_active_license(user_id, page, deadline, pages_left) do
    with {:ok, %{items: items, snapshot: snapshot, next_cursor: cursor}} <-
           read_license(user_id, :list, page, deadline) do
      case Enum.find(items, &(&1.state == :ACTIVE and &1.effective)) do
        %{license_id: id} ->
          inspect_addon_summary(user_id, snapshot, id, deadline)

        nil when is_binary(cursor) ->
          find_active_license(
            user_id,
            %{snapshot: snapshot, cursor: cursor},
            deadline,
            pages_left - 1
          )

        nil when map_size(page) == 0 and items == [] ->
          {:ok, :empty}

        nil ->
          {:ok, :inactive}
      end
    end
  end

  defp inspect_addon_summary(user_id, snapshot, id, deadline) do
    case read_license(user_id, :inspect, %{snapshot: snapshot, license_id: id}, deadline) do
      {:ok, %{item: %{state: :ACTIVE, effective: true} = item, entitlements: entitlements}} ->
        {:ok, %{id: item.license_id, expires_at: item.expires_at, count: map_size(entitlements)}}

      {:ok, _} ->
        {:error, :stale}

      {:error, _} = error ->
        error
    end
  end

  defp read_license(user_id, operation, params, deadline) do
    if System.monotonic_time(:millisecond) < deadline do
      params
      |> Map.put(:operation, operation)
      |> Event.new(:engine,
        actor: %{user_id: user_id},
        opts: [action: :extension_licensing, confidential: true]
      )
      |> NodeRouter.dispatch()
      |> Map.fetch!(:response)
    else
      {:error, :unavailable}
    end
  end

  defp addon_card_copy(:empty, _health), do: {"No Add-ons", "Running in basic mode"}
  defp addon_card_copy(_, %{status: :unconfigured}), do: {"No Add-ons", "Running in basic mode"}

  defp addon_card_copy(:inactive, _health),
    do: {"No active add-ons", "View license history in Add-ons."}

  defp addon_card_copy(:checking, _health), do: {"Gateway licenses", "Checking license status…"}

  defp addon_card_copy(:restricted, _health),
    do: {"Gateway licenses", "License details are available to super admins."}

  defp addon_card_copy(:unavailable, _health),
    do: {"License status unavailable", "Check Gateway license status in Add-ons."}

  defp extension_addon_copy(:basic, _render),
    do: {gettext("No Add-ons"), gettext("Running in basic mode")}

  defp extension_addon_copy(:restricted, _render),
    do: {gettext("Gateway licenses"), gettext("License details are available to super admins.")}

  defp extension_addon_copy(:checking, _render),
    do: {gettext("Extension Gateway"), gettext("Checking connection…")}

  defp extension_addon_copy(:disconnected, _render),
    do: {gettext("Gateway connection unavailable"), gettext("Check the connection in Add-ons.")}

  defp extension_addon_copy(:connected, :checking),
    do: {gettext("Gateway licenses"), gettext("Checking license status…")}

  defp extension_addon_copy(:connected, _render),
    do: {gettext("Gateway connected"), gettext("Explore available Add-ons.")}

  defp days_left(expires_at), do: max(0, div(expires_at - System.os_time(:second), 86_400))

  defp expiry_color(days) when days <= 30, do: "var(--zaq-text-color-body-danger)"
  defp expiry_color(days) when days <= 90, do: "var(--zaq-text-color-body-warning)"
  defp expiry_color(_days), do: "var(--zaq-text-color-body-success)"

  defp refresh_services do
    service_defs = [
      %{name: "Engine", role: :engine, description: "Sessions, ontology, API routing"},
      %{name: "Agent", role: :agent, description: "RAG, LLM, classifier"},
      %{name: "Ingestion", role: :ingestion, description: "Document processing, embeddings"},
      %{name: "Channels", role: :channels, description: "Mattermost, Slack, Email"},
      %{name: "Back Office", role: :bo, description: "Admin panel (LiveView)"}
    ]

    running = detect_running_services()

    Enum.map(service_defs, fn svc ->
      {active, node} = Map.get(running, svc.role, {false, nil})
      svc |> Map.put(:active, active) |> Map.put(:node, node)
    end)
  end

  # Checks local node + all connected peer nodes for each supervisor.
  # Returns %{role => {true | false, node_name}}
  defp detect_running_services do
    all_nodes = [node() | node_list_fun().()]
    running_on_node = supervisor_running_on_node_fun()

    Enum.reduce(@supervisor_map, %{}, fn {role, supervisor}, acc ->
      result = Enum.find_value(all_nodes, &running_on_node.(&1, supervisor))
      Map.put(acc, role, result || {false, nil})
    end)
  end

  # Test seams: keep remote-supervisor and telemetry fallback coverage stable
  # without requiring distributed peers or live NodeRouter replacement.
  defp node_list_fun,
    do: Application.get_env(:zaq, :dashboard_live_node_list_fun, &Node.list/0)

  defp supervisor_running_on_node_fun,
    do:
      Application.get_env(
        :zaq,
        :dashboard_live_supervisor_running_on_node_fun,
        &default_supervisor_running_on_node?/2
      )

  defp default_supervisor_running_on_node?(n, supervisor) when n == node() do
    if Process.whereis(supervisor) != nil, do: {true, n}
  end

  defp default_supervisor_running_on_node?(n, supervisor) do
    if :rpc.call(n, Process, :whereis, [supervisor]) != nil, do: {true, n}
  end

  defp load_main_dashboard_metrics do
    case node_router_module().invoke(:engine, Telemetry, :load_main_dashboard_metrics, [
           %{range: @kpi_range}
         ]) do
      %{metric_cards_chart: %{summary: %{metrics: metrics}}} when is_list(metrics) ->
        metrics

      _ ->
        default_telemetry_metric_cards()
    end
  rescue
    _ -> default_telemetry_metric_cards()
  end

  defp node_router_module,
    do: Application.get_env(:zaq, :dashboard_live_node_router_module, NodeRouter)

  defp default_telemetry_metric_cards do
    %{
      id: "main_dashboard_metrics",
      kind: :metric_cards,
      title: "Main dashboard metrics",
      labels: [],
      series: [],
      summary: %{
        metrics: [
          %{
            id: "dashboard-metric-documents-ingested",
            label: "Documents ingested",
            value: 0.0,
            unit: nil,
            trend: nil,
            hint: "ingestion pipeline completions",
            meta: %{range: @kpi_range, href: "/bo/ingestion"}
          },
          %{
            id: "dashboard-metric-llm-api-calls",
            label: "LLM API calls",
            value: 0,
            unit: nil,
            trend: nil,
            hint: "answering throughput",
            meta: %{range: @kpi_range, href: "/bo/ai-diagnostics"}
          },
          %{
            id: "dashboard-metric-qa-response-time",
            label: "Conversations average response time",
            value: 0.0,
            unit: "ms",
            trend: nil,
            hint: "weighted mean latency",
            meta: %{range: @kpi_range, href: "/bo/chat"}
          }
        ]
      },
      meta: %{range: @kpi_range}
    }
    |> DashboardChart.new()
    |> Map.get(:summary, %{})
    |> Map.get(:metrics, [])
  end
end
