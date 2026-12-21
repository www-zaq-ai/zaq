defmodule ZaqWeb.Live.BO.Communication.ChannelCapabilityRecoveryTest do
  use ZaqWeb.ConnCase, async: false
  use ExUnitProperties

  import Mox
  import Phoenix.LiveViewTest
  import Zaq.AccountsFixtures
  import Zaq.ChannelCapabilityFixtures

  alias ZaqWeb.Live.BO.Communication.{CapabilitySnapshot, ChannelsLive}

  setup %{conn: conn} do
    stub(Zaq.NodeRouterMock, :find_node, fn _ -> :channels@localhost end)
    user = admin_fixture(%{must_change_password: false})
    %{conn: init_test_session(conn, %{user_id: user.id})}
  end

  for provider <- [:mattermost, :discord, :telegram] do
    test "#{provider} capabilities recover on reopen and cache success", %{conn: conn} do
      channels = remove_capability_bridge(unquote(provider))
      observe_capability_lookups()
      {:ok, view, _} = live(conn, "/bo/channels/retrieval/#{unquote(provider)}")
      initial_count = capability_lookup_count()

      view |> element("[data-testid='channel-capabilities-trigger']") |> render_click()
      assert has_element?(view, "#capabilities-modal", "Capabilities unavailable")
      assert capability_lookup_count() == initial_count + 1
      view |> element("[data-testid='channel-capabilities-close']") |> render_click()

      Application.put_env(:zaq, :channels, channels)
      view |> element("[data-testid='channel-capabilities-trigger']") |> render_click()
      refute has_element?(view, "#capabilities-modal", "Capabilities unavailable")
      assert has_element?(view, "#capabilities-modal li")
      assert capability_lookup_count() == initial_count + 2

      view |> element("[data-testid='channel-capabilities-close']") |> render_click()
      remove_capability_bridge(unquote(provider))
      view |> element("[data-testid='channel-capabilities-trigger']") |> render_click()
      refute has_element?(view, "#capabilities-modal", "Capabilities unavailable")
      assert has_element?(view, "#capabilities-modal li")
      assert capability_lookup_count() == initial_count + 2
    end
  end

  property "capability requests preserve provider scope and pass exact IDs through for validation" do
    check all(
            provider <- member_of(["mattermost", "email:smtp", "web_widget"]),
            scope <- member_of([nil, :new, :provider]),
            id <- one_of([integer(), string(:alphanumeric), constant(:invalid)])
          ) do
      assert CapabilitySnapshot.request(provider, scope) == %{
               provider: provider,
               scope: :provider
             }

      assert CapabilitySnapshot.request(provider, id) == %{
               provider: provider,
               scope: :configuration,
               config_id: id
             }
    end
  end

  property "successful capability reopening preserves snapshots and unrelated draft state" do
    observe_capability_lookups()

    check all(
            name <- string(:alphanumeric, max_length: 30),
            selected_id <- positive_integer(),
            snapshot <- member_of([%{}, %{resolved: %{text: :native}}]),
            modal <- member_of([nil, :new, :edit]),
            max_runs: 25
          ) do
      config_id = if modal == :edit, do: selected_id

      socket = %Phoenix.LiveView.Socket{
        assigns: %{
          __changed__: %{},
          provider: "mattermost",
          modal: modal,
          changeset: %{data: %{id: selected_id}},
          capabilities_snapshot: snapshot,
          capabilities_scope: CapabilitySnapshot.request("mattermost", config_id),
          capabilities_error: false,
          capability_modal_open: false,
          selected_config_id: selected_id,
          form: %{params: %{"name" => name}}
        }
      }

      assert {:noreply, opened} = ChannelsLive.handle_event("open_capabilities", %{}, socket)
      assert opened.assigns.capability_modal_open
      ignored = [:__changed__, :capability_modal_open]
      assert Map.drop(opened.assigns, ignored) == Map.drop(socket.assigns, ignored)
    end

    assert capability_lookup_count() == 0
  end

  test "scope mismatch, missing snapshot and failed lookup each refresh the cached request" do
    observe_capability_lookups()
    request = CapabilitySnapshot.request("mattermost", :provider)

    for {scope, snapshot, error} <- [
          {CapabilitySnapshot.request("mattermost", 42), %{}, false},
          {request, nil, false},
          {request, %{}, true}
        ] do
      socket = %Phoenix.LiveView.Socket{
        assigns: %{
          __changed__: %{},
          provider: "mattermost",
          modal: nil,
          capabilities_snapshot: snapshot,
          capabilities_scope: scope,
          capabilities_error: error,
          capability_modal_open: false
        }
      }

      before = capability_lookup_count()
      assert {:noreply, opened} = ChannelsLive.handle_event("open_capabilities", %{}, socket)
      assert opened.assigns.capability_modal_open
      assert opened.assigns.capabilities_scope == request
      assert capability_lookup_count() == before + 1
    end
  end
end
