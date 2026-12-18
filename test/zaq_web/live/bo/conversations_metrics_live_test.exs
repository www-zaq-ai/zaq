defmodule ZaqWeb.Live.BO.ConversationsMetricsLiveTest do
  use ZaqWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Zaq.AccountsFixtures

  alias Zaq.Accounts
  alias Zaq.Engine.Telemetry
  alias Zaq.Engine.Telemetry.Contracts.DashboardChart
  alias Zaq.Engine.Telemetry.Rollup
  alias Zaq.NodeRouter
  alias Zaq.Repo
  alias ZaqWeb.Live.BO.ConversationsMetricsLive

  setup %{conn: conn} do
    user = user_fixture(%{username: "conversations_metrics_admin"})
    {:ok, user} = Accounts.change_password(user, %{password: "StrongPass1!"})

    %{conn: init_test_session(conn, %{user_id: user.id})}
  end

  test "renders conversations metrics charts", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/bo/dashboard/conversations-metrics")

    assert has_element?(view, "#conversations-metrics-page")
    assert has_element?(view, "#conversations-metrics-messages-received-chart")
    assert has_element?(view, "#conversations-metrics-messages-per-channel-chart")
    assert has_element?(view, "#conversations-metrics-confidence-distribution-chart")
    assert has_element?(view, "#conversations-metrics-no-answer-rate-chart")
    assert has_element?(view, "#conversations-metrics-feedback-negative-rate-chart")
    assert has_element?(view, "#conversations-metrics-average-response-time-chart")
    assert has_element?(view, "#conversations-metrics-feedback-reasons-chart")
  end

  test "set_range updates selected range", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/bo/dashboard/conversations-metrics")

    view
    |> element("#conversations-metrics-range-30d")
    |> render_click()

    assert has_element?(view, "#conversations-metrics-selected-range", "30d")
    assert has_element?(view, "#conversations-metrics-range-30d[data-active='true']")
  end

  test "refresh reloads channel rollups for the selected range", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/bo/dashboard/conversations-metrics")
    view |> element("#conversations-metrics-range-24h") |> render_click()

    refute has_element?(
             view,
             "#conversations-metrics-messages-per-channel-chart [data-tip-label='refresh-recent']"
           )

    refute has_element?(
             view,
             "#conversations-metrics-messages-per-channel-chart [data-tip-label='refresh-older']"
           )

    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)
    insert_rollup(DateTime.add(now, -2, :hour), 6.0, %{"channel_type" => "refresh-recent"})
    insert_rollup(DateTime.add(now, -3, :day), 42.0, %{"channel_type" => "refresh-older"})

    send(view.pid, :refresh_telemetry)
    _ = :sys.get_state(view.pid)

    assert has_element?(view, "#conversations-metrics-selected-range", "24h")
    assert has_element?(view, "#conversations-metrics-range-24h[data-active='true']")

    assert has_element?(
             view,
             "#conversations-metrics-messages-per-channel-chart [data-tip-label='refresh-recent'][data-tip-value='6 (100%)']"
           )

    refute has_element?(
             view,
             "#conversations-metrics-messages-per-channel-chart [data-tip-label='refresh-older']"
           )
  end

  test "unavailable Engine returns selected-range default metrics" do
    assert Node.list() == []
    assert engine = Process.whereis(Zaq.Engine.Supervisor)

    Process.unregister(Zaq.Engine.Supervisor)

    result =
      try do
        assert {:error, {:service_unavailable, :engine}} =
                 NodeRouter.invoke(:engine, Telemetry, :load_conversations_metrics, [
                   %{range: "30d"}
                 ])

        ConversationsMetricsLive.handle_event(
          "set_range",
          %{"range" => "30d"},
          %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, range: "7d"}}
        )
      after
        Process.register(engine, Zaq.Engine.Supervisor)
      end

    assert {:noreply,
            %Phoenix.LiveView.Socket{
              assigns: %{
                range: "30d",
                messages_received_chart: %DashboardChart{
                  id: "messages_received",
                  kind: :time_series,
                  labels: ["D1", "D4", "D7", "D10", "D13", "D16", "D19", "D22", "D25", "D28"],
                  summary: %{values: %{"messages" => zeroes}}
                }
              }
            }} = result

    assert zeroes == List.duplicate(0.0, 10)
  end

  test "a metrics query failure degrades the connected page and recovers after cleanup", %{
    conn: conn
  } do
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)
    valid_dimensions = %{"channel_type" => "rescue-recovery"}
    insert_rollup(now, 6.0, valid_dimensions)

    malformed_rollup =
      insert_rollup(
        now,
        2.0,
        %{"channel_type" => %{"legacy" => "email"}},
        "coverage-row-131-malformed"
      )

    assert_raise Protocol.UndefinedError, fn ->
      Telemetry.load_conversations_metrics(%{range: "24h"})
    end

    {:ok, view, _html} = live(conn, ~p"/bo/dashboard/conversations-metrics")
    view |> element("#conversations-metrics-range-24h") |> render_click()
    send(view.pid, :refresh_telemetry)
    _ = :sys.get_state(view.pid)

    assert has_element?(view, "#conversations-metrics-selected-range", "24h")
    assert has_element?(view, "#conversations-metrics-messages-per-channel-chart", "No data")

    refute has_element?(
             view,
             "#conversations-metrics-messages-per-channel-chart [data-tip-label='rescue-recovery']"
           )

    assert has_element?(
             view,
             "#conversations-metrics-messages-received-chart [data-tip-label='00:00'][data-tip-value='0'][data-time-series-lane='primary']"
           )

    assert has_element?(
             view,
             "#conversations-metrics-messages-received-chart [data-tip-label='20:00'][data-tip-value='0'][data-time-series-lane='primary']"
           )

    assert has_element?(view, "#conversations-metrics-no-answer-rate-chart", "Alert threshold")
    assert has_element?(view, "#conversations-metrics-average-response-time-chart", "SLA")

    Repo.delete!(malformed_rollup)
    send(view.pid, :refresh_telemetry)
    _ = :sys.get_state(view.pid)

    assert has_element?(
             view,
             "#conversations-metrics-messages-per-channel-chart [data-tip-label='rescue-recovery'][data-tip-value='6 (100%)']"
           )
  end

  defp insert_rollup(bucket_start, sum, dimensions, dimension_key \\ nil) do
    Repo.insert!(%Rollup{
      metric_key: "qa.message.count",
      bucket_start: bucket_start,
      bucket_size: "10m",
      source: "local",
      dimensions: dimensions,
      dimension_key: dimension_key || Telemetry.dimension_key(dimensions),
      value_sum: sum,
      value_count: 1,
      value_min: sum,
      value_max: sum,
      last_value: sum,
      last_at: bucket_start
    })
  end
end
