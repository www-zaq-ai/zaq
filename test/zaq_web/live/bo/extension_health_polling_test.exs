defmodule ZaqWeb.Live.BO.ExtensionHealthPollingTest do
  use ZaqWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Zaq.AccountsFixtures

  alias Zaq.Engine.Extension
  alias ZaqWeb.Live.BO.ExtensionHealthPollingFixtureLive

  setup do
    runtime = start_supervised!({Extension, name: nil, settings: []})
    previous_runtime = Application.fetch_env(:zaq, :extension_runtime)

    on_exit(fn ->
      case previous_runtime do
        {:ok, value} -> Application.put_env(:zaq, :extension_runtime, value)
        :error -> Application.delete_env(:zaq, :extension_runtime)
      end
    end)

    Application.put_env(:zaq, :extension_runtime, runtime)
    :ok
  end

  test "an unrelated async result reaches the view and preserves extension health" do
    user = user_fixture(%{must_change_password: false})

    {:ok, view, _html} =
      live_isolated(Phoenix.ConnTest.build_conn(), ExtensionHealthPollingFixtureLive,
        session: %{"user_id" => user.id, "observer" => self()}
      )

    assert_receive {:extension_health_rendered, :unconfigured}, 3_000

    assert has_element?(
             view,
             "#dashboard-extension-health[data-status='unconfigured']",
             "Unconfigured"
           )

    assert has_element?(view, "#summary", "idle")

    view
    |> element("#refresh-summary")
    |> render_click()

    assert_push_event(view, "summary-refreshed", %{value: "fixed summary"})
    assert has_element?(view, "#summary", "fixed summary")

    assert has_element?(
             view,
             "#dashboard-extension-health[data-status='unconfigured']",
             "Unconfigured"
           )
  end
end

defmodule ZaqWeb.Live.BO.ExtensionHealthPollingFixtureLive do
  use Phoenix.LiveView

  import Phoenix.Component
  import Phoenix.LiveView, only: [attach_hook: 4, connected?: 1, push_event: 3, start_async: 3]

  alias Zaq.Accounts.User
  alias Zaq.Repo
  alias ZaqWeb.Components.ExtensionHealth
  alias ZaqWeb.Live.BO.ExtensionHealthPolling

  @impl true
  def mount(_params, %{"user_id" => user_id, "observer" => observer}, socket) do
    socket =
      socket
      |> assign(
        current_user: Repo.get!(User, user_id),
        observer: observer,
        summary: "idle"
      )
      |> ExtensionHealthPolling.attach()

    socket =
      if connected?(socket) do
        attach_hook(socket, :observe_extension_health, :after_render, &notify_health_rendered/1)
      else
        socket
      end

    {:ok, socket}
  end

  defp notify_health_rendered(%{assigns: %{extension_health: %{status: :unconfigured}}} = socket) do
    send(socket.assigns.observer, {:extension_health_rendered, :unconfigured})
    socket
  end

  defp notify_health_rendered(socket), do: socket

  @impl true
  def render(assigns) do
    ~H"""
    <main>
      <ExtensionHealth.extension_health health={@extension_health} />
      <button id="refresh-summary" phx-click="refresh_summary">Refresh summary</button>
      <output id="summary">{@summary}</output>
    </main>
    """
  end

  @impl true
  def handle_event("refresh_summary", _params, socket) do
    {:noreply, start_async(socket, :refresh_summary, fn -> "fixed summary" end)}
  end

  @impl true
  def handle_async(:refresh_summary, {:ok, summary}, socket) do
    socket =
      socket
      |> assign(:summary, summary)
      |> push_event("summary-refreshed", %{value: summary})

    {:noreply, socket}
  end
end
