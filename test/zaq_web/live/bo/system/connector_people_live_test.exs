defmodule ZaqWeb.Live.BO.System.ConnectorPeopleLiveTest do
  use ZaqWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Zaq.AccountsFixtures
  import ZaqWeb.RoutingRulesHelpers
  alias Zaq.Accounts.People
  alias Zaq.Engine.{ChannelConfig, IncomingMessageRouting}
  alias Zaq.Repo

  test "connector selection scopes routing, includes disabled entries and validates without queries",
       %{conn: conn} do
    Zaq.TimezoneTestHelpers.stub_system_timezone("Etc/UTC")
    user = admin_fixture()
    {:ok, user} = Zaq.Accounts.change_password(user, %{password: "StrongPass1!"})
    conn = init_test_session(conn, %{user_id: user.id})
    {:ok, person} = People.create_person(%{full_name: "Connector owner"})
    first = connector("Disabled origin", false)
    other = connector("Other origin", true)
    {:ok, view, _} = live(conn, ~p"/bo/people")
    render_click(view, "select_person", %{"id" => to_string(person.id)})

    render_click(view, "open_modal", %{
      "action" => "add",
      "entity" => "channel",
      "parent_id" => to_string(person.id)
    })

    pid = self()
    handler = "connector-validate-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:zaq, :repo, :query],
      fn _, _, metadata, _ -> send(pid, {:validation_query, metadata.query, metadata.params}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    attrs = %{
      "platform" => "discord",
      "channel_config_id" => to_string(first.id),
      "channel_identifier" => "123"
    }

    render_change(view, "validate", %{"channel" => attrs})
    # BOLayout reads its existing update-badge flag on every render; channel
    # validation itself must not reload connectors, rules or other reference data.
    assert_received {:validation_query, _, ["ui.update_badge_enabled"]}
    refute_received {:validation_query, _, _}
    assert render(view) =~ "Disabled origin (disabled)"
    refute has_element?(view, "#person-channel-routing")
    :telemetry.detach(handler)

    targets = Map.new(ChannelConfig.list_person_channel_targets(), &{&1.config.id, &1})
    assert %{platform: "discord", config: %{enabled: false}} = Map.fetch!(targets, first.id)

    assert %{platform: "discord", incoming?: true, config: %{enabled: true}} =
             Map.fetch!(targets, other.id)

    forged =
      Map.put(attrs, "rules", %{"one" => %{"channel_config_id" => other.id, "choice" => "none"}})

    render_submit(view, "save", %{"channel" => forged})
    assert [channel] = People.list_person_channels(person.id)
    assert channel.channel_config_id == first.id

    scope = %{person_id: person.id, channel_config_id: first.id}
    other_scope = %{scope | channel_config_id: other.id}
    assert IncomingMessageRouting.list_rules(scope) == []
    assert IncomingMessageRouting.list_rules(other_scope) == []

    {:ok, view, _} = live(conn, ~p"/bo/people")
    render_click(view, "select_person", %{"id" => to_string(person.id)})

    render_click(view, "open_modal", %{
      "action" => "edit",
      "entity" => "channel",
      "id" => to_string(channel.id),
      "parent_id" => to_string(person.id)
    })

    routing_id = "person-routing-#{person.id}-connector-#{first.id}"
    assert has_element?(view, "#channel-modal-form ##{routing_id}", "0 rules")
    refute has_element?(view, "#person-routing-#{person.id}-connector-#{other.id}")
    editor = routing_editor(view, routing_id)
    add_always(editor)
    assert render_click(editor, "save_rules") =~ "Routing rules saved"
    assert [%{routing_mode: :none}] = IncomingMessageRouting.list_rules(scope)
    assert IncomingMessageRouting.list_rules(other_scope) == []
    assert IncomingMessageRouting.list_rules(%{person_id: person.id}) == []
  end

  defp connector(name, enabled) do
    %ChannelConfig{}
    |> ChannelConfig.changeset(%{
      name: name,
      provider: "discord",
      kind: "retrieval",
      enabled: enabled,
      url: "https://discord.example.com",
      token: "test-token"
    })
    |> Repo.insert!()
  end
end
